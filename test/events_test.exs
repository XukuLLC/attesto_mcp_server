defmodule AttestoMCP.Server.EventsTest do
  # The token factory installs its signing key globally.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.API

  @resource "https://mcp.example.com/mcp"
  @modern "2026-07-28"
  @extension "io.modelcontextprotocol/events"
  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @scope "incidents.read"
  @read AttestoMCP.Scopes.resources_read()

  # A replayable source. The cursor is the number of events already seen.
  setup do
    {:ok, log} = Agent.start_link(fn -> %{events: [], fail: nil} end)
    %{log: log}
  end

  defp append(log, ids) do
    Agent.update(log, fn state ->
      update_in(state.events, &(&1 ++ Enum.map(ids, fn id -> %{"id" => id} end)))
    end)
  end

  defp fail_with(log, reason), do: Agent.update(log, &%{&1 | fail: reason})

  def events(request, context, log, parent) do
    send(parent, {:handler, request, context})
    %{events: events, fail: fail} = Agent.get(log, & &1)

    cond do
      fail -> {:error, fail}
      request.arguments["service"] == "secret" -> {:error, :forbidden}
      is_nil(request.cursor) -> {:ok, %{events: [], cursor: "#{length(events)}"}}
      true -> {:ok, batch(events, request)}
    end
  end

  defp batch(events, request) do
    from = String.to_integer(request.cursor)
    page = events |> Enum.drop(from) |> Enum.take(request.max_events)
    to = from + length(page)

    %{
      events: Enum.map(page, &%{event_id: "evt_" <> &1["id"], data: &1}),
      cursor: "#{to}",
      has_more: to < length(events),
      next_poll_ms: 200
    }
  end

  defp definition(log, overrides \\ %{}) do
    Map.merge(
      %{
        description: "A new incident",
        input_schema: %{
          "type" => "object",
          "properties" => %{"service" => %{"type" => "string", "x-mcp-header" => "Service"}},
          "additionalProperties" => false
        },
        payload_schema: %{
          "type" => "object",
          "properties" => %{"id" => %{"type" => "string"}},
          "required" => ["id"]
        },
        required_scopes: [@scope],
        handler: {__MODULE__, :events, [log, self()]}
      },
      overrides
    )
  end

  defp start(log, overrides \\ %{}, opts \\ []) do
    {:ok, server} = Server.start_link(opts)
    :ok = API.register_event(server, "incident.created", definition(log, overrides))
    server
  end

  defp call(server, method, params, scopes \\ [@scope], opts \\ []) do
    {_id, response} =
      Server.dispatch(
        server,
        %{kind: :request, id: 1, method: method, params: Map.merge(meta(), params)},
        %{principal: "user", scopes: scopes},
        [version: @modern] ++ opts
      )

    response
  end

  defp invalid_result, do: [:attesto_mcp_server, :event, :invalid_result]

  defp meta do
    %{
      "_meta" => %{
        "io.modelcontextprotocol/protocolVersion" => @modern,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    }
  end

  describe "discovery" do
    test "the extension is advertised only when an event type is registered", %{log: log} do
      {:ok, server} = Server.start_link([])
      refute call(server, "server/discover", %{})["result"]["capabilities"]["extensions"]

      for method <- ~w(events/list events/poll events/stream events/subscribe) do
        assert %{"error" => %{"code" => -32_601}} = call(server, method, %{})
      end

      :ok = API.register_event(server, "incident.created", definition(log))

      assert %{@extension => %{}} =
               call(server, "server/discover", %{})["result"]["capabilities"]["extensions"]
    end

    test "events/list returns the descriptor to callers who hold its scopes", %{log: log} do
      server = start(log)

      assert %{"resultType" => "complete", "events" => [event]} =
               call(server, "events/list", %{})["result"]

      assert %{
               "name" => "incident.created",
               "description" => "A new incident",
               "delivery" => ["poll", "push"],
               "inputSchema" => %{"type" => "object"},
               "payloadSchema" => %{"required" => ["id"]}
             } = event

      assert %{"events" => []} = call(server, "events/list", %{}, ["other"])["result"]
    end

    test "earlier revisions do not offer events", %{log: log} do
      server = start(log)

      assert {1, %{"error" => %{"code" => -32_601}}} =
               Server.dispatch(
                 server,
                 %{kind: :request, id: 1, method: "events/list", params: %{}},
                 %{principal: "user", scopes: [@scope]},
                 version: "2025-11-25"
               )
    end

    test "registration rejects definitions that cannot be served", %{log: log} do
      {:ok, server} = Server.start_link([])

      for bad <- [
            %{delivery: ["webhook"]},
            %{delivery: []},
            %{delivery: [:poll, :poll]},
            %{handler: nil},
            %{name: "other"},
            %{required_scope: ["admin"]},
            %{"requiredScope" => ["admin"]},
            %{output_schema: %{}},
            %{input_schema: %{"type" => "string"}},
            %{payload_schema: true}
          ] do
        assert {:error, _reason} = API.register_event(server, "e", definition(log, bad))
      end
    end
  end

  describe "events/poll" do
    test "starts from now, then returns later events in pages", %{log: log} do
      append(log, ["old"])
      server = start(log)
      poll = &call(server, "events/poll", Map.put(&1, "name", "incident.created"))["result"]

      assert %{
               "events" => [],
               "cursor" => "1",
               "truncated" => false,
               "hasMore" => false,
               "nextPollMs" => 5_000
             } = poll.(%{"cursor" => nil, "maxAgeMs" => 10})

      # A null cursor has nothing to replay, so the age bound is not passed on.
      assert_receive {:handler, %{cursor: nil, max_age_ms: nil, mode: :poll}, _}

      append(log, ["a", "b", "c"])

      assert %{"events" => [a, b], "cursor" => "3", "hasMore" => true, "nextPollMs" => 200} =
               poll.(%{"cursor" => "1", "maxEvents" => 2, "maxAgeMs" => 10})

      assert %{"eventId" => "evt_a", "name" => "incident.created", "data" => %{"id" => "a"}} = a
      assert {:ok, _, _} = DateTime.from_iso8601(b["timestamp"])
      assert_receive {:handler, %{cursor: "1", max_age_ms: 10, max_events: 2}, context}
      assert context.principal == "user"

      assert %{"events" => [%{"eventId" => "evt_c"}], "hasMore" => false} =
               poll.(%{"cursor" => "3"})
    end

    test "answers invalid subscriptions with the extension's error codes", %{log: log} do
      server = start(log)
      error = &call(server, "events/poll", &1, &2)["error"]
      name = %{"name" => "incident.created"}

      assert %{"code" => -32_023, "data" => %{"kind" => "event"}} =
               error.(%{"name" => "missing"}, [@scope])

      # An event the caller may not use looks unregistered.
      assert %{"code" => -32_023} = error.(name, ["other"])
      refute_received {:handler, _, _}

      assert %{"code" => -32_024} =
               error.(Map.put(name, "arguments", %{"service" => "secret"}), [@scope])

      for bad <- [
            %{"arguments" => %{"unknown" => 1}},
            %{"arguments" => []},
            %{"cursor" => 1},
            %{"cursor" => ""},
            %{"maxAgeMs" => -1},
            %{"maxEvents" => 0}
          ] do
        assert %{"code" => -32_602} = error.(Map.merge(name, bad), [@scope])
      end

      assert %{"code" => -32_026, "data" => %{"feature" => "deliveryMode"}} =
               call(server, "events/subscribe", name)["error"]
    end

    test "a poll is an opening run only when it starts from now", %{log: log} do
      server = start(log)
      name = %{"name" => "incident.created"}

      call(server, "events/poll", name)
      assert_receive {:handler, %{opening: true, cursor: nil}, _}
      call(server, "events/poll", Map.put(name, "cursor", "0"))
      assert_receive {:handler, %{opening: false, cursor: "0"}, _}
    end

    test "a handler can return an error the client may read", %{log: log} do
      server = start(log)
      fail_with(log, AttestoMCP.Server.Result.error("Feed is offline", "feed_offline"))

      error = call(server, "events/poll", %{"name" => "incident.created"})["error"]
      assert inspect(error) =~ "Feed is offline"
      assert inspect(error) =~ "feed_offline"
    end

    test "the test helpers list and poll event types", %{log: log} do
      server = start(log)
      opts = [scopes: [@scope]]

      assert %{"result" => %{"events" => [%{"name" => "incident.created"}]}} =
               AttestoMCP.Server.Test.list_events(server, opts)

      assert %{"result" => %{"events" => [], "cursor" => "0"}} =
               AttestoMCP.Server.Test.poll_event(server, "incident.created", %{}, opts)

      append(log, ["a", "b"])

      assert %{"result" => %{"events" => [%{"eventId" => "evt_a"}], "hasMore" => true}} =
               AttestoMCP.Server.Test.poll_event(
                 server,
                 "incident.created",
                 %{"service" => "api"},
                 opts ++ [cursor: "0", max_events: 1, max_age_ms: 60_000]
               )

      assert_receive {:handler, %{max_age_ms: 60_000, arguments: %{"service" => "api"}}, _}

      assert_raise ArgumentError, ~r/events\/poll is defined only/, fn ->
        AttestoMCP.Server.Test.poll_event(server, "incident.created", %{},
          protocol_version: "2025-11-25"
        )
      end
    end

    test "a type without a mode refuses that mode", %{log: log} do
      server = start(log, %{delivery: [:push]})

      assert %{"code" => -32_026, "data" => %{"feature" => "deliveryMode", "value" => "poll"}} =
               call(server, "events/poll", %{"name" => "incident.created"})["error"]
    end

    test "a handler result that breaks the contract is an internal error" do
      event = %{event_id: "e", data: %{"id" => "x"}}

      for {bad, cursor} <- [
            {%{events: []}, "1"},
            {%{events: [event], cursor: "2"}, nil},
            {%{events: [%{event | data: %{}}], cursor: "2"}, "1"},
            {%{events: [event, event], cursor: "2"}, "1"},
            {%{events: [Map.put(event, :timestamp, "today")], cursor: "2"}, "1"},
            {:nope, "1"}
          ] do
        {:ok, server} = Server.start_link([])

        :ok =
          API.register_event(server, "e", %{
            payload_schema: %{"type" => "object", "required" => ["id"]},
            handler: fn _, _ -> {:ok, bad} end
          })

        assert %{"code" => -32_603} =
                 call(server, "events/poll", %{
                   "name" => "e",
                   "cursor" => cursor,
                   "maxEvents" => 1
                 })["error"]
      end
    end

    test "telemetry names the event that made a batch invalid" do
      ref = :telemetry_test.attach_event_handlers(self(), [name = invalid_result()])
      on_exit(fn -> :telemetry.detach(ref) end)
      good = %{event_id: "good", data: %{"id" => "x"}}

      for {batch, expected} <- [
            {[good, %{good | event_id: String.duplicate("e", 257)}],
             %{reason: :event_id_invalid, event_id: String.duplicate("e", 256)}},
            {[good, %{event_id: 7, data: %{"id" => "x"}}],
             %{reason: :event_id_invalid, event_id: nil}},
            {[good, %{event_id: "bad", data: %{"id" => "private", "n" => "private"}}],
             %{reason: :payload_schema_mismatch, event_id: "bad", detail: "/n: type"}},
            {[%{good | data: "text"}], %{reason: :event_data_invalid, event_id: "good"}},
            {[Map.put(good, :timestamp, "today")],
             %{reason: :event_timestamp_invalid, event_id: "good"}},
            {[Map.put(good, :cursor, "")], %{reason: :event_cursor_invalid, event_id: "good"}},
            {[Map.put(good, :_meta, 1)], %{reason: :event_meta_invalid, event_id: "good"}},
            {[:nope], %{reason: :event_invalid}},
            {:nope, %{reason: :events_invalid}},
            {List.duplicate(good, 101), %{reason: :too_many_events}}
          ] do
        {:ok, server} = Server.start_link(telemetry_metadata: %{mount: "a"})

        :ok =
          API.register_event(server, "e", %{
            payload_schema: %{
              "type" => "object",
              "properties" => %{"n" => %{"type" => "integer"}},
              "required" => ["id"]
            },
            handler: fn _, _ -> {:ok, %{events: batch, cursor: "2"}} end
          })

        assert %{"code" => -32_603, "data" => data} =
                 call(server, "events/poll", %{"name" => "e", "cursor" => "1"})["error"]

        assert data == %{"reason" => "invalid_event_result"}
        assert_receive {^name, ^ref, %{count: 1}, metadata}

        assert Map.take(metadata, [:reason, :event_id, :detail]) == expected

        assert %{primitive_type: :event, primitive_identity: "e", method: "events/poll"} =
                 metadata

        assert metadata.mount == "a"
        refute inspect(metadata) =~ "private"
      end
    end

    test "private handler failures stay private", %{log: log} do
      server = start(log)
      fail_with(log, "db password wrong")

      error = call(server, "events/poll", %{"name" => "incident.created"})["error"]
      assert error["code"] == -32_603
      refute inspect(error) =~ "password"
    end
  end

  describe "over HTTP" do
    setup %{log: log} do
      config = AttestoMCP.Test.Factory.config()
      server = start(log, %{}, event_heartbeat_ms: 1_000)

      plug =
        Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [config: config, resource: @resource],
          subscription_timeout: 1_500
        )

      token = AttestoMCP.Test.Factory.access_token(config, scopes: [@read, @scope])
      %{config: config, server: server, plug: plug, token: token}
    end

    test "events/poll checks the scope and the mirrored headers", context do
      params = %{"name" => "incident.created", "arguments" => %{"service" => "db"}}
      headers = [{"mcp-name", "incident.created"}, {"mcp-param-service", "db"}]

      ok = post(context, "events/poll", params, headers)
      assert ok.status == 200
      assert %{"result" => %{"cursor" => "0"}} = Jason.decode!(ok.resp_body)

      for bad <- [
            [],
            [{"mcp-name", "other"}, {"mcp-param-service", "db"}],
            [{"mcp-name", "incident.created"}],
            [{"mcp-name", "incident.created"}, {"mcp-param-service", "web"}]
          ] do
        refused = post(context, "events/poll", params, bad)
        assert refused.status == 400
        assert %{"error" => %{"code" => -32_020}} = Jason.decode!(refused.resp_body)
      end

      limited = AttestoMCP.Test.Factory.access_token(context.config, scopes: [@scope])
      refused = post(%{context | token: limited}, "events/poll", params, headers)
      assert refused.status == 403
    end

    test "an invalid events/stream is a JSON error and opens no stream", context do
      conn =
        post(context, "events/stream", %{"name" => "missing"}, [{"mcp-name", "missing"}])

      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
      assert %{"id" => 7, "error" => %{"code" => -32_023}} = Jason.decode!(conn.resp_body)
    end

    test "a stream resumes from its cursor and delivers in order", context do
      append(context.log, ["a", "b"])
      stream = open(context, %{"cursor" => "0", "heartbeatMs" => 1})
      # A resumed stream opens too. Only its first run says so.
      assert_receive {:handler, %{cursor: "0", mode: :push, opening: true}, _}, 1_000
      assert_receive {:handler, %{cursor: "2", mode: :push, opening: false}, _}, 1_000

      # Without a signal the next run is 200 ms away, set by next_poll_ms.
      append(context.log, ["c"])
      messages = finish(stream)

      assert [
               %{"method" => "notifications/events/active", "params" => active}
               | rest
             ] = messages

      # The batch cursor is past undelivered events, so it is not handed out yet.
      assert %{"cursor" => "0", "truncated" => false, "heartbeatMs" => 1_000} = active

      events = for %{"method" => "notifications/events/event", "params" => p} <- rest, do: p
      assert Enum.map(events, & &1["eventId"]) == ["evt_a", "evt_b", "evt_c"]
      assert Enum.map(events, & &1["cursor"]) == ["0", "2", "3"]

      assert Enum.any?(
               rest,
               &match?(%{"method" => "notifications/events/heartbeat", "params" => _}, &1)
             )

      for %{"params" => params} <- messages, do: assert(params["_meta"][@subscription_id] == 7)

      assert %{"id" => 7, "result" => %{"resultType" => "complete", "_meta" => meta} = final} =
               List.last(messages)

      assert meta[@subscription_id] == 7
      assert map_size(final) == 2
    end

    test "notify_event wakes a waiting stream", context do
      stream = open(context, %{"cursor" => nil})
      assert_receive {:handler, %{cursor: nil}, _}, 1_000
      append(context.log, ["a"])
      # The first batch asked for the default five-second interval.
      refute_receive {:handler, _, _}, 300
      assert :ok = API.notify_event(context.server, "incident.created")
      assert_receive {:handler, %{cursor: "0"}, _}, 1_000
      assert "evt_a" in for(%{"params" => %{"eventId" => id}} <- finish(stream), do: id)

      assert Registry.lookup(
               AttestoMCP.Server.Events.wakeups(),
               {context.server, "incident.created"}
             ) == []
    end

    test "a handler run that would outlast the heartbeat is cut short and retried", context do
      parent = self()

      :ok =
        API.register_event(context.server, "slow", %{
          handler: fn request, _ ->
            send(parent, {:slow, request.cursor})
            if request.cursor == "1", do: Process.sleep(:infinity)
            {:ok, %{events: [], cursor: "1", next_poll_ms: 0}}
          end
        })

      stream =
        Task.async(fn ->
          post(context, "events/stream", %{"name" => "slow"}, [{"mcp-name", "slow"}])
        end)

      messages = finish(stream)
      methods = Enum.map(messages, & &1["method"])
      assert_received {:slow, nil}
      assert_received {:slow, "1"}
      assert "notifications/events/error" in methods
      refute "notifications/events/terminated" in methods
    end

    test "a selected-definition policy needs only the event's own scope", context do
      plug =
        Server.Plug.init(
          server: context.server,
          path: "/mcp",
          auth: [config: context.config, resource: @resource],
          scope_policy: %{
            "events/list" => :visible_definitions,
            "events/poll" => :selected_definition,
            "events/stream" => :selected_definition
          },
          subscription_timeout: 1_000
        )

      token = AttestoMCP.Test.Factory.access_token(context.config, scopes: [@scope])
      context = %{context | plug: plug, token: token}
      stream = open(context, %{"cursor" => "0"})
      assert_receive {:handler, %{cursor: "0"}, _}, 1_000
      append(context.log, ["a"])
      assert "evt_a" in for(%{"params" => %{"eventId" => id}} <- finish(stream), do: id)

      other = AttestoMCP.Test.Factory.access_token(context.config, scopes: ["other"])

      refused =
        post(%{context | token: other}, "events/stream", %{"name" => "incident.created"}, [
          {"mcp-name", "incident.created"}
        ])

      assert %{"error" => %{"code" => -32_023}} = Jason.decode!(refused.resp_body)
    end

    test "a dropped connection releases the stream", context do
      plug =
        {Server.Plug,
         server: context.server, path: "/mcp", auth: [config: context.config, resource: @resource]}

      bandit =
        start_supervised!({Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false})

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 7,
          "method" => "events/stream",
          "params" => Map.put(meta(), "name", "incident.created")
        })

      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: true])

      :ok =
        :gen_tcp.send(socket, [
          "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1:#{port}\r\n",
          "accept: application/json, text/event-stream\r\ncontent-type: application/json\r\n",
          "mcp-protocol-version: #{@modern}\r\nmcp-method: events/stream\r\n",
          "mcp-name: incident.created\r\nauthorization: Bearer #{context.token}\r\n",
          "content-length: #{byte_size(body)}\r\n\r\n",
          body
        ])

      assert "notifications/events/active" in read_until(socket, "notifications/events/active")
      key = {context.server, "incident.created"}
      wakeups = AttestoMCP.Server.Events.wakeups()
      assert [_] = Registry.lookup(wakeups, key)
      :ok = :gen_tcp.close(socket)

      # The next heartbeats find the socket closed.
      assert Enum.any?(1..100, fn _ ->
               Process.sleep(50)
               Registry.lookup(wakeups, key) == []
             end)
    end

    defp read_until(socket, text, seen \\ "") do
      if seen =~ text do
        [text]
      else
        assert_receive {:tcp, ^socket, data}, 2_000
        read_until(socket, text, seen <> data)
      end
    end

    test "losing access ends the subscription", context do
      stream = open(context, %{"cursor" => "0"})
      assert_receive {:handler, _, _}, 1_000
      fail_with(context.log, :forbidden)
      messages = finish(stream)

      assert %{"params" => %{"error" => %{"code" => -32_024}}} =
               Enum.find(messages, &(&1["method"] == "notifications/events/terminated"))

      assert %{"id" => 7, "result" => _} = List.last(messages)
    end

    test "removing the event type ends the subscription", context do
      stream = open(context, %{"cursor" => "0"})
      assert_receive {:handler, _, _}, 1_000
      assert :ok = API.replace_catalog(context.server, [])

      assert %{"params" => %{"error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}}} =
               Enum.find(
                 finish(stream),
                 &(&1["method"] == "notifications/events/terminated")
               )
    end

    test "a failed run is reported and the stream stays open", context do
      stream = open(context, %{"cursor" => "0", "heartbeatMs" => 1_000})
      assert_receive {:handler, _, _}, 1_000
      fail_with(context.log, :upstream_down)
      assert_receive {:handler, _, _}, 1_000
      fail_with(context.log, nil)
      append(context.log, ["a"])
      messages = finish(stream)

      methods = Enum.map(messages, & &1["method"])
      assert "notifications/events/error" in methods
      refute "notifications/events/terminated" in methods
      assert "evt_a" in for(%{"params" => %{"eventId" => id}} <- messages, do: id)
    end

    test "a token that expires ends the stream without ending the subscription", context do
      now = System.system_time(:second)

      token =
        AttestoMCP.Test.Factory.access_token(context.config, scopes: [@read, @scope], ttl: 1)

      stream = open(%{context | token: token}, %{"cursor" => "0"})
      messages = finish(stream)
      methods = Enum.map(messages, & &1["method"])

      refute "notifications/events/terminated" in methods
      assert %{"id" => 7, "result" => _} = List.last(messages)
      assert System.system_time(:second) - now <= 3
    end

    test "open streams do not use up request concurrency", %{log: log} = context do
      server = start(log, %{}, max_concurrency: 2, per_principal_concurrency: 2)

      plug =
        Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [config: context.config, resource: @resource],
          subscription_timeout: 1_000
        )

      context = %{context | plug: plug, server: server}

      # Opened one at a time, since the opening run of each does count.
      streams =
        for _ <- 1..5 do
          stream = open(context, %{"cursor" => nil})
          assert_receive {:handler, _, _}, 1_000
          Process.sleep(30)
          stream
        end

      for stream <- streams, do: assert([%{"method" => _} | _] = finish(stream))
    end

    defp open(context, params) do
      Task.async(fn ->
        post(
          context,
          "events/stream",
          Map.put(params, "name", "incident.created"),
          [{"mcp-name", "incident.created"}]
        )
      end)
    end

    defp finish(stream) do
      conn = Task.await(stream, 5_000)
      assert conn.status == 200, conn.resp_body
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
      for "data: " <> json <- String.split(conn.resp_body, "\n"), do: Jason.decode!(json)
    end

    defp post(context, method, params, headers) do
      body = %{
        "jsonrpc" => "2.0",
        "id" => 7,
        "method" => method,
        "params" => Map.merge(meta(), params)
      }

      conn =
        conn(:post, "/mcp", Jason.encode!(body))
        |> put_req_header("accept", "application/json, text/event-stream")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", @modern)
        |> put_req_header("mcp-method", method)
        |> put_req_header("authorization", "Bearer " <> context.token)

      headers
      |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
      |> Server.Plug.call(context.plug)
    end
  end

  test "stdio streams share stdout and stop on cancellation without a response", %{log: log} do
    server = start(log)
    parent = self()

    stream = fn id ->
      %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "events/stream",
        "params" =>
          Map.merge(meta(), %{"name" => "incident.created", "cursor" => "0", "heartbeatMs" => 1})
      }
    end

    cancel = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 1}
    }

    {:ok, lines} = Agent.start_link(fn -> [stream.(1), stream.(2)] end)

    input = fn ->
      case Agent.get_and_update(lines, &{List.first(&1), Enum.drop(&1, 1)}) do
        nil ->
          send(parent, {:input_waiting, self()})

          receive do
            {:line, line} -> Jason.encode!(line) <> "\n"
            :eof -> :eof
          after
            5_000 -> :eof
          end

        line ->
          Jason.encode!(line) <> "\n"
      end
    end

    runner =
      Task.async(fn ->
        capture_io(fn ->
          Server.Stdio.run(server, principal: "user", scopes: [@read, @scope], input: input)
        end)
      end)

    assert_receive {:input_waiting, reader}, 1_000
    for _ <- 1..2, do: assert_receive({:handler, %{cursor: "0"}, _}, 1_000)
    send(reader, {:line, cancel})
    assert_receive {:input_waiting, ^reader}, 1_000
    Process.sleep(300)
    append(log, ["late"])
    Process.sleep(500)
    send(reader, :eof)

    messages =
      runner |> Task.await() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    subscribers = fn kind ->
      for %{"method" => "notifications/events/" <> ^kind, "params" => params} <- messages,
          do: params["_meta"][@subscription_id]
    end

    assert Enum.sort(subscribers.("active")) == [1, 2]
    assert subscribers.("event") == [2]
    refute Enum.any?(messages, &(&1["id"] == 1))
  end
end
