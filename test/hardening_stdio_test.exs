defmodule AttestoMCP.Server.HardeningStdioTest do
  use ExUnit.Case, async: false

  alias AttestoMCP.Server
  alias AttestoMCP.Server.Stdio

  for kind <- [:valid, :oversized] do
    @kind kind
    test "a flood of #{@kind} frames stops reading while output is blocked" do
      server = start_supervised!({Server, rate_limits: false, max_queue: 8})
      count = start_supervised!({Agent, fn -> 0 end})
      parent = self()

      input = fn ->
        index = Agent.get_and_update(count, &{&1, &1 + 1})
        if index == 0, do: send(parent, {:reader, self()})

        cond do
          index == 2_000 ->
            :eof

          @kind == :oversized ->
            {:oversized, :message_too_large}

          true ->
            Jason.encode!(%{
              jsonrpc: "2.0",
              id: index,
              method: "ping",
              params: %{
                "_meta" => %{
                  "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                  "io.modelcontextprotocol/clientCapabilities" => %{}
                }
              }
            }) <> "\n"
        end
      end

      io = spawn(fn -> blocked_io(parent) end)

      {dispatcher, monitor} =
        spawn_monitor(fn ->
          Process.group_leader(self(), io)
          send(parent, {:done, Stdio.run(server, input: input, eof_grace_ms: 1_000)})
        end)

      on_exit(fn ->
        Process.exit(dispatcher, :kill)
        Process.exit(io, :kill)
      end)

      assert_receive {:reader, reader}, 1_000
      assert_receive {:blocked, ^dispatcher}, 1_000
      # Give the one outstanding credit time to reach the reader. It cannot
      # read the remaining flood while the writer has not acknowledged output.
      Process.sleep(50)
      read = Agent.get(count, & &1)
      assert read <= 10
      if @kind == :oversized, do: assert(read == 1)
      {:messages, messages} = Process.info(dispatcher, :messages)

      assert Enum.count(
               messages,
               &(is_tuple(&1) and elem(&1, 0) in [:stdio_line, :stdio_oversized])
             ) <= 1

      Process.sleep(50)
      assert Agent.get(count, & &1) == read
      assert Process.alive?(reader)

      send(io, :release)
      assert_receive {:done, :ok}, 10_000
      assert_receive {:DOWN, ^monitor, :process, ^dispatcher, :normal}, 1_000
      send(io, {:count, self()})
      assert_receive {:writes, 2_000}, 1_000
      refute Process.alive?(reader)
    end
  end

  test "a reader waiting for credit terminates when the dispatcher dies" do
    server = start_supervised!({Server, []})
    parent = self()
    io = spawn(fn -> blocked_io(parent) end)

    dispatcher =
      spawn(fn ->
        Process.group_leader(self(), io)

        Stdio.run(server,
          input: fn ->
            send(parent, {:reader, self()})
            {:oversized, :message_too_large}
          end
        )
      end)

    on_exit(fn ->
      Process.exit(dispatcher, :kill)
      Process.exit(io, :kill)
    end)

    assert_receive {:reader, reader}, 1_000
    assert_receive {:blocked, ^dispatcher}, 1_000
    monitor = Process.monitor(reader)
    Process.exit(dispatcher, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^reader, :normal}, 1_000
  end

  test "stdio frame reader keeps retained memory proportional to input and enforces exact byte cap" do
    cap = 128_000
    server = start_supervised!({Server, rate_limits: false, max_json_bytes: cap})

    assert :ok =
             Server.register_tool(server, "echo_len", %{
               input_schema: %{
                 "type" => "object",
                 "required" => ["payload"],
                 "properties" => %{"payload" => %{"type" => "string"}}
               },
               handler: fn %{"payload" => payload}, _ctx ->
                 {:ok, %{"len" => byte_size(payload)}}
               end
             })

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    template =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{"name" => "echo_len", "arguments" => %{"payload" => ""}, "_meta" => meta}
      }) <> "\n"

    pad_len = cap - byte_size(template)
    assert pad_len > 0

    at_cap_frame =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{
          "name" => "echo_len",
          "arguments" => %{"payload" => String.duplicate("a", pad_len)},
          "_meta" => meta
        }
      }) <> "\n"

    assert byte_size(at_cap_frame) == cap

    over_cap_frame =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: %{
          "name" => "echo_len",
          "arguments" => %{"payload" => String.duplicate("b", pad_len + 1)},
          "_meta" => meta
        }
      }) <> "\n"

    assert byte_size(over_cap_frame) == cap + 1

    trailing_call =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: %{
          "name" => "echo_len",
          "arguments" => %{"payload" => "ok"},
          "_meta" => meta
        }
      }) <> "\n"

    stream = at_cap_frame <> over_cap_frame <> trailing_call
    parent = self()
    sample_offset = cap - 1

    io =
      spawn(fn ->
        measuring_io(stream, 0, sample_offset, parent, [])
      end)

    {dispatcher, monitor} =
      spawn_monitor(fn ->
        Process.group_leader(self(), io)

        send(
          parent,
          {:done, Stdio.run(server, max_message_bytes: cap, eof_grace_ms: 1_000)}
        )
      end)

    on_exit(fn ->
      Process.exit(dispatcher, :kill)
      Process.exit(io, :kill)
    end)

    assert_receive {:reader_memory, reader_memory, off_heap_binary_bytes}, 10_000
    assert_receive {:done, :ok}, 10_000
    assert_receive {:DOWN, ^monitor, :process, ^dispatcher, :normal}, 1_000

    # At cap = 128_000 bytes, one list cell + 1-byte heap binary per byte retains > 5 MB;
    # chunked accumulation keeps both process heap and off-heap binary memory proportional
    # to the frame size.
    assert reader_memory < 500_000,
           "expected reader process memory < 500_000 bytes at #{cap}-byte frame cap, got #{reader_memory}"

    assert reader_memory + off_heap_binary_bytes < 750_000,
           "expected total reader memory < 750_000 bytes at #{cap}-byte frame cap, got #{reader_memory + off_heap_binary_bytes}"

    send(io, {:get_outputs, self()})
    assert_receive {:outputs, outputs}, 1_000

    messages =
      outputs
      |> IO.iodata_to_binary()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    at_cap_response = Enum.find(messages, &(&1["id"] == 1))
    assert at_cap_response["result"]["structuredContent"] == %{"len" => pad_len}

    oversized_error = Enum.find(messages, &(is_nil(&1["id"]) and is_map(&1["error"])))
    assert oversized_error["error"]["code"] == -32700
    assert oversized_error["error"]["data"]["reason"] == "message_too_large"

    trailing_response = Enum.find(messages, &(&1["id"] == 3))
    assert trailing_response["result"]["structuredContent"] == %{"len" => 2}
  end

  defp measuring_io(stream, offset, sample_offset, parent, outputs) do
    receive do
      {:io_request, from, reply_as, {:get_chars, _encoding, _prompt, 1}} ->
        if offset == sample_offset do
          :erlang.garbage_collect(from)
          {:memory, mem} = :erlang.process_info(from, :memory)
          {:binary, bins} = :erlang.process_info(from, :binary)
          off_heap = Enum.reduce(bins, 0, fn {_id, size, _refc}, acc -> acc + size end)
          send(parent, {:reader_memory, mem, off_heap})
        end

        if offset < byte_size(stream) do
          byte = :binary.copy(:binary.part(stream, offset, 1))
          send(from, {:io_reply, reply_as, byte})
          measuring_io(stream, offset + 1, sample_offset, parent, outputs)
        else
          send(from, {:io_reply, reply_as, :eof})
          measuring_io(stream, offset, sample_offset, parent, outputs)
        end

      {:io_request, from, reply_as, {:put_chars, _encoding, chars}} ->
        send(from, {:io_reply, reply_as, :ok})
        measuring_io(stream, offset, sample_offset, parent, [outputs, chars])

      {:io_request, from, reply_as, {:put_chars, _encoding, mod, fun, args}} ->
        chars = apply(mod, fun, args)
        send(from, {:io_reply, reply_as, :ok})
        measuring_io(stream, offset, sample_offset, parent, [outputs, chars])

      {:get_outputs, caller} ->
        send(caller, {:outputs, outputs})
    end
  end

  defp blocked_io(parent) do
    receive do
      {:io_request, from, reply_as, _request} ->
        send(parent, {:blocked, from})

        receive do
          :release -> send(from, {:io_reply, reply_as, :ok})
        end

        io_loop(1)
    end
  end

  defp io_loop(count) do
    receive do
      {:io_request, from, reply_as, _request} ->
        send(from, {:io_reply, reply_as, :ok})
        io_loop(count + 1)

      {:count, from} ->
        send(from, {:writes, count})
        io_loop(count)
    end
  end
end
