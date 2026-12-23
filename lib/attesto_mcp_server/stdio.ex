defmodule AttestoMCP.Server.Stdio do
  @moduledoc "Line-delimited stdio adapter over the shared protocol core."

  alias AttestoMCP.Server
  alias AttestoMCP.Server.{Error, Events, JSONRPC, Protocol, Schema, Telemetry}

  @legacy "2025-11-25"
  @legacy_versions [@legacy, "2025-06-18"]
  @frame_chunk_bytes 1_024
  @adapter_only_options [
    :context,
    :input,
    :principal,
    :tenant,
    :scopes,
    :on_server_request,
    :eof_grace_ms
  ]

  @doc "Run until stdin reaches EOF. Only compact JSON-RPC messages go to stdout."
  @spec run(pid() | atom(), keyword()) :: term()
  def run(server, opts \\ []) do
    Telemetry.execute([:stdio, :start], %{system_time: System.system_time()}, %{transport: :stdio})

    context = Keyword.get(opts, :context, stdio_context(opts))
    owner = AttestoMCP.Server.InteractionOwner.from_context(context)

    session_binding =
      if Enum.any?([owner.issuer, owner.subject, owner.client_id], &(not is_nil(&1))),
        do: owner,
        else: context_principal(context)

    context = Map.put(context, :session_binding, session_binding)
    # The default stays conservative because the live-pipe fallback reads one
    # byte at a time to guarantee prompt newline delivery without retaining an
    # unterminated peer frame. Hosts handling larger bounded frames must opt in.
    server_options = Server.options(server)
    json_budget = server_options[:max_json_bytes] || Schema.default_instance_bytes()
    opts = Keyword.put(opts, :pending_limit, server_options[:max_queue] || 128)
    max = Keyword.get(opts, :max_message_bytes, min(64_000, json_budget))

    unless is_integer(max) and max >= Schema.min_allowed_instance_bytes() and max <= json_budget do
      raise ArgumentError,
            ":max_message_bytes must be between #{Schema.min_allowed_instance_bytes()} and #{json_budget}"
    end

    input = Keyword.get(opts, :input, fn -> read_bounded_frame(max) end)

    unless is_function(input, 0) do
      raise ArgumentError, ":input must be a zero-arity function"
    end

    with {:ok, legacy_session} <-
           AttestoMCP.Server.new_session(
             server,
             context.session_binding,
             Map.get(context, :tenant) || Map.get(context, "tenant")
           ) do
      context = Map.put(context, :legacy_session_id, legacy_session.id)
      parent = self()

      {reader, reader_monitor} =
        spawn_monitor(fn -> read_loop(parent, input, Process.monitor(parent)) end)

      Process.put(:attesto_mcp_stdio_pending, %{})
      # A stdio frame has its own transport ceiling.  Keep output under the
      # declared frame bound even when the server's value/schema budget is
      # larger.
      Process.put(:attesto_mcp_stdio_json_budget, max)

      try do
        loop(server, context, opts, max, reader, reader_monitor, %{})
      after
        stop_pending(Process.get(:attesto_mcp_stdio_pending, %{}))
        Process.delete(:attesto_mcp_stdio_pending)
        Process.delete(:attesto_mcp_stdio_json_budget)
        AttestoMCP.Server.delete_session(server, legacy_session.id)
        if Process.alive?(reader), do: Process.exit(reader, :kill)
        Process.demonitor(reader_monitor, [:flush])

        Telemetry.execute([:stdio, :stop], %{count: 1}, %{
          transport: :stdio,
          outcome: :closed
        })
      end
    else
      {:error, :session_store_unavailable} ->
        Telemetry.execute([:stdio, :stop], %{count: 1}, %{
          transport: :stdio,
          outcome: :unavailable
        })

        {:error, :session_store_unavailable}

      {:error, reason}
      when reason in [
             :nonportable_binding,
             :binding_too_large,
             :record_too_large,
             :session_limit
           ] ->
        Telemetry.execute([:stdio, :stop], %{count: 1}, %{
          transport: :stdio,
          outcome: :rejected
        })

        {:error, reason}

      {:error, _reason} ->
        Telemetry.execute([:stdio, :stop], %{count: 1}, %{
          transport: :stdio,
          outcome: :unavailable
        })

        {:error, :session_store_unavailable}
    end
  end

  @doc "Starts a server, runs until EOF, and raises on an adapter startup failure."
  @spec main(keyword()) :: :ok | no_return()
  def main(opts \\ []) do
    # Adapter controls belong to run/2. Keep them out of server startup so a
    # normal command-line invocation can provide identity/input callbacks
    # without weakening the server's unknown-option validation.
    server_opts = Keyword.drop(opts, @adapter_only_options)
    {:ok, server} = AttestoMCP.Server.start_link(server_opts)

    try do
      case run(server, opts) do
        :ok -> :ok
        {:error, reason} -> raise RuntimeError, "stdio adapter failed: #{reason}"
      end
    after
      if Process.alive?(server), do: GenServer.stop(server)
    end
  end

  defp read_loop(parent, input, monitor) do
    case read_input(input) do
      :eof ->
        send(parent, :stdio_eof)

      {:error, reason} ->
        send(parent, {:stdio_error, reason})

      {:oversized, reason} ->
        send(parent, {:stdio_oversized, reason})
        await_credit(parent, input, monitor)

      line when is_binary(line) ->
        send(parent, {:stdio_line, line})
        await_credit(parent, input, monitor)

      _other ->
        send(parent, {:stdio_error, :invalid_reader_result})
    end
  end

  # Keep the exception boundary out of the tail-recursive credit loop so a
  # long stream does not retain one catch frame per message.
  defp read_input(input) do
    input.()
  rescue
    _ -> {:error, :reader_failure}
  catch
    _, _ -> {:error, :reader_failure}
  end

  # One frame (including an oversized-frame notice) may be outstanding. The
  # dispatcher returns credit only after admission/rejection and any write.
  defp await_credit(parent, input, monitor) do
    receive do
      {:stdio_credit, ^parent} -> read_loop(parent, input, monitor)
      {:DOWN, ^monitor, :process, ^parent, _reason} -> :ok
    end
  end

  defp read_bounded_frame(max) when is_integer(max) and max > 0 do
    read_bounded_frame(max, [], [], 0, 0, false)
  end

  # Keep the one-byte read contract for live pipes (a larger IO.read can wait
  # for the requested size on OTP 27). Flush pending reads into binary chunks
  # every @frame_chunk_bytes bytes so accumulation stays linear in time while
  # keeping retained memory proportional to the frame size rather than one list
  # cell and one heap binary per input byte.
  defp read_bounded_frame(max, chunks, pending, pending_size, size, discarding) do
    case IO.read(:stdio, 1) do
      :eof ->
        cond do
          discarding -> {:oversized, :message_too_large}
          size == 0 -> :eof
          true -> finalize_frame(chunks, pending)
        end

      {:error, reason} ->
        {:error, reason}

      "\n" ->
        if discarding or size + 1 > max,
          do: {:oversized, :message_too_large},
          else: finalize_frame(chunks, ["\n" | pending])

      chunk when is_binary(chunk) ->
        if discarding do
          read_bounded_frame(max, [], [], 0, 0, true)
        else
          chunk_bytes = byte_size(chunk)
          next_size = size + chunk_bytes

          if next_size > max do
            read_bounded_frame(max, [], [], 0, 0, true)
          else
            next_pending = [chunk | pending]
            next_pending_size = pending_size + chunk_bytes

            if next_pending_size >= @frame_chunk_bytes do
              flushed = IO.iodata_to_binary(Enum.reverse(next_pending))
              read_bounded_frame(max, [flushed | chunks], [], 0, next_size, false)
            else
              read_bounded_frame(max, chunks, next_pending, next_pending_size, next_size, false)
            end
          end
        end
    end
  end

  defp finalize_frame(chunks, []) do
    chunks |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp finalize_frame(chunks, pending) do
    tail = pending |> Enum.reverse() |> IO.iodata_to_binary()
    [tail | chunks] |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp loop(server, context, opts, max, reader, reader_monitor, pending) do
    Process.put(:attesto_mcp_stdio_pending, pending)

    receive do
      {:stdio_line, line} ->
        pending = handle_line(server, context, opts, max, line, pending)
        send(reader, {:stdio_credit, self()})
        loop(server, context, opts, max, reader, reader_monitor, pending)

      {:stdio_event, work_ref, event} ->
        write_request_event(pending, work_ref, event)
        loop(server, context, opts, max, reader, reader_monitor, pending)

      {:stdio_subscription_event, work_ref, subscription_id, event} ->
        deliver_subscription_event(pending, work_ref, subscription_id, event)
        loop(server, context, opts, max, reader, reader_monitor, pending)

      {:mcp_legacy_event, stream_ref, _event_id, event} ->
        if is_function(opts[:on_server_request], 1) and
             event["method"] in ["sampling/createMessage", "elicitation/create", "roots/list"] do
          safe_server_request_callback(opts[:on_server_request], event)
        end

        write(event)
        AttestoMCP.Server.ack_legacy_stream(server, stream_ref)
        loop(server, context, opts, max, reader, reader_monitor, pending)

      {:stdio_result, work_ref, result} ->
        case take_ref(pending, work_ref) do
          {:ok, id, pending} ->
            if result != :notification, do: write(result_response(id, result))
            loop(server, context, opts, max, reader, reader_monitor, pending)

          :missing ->
            loop(server, context, opts, max, reader, reader_monitor, pending)
        end

      {:DOWN, ^reader_monitor, :process, ^reader, reason} ->
        if reason == :normal do
          receive do
            :stdio_eof ->
              deadline =
                System.monotonic_time(:millisecond) +
                  (Keyword.get(opts, :eof_grace_ms) || 100)

              drain_pending(pending, deadline)
              :ok

            {:stdio_error, _reason} ->
              IO.puts(:stderr, "stdio input error")
              stop_pending(pending)
              :ok
          after
            0 ->
              loop(server, context, opts, max, reader, reader_monitor, pending)
          end
        else
          IO.puts(:stderr, "stdio reader stopped")
          stop_pending(pending)
          :ok
        end

      {:DOWN, monitor, :process, _pid, _reason} ->
        case take_monitor(pending, monitor) do
          {:ok, id, pending} ->
            if not is_nil(id),
              do:
                write(JSONRPC.error_response(id, Error.internal(%{"reason" => "worker_failure"})))

            loop(server, context, opts, max, reader, reader_monitor, pending)

          :missing ->
            loop(server, context, opts, max, reader, reader_monitor, pending)
        end

      :stdio_eof ->
        deadline = System.monotonic_time(:millisecond) + (Keyword.get(opts, :eof_grace_ms) || 100)
        drain_pending(pending, deadline)
        :ok

      {:stdio_error, _reason} ->
        IO.puts(:stderr, "stdio input error")
        stop_pending(pending)
        :ok

      {:stdio_oversized, reason} ->
        write(JSONRPC.error_response(nil, Error.parse(%{"reason" => to_string(reason)})))
        send(reader, {:stdio_credit, self()})
        loop(server, context, opts, max, reader, reader_monitor, pending)
    end
  end

  defp handle_line(server, context, opts, max, line, pending) do
    line = String.trim_trailing(line, "\n") |> String.trim_trailing("\r")

    case JSONRPC.decode(line, max_bytes: max) do
      {:ok, %{kind: :notification, method: "notifications/cancelled", params: params}} ->
        cancel_request(server, context, pending, params)

      {:ok, %{kind: :notification, method: "notifications/initialized"} = request} ->
        if legacy_version?(version_for(request)) and mark_legacy_initialized(server, context) do
          start_worker(server, context, opts, request, pending)
        else
          pending
        end

      {:ok, %{kind: :response} = response} ->
        route_legacy_response(server, context, response)
        pending

      {:ok, request} ->
        start_worker(server, context, opts, request, pending)

      {:error, error} ->
        write(JSONRPC.error_response(JSONRPC.recover_id(line, max_bytes: max), error))
        pending
    end
  end

  defp start_worker(server, context, opts, request, pending) do
    if map_size(pending) >= opts[:pending_limit] do
      if not is_nil(Map.get(request, :id)),
        do:
          write(
            JSONRPC.error_response(
              request.id,
              Error.invalid_params(%{"reason" => "concurrency_limit"})
            )
          )

      pending
    else
      admit_worker(server, context, opts, request, pending)
    end
  end

  defp admit_worker(server, context, opts, request, pending) do
    parent = self()
    work_ref = make_ref()
    id = Map.get(request, :id)
    key = if is_nil(id), do: {:notification, work_ref}, else: id

    case request_context(server, context, request) do
      {:error, :not_ready} ->
        if not is_nil(id),
          do:
            write(
              JSONRPC.error_response(
                id,
                Error.invalid_request(%{"reason" => "initialized_notification_required"})
              )
            )

        pending

      {:ok, request_context} ->
        case allow_rate(server, context, request) do
          :ok ->
            if not is_nil(id) and Map.has_key?(pending, key) do
              write(
                JSONRPC.error_response(id, Error.invalid_request(%{"reason" => "duplicate_id"}))
              )

              pending
            else
              start_worker_process(
                server,
                request_context,
                opts,
                request,
                pending,
                id,
                key,
                parent,
                work_ref
              )
            end

          {:error, :rate_limited} ->
            if not is_nil(id),
              do: write(JSONRPC.error_response(id, Error.rate_limited()))

            pending
        end
    end
  end

  defp allow_rate(server, context, request) do
    category =
      case Map.get(request, :method) do
        "completion/complete" ->
          :completion

        method when method in ["subscriptions/listen", "events/stream"] ->
          :subscriptions

        _ ->
          :calls
      end

    key = {:principal, context_principal(context), :stdio}
    AttestoMCP.Server.allow_rate(server, key, category)
  rescue
    _ -> {:error, :rate_limited}
  end

  defp start_worker_process(server, context, opts, request, pending, id, key, parent, work_ref) do
    # Lets legacy initialize check its reply against this frame bound before
    # the session is negotiated.
    frame_bytes = Process.get(:attesto_mcp_stdio_json_budget)

    # A listen's `subscription_timeout` is its whole lifetime, counted from
    # dispatch, as on HTTP. The writer keeps the same deadline with the pending
    # entry and refuses the listen's notifications that reach it later.
    deadline =
      if request.method in ["subscriptions/listen", "events/stream"],
        do:
          System.monotonic_time(:millisecond) +
            (Keyword.get(opts, :subscription_timeout) || 300_000)

    {pid, monitor} =
      spawn_monitor(fn ->
        on_event = fn event -> send(parent, {:stdio_event, work_ref, event}) end

        dispatch_opts = [
          transport: :stdio,
          version: dispatch_version_for(request, context),
          owner: self(),
          timeout: Keyword.get(opts, :request_timeout) || 30_000,
          max_response_bytes: frame_bytes
        ]

        result =
          AttestoMCP.Server.dispatch(
            server,
            request,
            context,
            dispatch_opts ++ [on_event: on_event, request_ref: work_ref, event_stream: :open]
          )

        case result do
          {_id, %{"result" => _} = opened} when request.method == "events/stream" ->
            event_stream(
              server,
              request,
              context,
              opened,
              dispatch_opts,
              parent,
              work_ref,
              deadline
            )

          {response_id, response} when request.method == "subscriptions/listen" ->
            case get_in(response, ["result", "_meta", "io.modelcontextprotocol/subscriptionId"]) do
              subscription_id when is_binary(subscription_id) or is_integer(subscription_id) ->
                subscription_loop(
                  server,
                  parent,
                  work_ref,
                  response_id,
                  response,
                  subscription_id,
                  deadline
                )

              _ ->
                send(parent, {:stdio_result, work_ref, result})
            end

          _ ->
            send(parent, {:stdio_result, work_ref, result})
        end
      end)

    Map.put(pending, key, %{id: id, pid: pid, monitor: monitor, ref: work_ref, deadline: deadline})
  end

  defp event_stream(server, request, context, opened, dispatch_opts, parent, work_ref, deadline) do
    options = AttestoMCP.Server.options(server)

    # The writer refuses only what reaches it after the deadline, which the
    # stream itself then sees and ends on. No reply means the writer is gone.
    emit = fn message, acc ->
      send(parent, {:stdio_subscription_event, work_ref, request.id, message})

      receive do
        {:stdio_subscription_ack, _id, _written_or_refused} -> {:ok, acc}
      after
        max(AttestoMCP.Server.DeadlineLoop.remaining_ms(deadline), 0) + 1_000 -> {:closed, acc}
      end
    end

    Events.stream(
      server,
      request,
      opened,
      [deadline: deadline, event_heartbeat_ms: options[:event_heartbeat_ms]],
      nil,
      emit,
      Events.repoll(server, request, context, dispatch_opts)
    )
    |> case do
      {:final, response, _acc} ->
        send(parent, {:stdio_result, work_ref, {request.id, response}})

      # A cancelled request gets no response; this clears the pending entry.
      {_ended, _acc} ->
        send(parent, {:stdio_result, work_ref, :notification})
    end
  end

  defp cancel_request(server, context, pending, params) do
    request_id = params["requestId"] || params["request_id"]

    case pending[request_id] do
      %{pid: owner} when is_pid(owner) ->
        AttestoMCP.Server.cancel_request(server, context_principal(context), request_id, owner)
        AttestoMCP.Server.cancel_subscription(server, request_id, owner)
        send(owner, {:mcp_event_stream_cancel, request_id})

      _ ->
        :ok
    end

    pending
  end

  # Events and unrelated messages re-enter the receive, so each pass waits
  # only for the time left before the deadline. The deadline is checked before
  # the receive because a receive takes a waiting message ahead of an expired
  # `after`, so a steady flow of events would otherwise keep the subscription
  # open past it.
  defp subscription_loop(
         server,
         parent,
         work_ref,
         response_id,
         response,
         subscription_id,
         deadline
       ) do
    AttestoMCP.Server.DeadlineLoop.run(
      deadline,
      :cont,
      fn _state, remaining ->
        await_subscription_event(
          server,
          parent,
          work_ref,
          response_id,
          response,
          subscription_id,
          deadline,
          remaining
        )
      end,
      fn _state ->
        end_subscription_at_deadline(
          server,
          parent,
          work_ref,
          response_id,
          response,
          subscription_id
        )
      end
    )
  end

  defp await_subscription_event(
         server,
         parent,
         work_ref,
         response_id,
         response,
         subscription_id,
         deadline,
         remaining
       ) do
    receive do
      {:mcp_subscription, ^work_ref, ^subscription_id, event} ->
        send(parent, {:stdio_subscription_event, work_ref, subscription_id, event})

        receive do
          {:stdio_subscription_ack, ^subscription_id, :ok} ->
            AttestoMCP.Server.ack_subscription(server, subscription_id, self())
            {:cont, :cont}

          {:stdio_subscription_ack, ^subscription_id, {:error, _reason}} ->
            AttestoMCP.Server.close_subscription(server, subscription_id, self())
            {:done, send(parent, {:stdio_result, work_ref, {response_id, response}})}
        after
          max(AttestoMCP.Server.DeadlineLoop.remaining_ms(deadline), 0) ->
            {:done,
             end_subscription_at_deadline(
               server,
               parent,
               work_ref,
               response_id,
               response,
               subscription_id
             )}
        end

      {:mcp_subscription_cancel, ^subscription_id} ->
        {:done, send(parent, {:stdio_result, work_ref, {response_id, response}})}

      {:mcp_subscription_close, ^subscription_id} ->
        {:done, send(parent, {:stdio_result, work_ref, {response_id, response}})}

      _other ->
        {:cont, :cont}
    after
      remaining ->
        {:done,
         end_subscription_at_deadline(
           server,
           parent,
           work_ref,
           response_id,
           response,
           subscription_id
         )}
    end
  end

  # The writer checks the listen's deadline too: a worker can pass an event on
  # just before its deadline and the writer reach it only after. Refusing the
  # write makes the worker close the subscription and send the final response.
  defp deliver_subscription_event(pending, work_ref, subscription_id, event) do
    case pending_entry(pending, work_ref) do
      %{pid: worker} = entry ->
        if before_deadline?(entry) do
          write(event)
          send(worker, {:stdio_subscription_ack, subscription_id, :ok})
        else
          send(worker, {:stdio_subscription_ack, subscription_id, {:error, :deadline}})
        end

      _ ->
        :ok
    end
  end

  # Notifications a listen receives while its dispatch is still running come
  # through here. Past the deadline only the acknowledgement is still written.
  defp write_request_event(pending, work_ref, event) do
    case pending_entry(pending, work_ref) do
      nil ->
        :ok

      entry ->
        if before_deadline?(entry) or
             match?(%{"method" => "notifications/subscriptions/acknowledged"}, event),
           do: write(event)
    end
  end

  defp before_deadline?(%{deadline: deadline}) when is_integer(deadline),
    do: AttestoMCP.Server.DeadlineLoop.before?(deadline)

  defp before_deadline?(_entry), do: true

  defp end_subscription_at_deadline(
         server,
         parent,
         work_ref,
         response_id,
         response,
         subscription_id
       ) do
    AttestoMCP.Server.close_subscription(server, subscription_id, self())
    send(parent, {:stdio_result, work_ref, {response_id, response}})
  end

  defp context_principal(context) do
    Map.get(
      context,
      :principal_binding,
      Map.get(
        context,
        "principal_binding",
        Map.get(context, :principal, Map.get(context, "principal"))
      )
    )
  end

  defp request_context(server, context, request) do
    if legacy_version?(version_for(request)) do
      session_id = context[:legacy_session_id]
      tenant = Map.get(context, :tenant) || Map.get(context, "tenant")

      case AttestoMCP.Server.LegacySession.lookup(
             server,
             session_id,
             context.session_binding,
             tenant,
             request
           ) do
        {:ok, session} ->
          context =
            context
            |> Map.put(:session_id, session_id)
            |> Map.put(:protocol_version, session.version)
            |> Map.put(:client_capabilities, session.client_capabilities)
            |> Map.put(
              :legacy_session_state,
              if(is_nil(session.version), do: :unnegotiated, else: :negotiated)
            )
            |> Map.put(:logging_level, session.logging_level)

          if legacy_initialization_required?(request, session),
            do: {:error, :not_ready},
            else: {:ok, context}

        {:error, :session_store_unavailable} ->
          {:ok,
           context
           |> Map.put(:session_id, session_id)
           |> Map.put(:protocol_version, nil)
           |> Map.put(:legacy_session_state, :unavailable)
           |> Map.put(:session_store_unavailable, true)}

        _ ->
          {:error, :not_ready}
      end
    else
      {:ok, Map.delete(context, :session_id)}
    end
  end

  defp legacy_initialization_required?(request, session) do
    request.method not in ["initialize", "ping", "notifications/initialized"] and
      not session.initialized
  end

  defp mark_legacy_initialized(server, context) do
    mark_legacy_initialized(
      server,
      context,
      System.monotonic_time(:millisecond) + 100
    )
  end

  defp mark_legacy_initialized(server, context, deadline) do
    session_id = context[:legacy_session_id]

    case AttestoMCP.Server.get_session(
           server,
           session_id,
           context.session_binding,
           Map.get(context, :tenant) || Map.get(context, "tenant")
         ) do
      {:ok, %{version: version}} when version in @legacy_versions ->
        case AttestoMCP.Server.mark_initialized(server, session_id) do
          :ok ->
            _ =
              AttestoMCP.Server.open_legacy_stream(
                server,
                session_id,
                context.session_binding,
                Map.get(context, :tenant) || Map.get(context, "tenant"),
                self(),
                nil,
                Map.get(context, :scopes, Map.get(context, "scopes", [])) || []
              )

            true

          {:error, _reason} ->
            false
        end

      {:ok, %{version: nil}} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(1)
          mark_legacy_initialized(server, context, deadline)
        else
          false
        end

      _ ->
        false
    end
  end

  defp route_legacy_response(server, context, response) do
    result =
      AttestoMCP.Server.deliver_client_response(
        server,
        context[:legacy_session_id],
        context.session_binding,
        Map.get(context, :tenant) || Map.get(context, "tenant"),
        response
      )

    case result do
      :ok ->
        :ok

      {:error, {:client_error, _error}} ->
        :ok

      {:error, :invalid_response} ->
        write(
          JSONRPC.error_response(
            response.id,
            Error.invalid_request(%{"reason" => "invalid_client_response"})
          )
        )

      {:error, :not_found} ->
        write(
          JSONRPC.error_response(
            response.id,
            Error.invalid_request(%{"reason" => "unsolicited_response"})
          )
        )

      {:error, :session_store_unavailable} ->
        write(JSONRPC.error_response(response.id, Error.session_store_unavailable()))
    end

    :ok
  end

  defp take_ref(pending, ref) do
    case Enum.find(pending, fn {_id, entry} -> entry.ref == ref end) do
      {key, entry} ->
        Process.demonitor(entry.monitor, [:flush])
        {:ok, entry.id, Map.delete(pending, key)}

      nil ->
        :missing
    end
  end

  defp take_monitor(pending, monitor) do
    case Enum.find(pending, fn {_id, entry} -> entry.monitor == monitor end) do
      {key, entry} -> {:ok, entry.id, Map.delete(pending, key)}
      nil -> :missing
    end
  end

  defp pending_entry(pending, ref),
    do: Enum.find_value(pending, fn {_id, entry} -> if entry.ref == ref, do: entry end)

  defp result_response(_id, {response_id, response}),
    do: response || JSONRPC.response(response_id, %{})

  defp result_response(id, _),
    do: JSONRPC.error_response(id, Error.internal(%{"reason" => "worker_failure"}))

  defp stop_pending(pending) do
    Enum.each(pending, fn {_id, entry} ->
      Process.exit(entry.pid, :kill)
      Process.demonitor(entry.monitor, [:flush])
    end)
  end

  # EOF is a transport loss for active work, but already-completed responses
  # must not be discarded merely because the reader delivered EOF first.  A
  # short, explicit grace window drains ready results; anything still active
  # is then cancelled and reclaimed by the server's owner monitor.
  defp drain_pending(pending, _deadline) when map_size(pending) == 0, do: :ok

  defp drain_pending(pending, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      stop_pending(pending)
      :ok
    else
      receive do
        {:stdio_event, work_ref, event} ->
          write_request_event(pending, work_ref, event)
          drain_pending(pending, deadline)

        {:stdio_subscription_event, work_ref, subscription_id, event} ->
          deliver_subscription_event(pending, work_ref, subscription_id, event)
          drain_pending(pending, deadline)

        {:stdio_result, work_ref, result} ->
          case take_ref(pending, work_ref) do
            {:ok, id, pending} ->
              if result != :notification, do: write(result_response(id, result))
              drain_pending(pending, deadline)

            :missing ->
              drain_pending(pending, deadline)
          end

        {:DOWN, monitor, :process, _pid, _reason} ->
          case take_monitor(pending, monitor) do
            {:ok, id, pending} ->
              if not is_nil(id),
                do:
                  write(
                    JSONRPC.error_response(id, Error.internal(%{"reason" => "worker_failure"}))
                  )

              drain_pending(pending, deadline)

            :missing ->
              drain_pending(pending, deadline)
          end
      after
        remaining ->
          stop_pending(pending)
          :ok
      end
    end
  end

  defp write(message) do
    max_bytes = Process.get(:attesto_mcp_stdio_json_budget, Schema.default_instance_bytes())
    encoded = JSONRPC.encode(message, max_bytes: max_bytes)

    encoded =
      if byte_size(encoded) + 1 <= max_bytes do
        encoded
      else
        bounded_frame_error(message, max_bytes)
      end

    IO.write(encoded <> "\n")
  end

  defp bounded_frame_error(message, max_bytes) do
    error = frame_error(message)
    encoded = Jason.encode!(error)

    if byte_size(encoded) + 1 <= max_bytes do
      encoded
    else
      Jason.encode!(%{error | "id" => nil})
    end
  end

  defp frame_error(message) do
    id = Map.get(message, "id")

    %{
      "jsonrpc" => "2.0",
      "id" => if(is_binary(id) or is_integer(id), do: id, else: nil),
      "error" => %{"code" => -32603, "message" => "Internal error"}
    }
  end

  defp safe_server_request_callback(callback, event) when is_function(callback, 1) do
    try do
      callback.(event)
    rescue
      _ -> IO.puts(:stderr, "stdio server-request callback failed")
    catch
      _, _ -> IO.puts(:stderr, "stdio server-request callback failed")
    end
  end

  defp safe_server_request_callback(_callback, _event), do: :ok

  defp version_for(request), do: Protocol.version(request, default: @legacy)

  defp dispatch_version_for(%{method: "initialize"} = request, _context),
    do: version_for(request)

  defp dispatch_version_for(request, context) do
    version = version_for(request)

    cond do
      not legacy_version?(version) -> version
      context[:session_store_unavailable] == true -> @legacy
      context[:protocol_version] in @legacy_versions -> context[:protocol_version]
      request.method == "ping" -> @legacy
      true -> nil
    end
  end

  defp legacy_version?(version), do: version in @legacy_versions

  defp stdio_context(opts) do
    %{
      principal: Keyword.get(opts, :principal, System.get_env("ATTESTO_MCP_PRINCIPAL", "stdio")),
      tenant: Keyword.get(opts, :tenant, System.get_env("ATTESTO_MCP_TENANT")),
      scopes: Keyword.get(opts, :scopes, []),
      credentials: :environment
    }
  end
end
