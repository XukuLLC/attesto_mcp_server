defmodule AttestoMCP.Server.Events do
  @moduledoc false
  # MCP Events (`io.modelcontextprotocol/events`): the event handler contract,
  # poll delivery and push delivery. `EventWebhooks` is webhook delivery.
  #
  # An event type has one handler, which returns the events after a cursor.
  # `events/poll` runs it once. `events/stream` runs it repeatedly from the
  # process that owns the response stream, and a webhook worker runs it the same
  # way, so all modes share argument validation, authorization, limits and
  # timeouts, and the server keeps no event history.

  alias AttestoMCP.Server.{Error, Handlers, Output, Schema, Telemetry}

  @extension "io.modelcontextprotocol/events"
  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @wakeups AttestoMCP.Server.EventWakeups
  @max_batch 100
  @max_cursor_bytes 4_096
  @max_event_id_bytes 256
  # The shortest interval a client can ask for, unless the host's own default
  # is shorter. Half of it is the least time a handler run gets.
  @min_heartbeat_ms 5_000
  @max_heartbeat_ms 60_000
  # The shortest gap between two handler runs of one stream, however often the
  # host signals new events or whatever interval the handler asks for.
  @min_gap_ms 100
  @busy_retry_ms 1_000
  @error_retry_ms 5_000

  @not_found -32_023
  @forbidden -32_024
  @invalid_params -32_602

  @doc false
  def extension, do: @extension

  @doc false
  def wakeups, do: @wakeups

  @doc false
  def reauthorization_failed, do: Error.internal(%{"reason" => "event_reauthorization_failed"})

  @doc "Wakes this node's open streams and webhook workers for one event type."
  def notify(server, name) when is_binary(name) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) ->
        Registry.dispatch(@wakeups, {pid, name}, fn entries ->
          Enum.each(entries, fn {owner, ref} -> send(owner, {:mcp_event_wake, ref}) end)
        end)

      _ ->
        {:error, :server_unavailable}
    end
  end

  def notify(_server, _name), do: {:error, :invalid_event_name}

  @doc false
  # Registers the caller for `notify/2`, which then sends it
  # `{:mcp_event_wake, ref}`. The key unregisters it.
  def listen(server, name) do
    key = {GenServer.whereis(server), name}
    ref = make_ref()
    {:ok, _} = Registry.register(@wakeups, key, ref)
    {key, ref}
  end

  @doc false
  def drain_wakeups(ref) do
    receive do
      {:mcp_event_wake, ^ref} -> drain_wakeups(ref)
    after
      0 -> :ok
    end
  end

  # -- One handler run ------------------------------------------------------

  @doc false
  def validate_request(params, definition, mode, opts) do
    arguments = Map.get(params, "arguments") || %{}
    cursor = Map.get(params, "cursor")
    max_age = Map.get(params, "maxAgeMs")
    max_events = Map.get(params, "maxEvents")
    heartbeat = Map.get(params, "heartbeatMs")

    cond do
      Atom.to_string(mode) not in definition.delivery ->
        {:error, Error.unsupported("deliveryMode", %{"value" => Atom.to_string(mode)})}

      not (is_nil(cursor) or valid_cursor?(cursor)) ->
        invalid("event_cursor_invalid")

      not (is_nil(max_age) or (is_integer(max_age) and max_age >= 0)) ->
        invalid("event_max_age_invalid")

      not (is_nil(max_events) or (is_integer(max_events) and max_events > 0)) ->
        invalid("event_max_events_invalid")

      not (is_nil(heartbeat) or (is_integer(heartbeat) and heartbeat > 0)) ->
        invalid("event_heartbeat_invalid")

      not is_map(arguments) or
          Schema.validate(arguments, definition.input_schema, opts) != :ok ->
        invalid("event_arguments_invalid")

      true ->
        {:ok,
         %{
           arguments: arguments,
           cursor: cursor,
           # A null cursor already means "now", so there is no replay to bound.
           max_age_ms: if(is_nil(cursor), do: nil, else: max_age),
           max_events: min(max_events || @max_batch, @max_batch),
           mode: mode,
           opening: opening?(mode, cursor, opts[:event_continuing])
         }}
    end
  end

  # A stream or a webhook has one run that opens it. Polls keep no state on the
  # server, so only one that starts from now is known to be a client's first.
  defp opening?(:poll, cursor, _continuing), do: is_nil(cursor)
  defp opening?(_mode, _cursor, continuing), do: continuing != true

  @doc false
  def poll(definition, request, context, opts) do
    case Handlers.invoke(
           definition.handler,
           request,
           Handlers.identity_context(context, :event, definition)
         ) do
      {:ok, batch} ->
        with {:error, failure} <- batch_result(batch, definition, request, opts) do
          Telemetry.invalid_event_result(definition.name, context, failure)
          {:error, Error.internal(%{"reason" => "invalid_event_result"})}
        end

      {:error, :forbidden} ->
        {:error, Error.forbidden()}

      {:error, reason} ->
        {:error, {:handler, reason}}

      _ ->
        Telemetry.invalid_event_result(definition.name, context, %{reason: :batch_invalid})
        {:error, Error.internal(%{"reason" => "invalid_event_result"})}
    end
  end

  # A failure is `%{reason: atom}`, with `:event_id` when one event caused it and
  # `:detail` when its data does not match the payload schema.
  defp batch_result(batch, definition, request, opts)
       when is_map(batch) and not is_struct(batch) do
    events = field(batch, :events, [])
    cursor = field(batch, :cursor)
    truncated = field(batch, :truncated, false)
    more = field(batch, :has_more, false)
    next_poll = field(batch, :next_poll_ms) || opts[:event_poll_ms]

    with :ok <- check(is_list(events), :events_invalid),
         :ok <- check(length(events) <= request.max_events, :too_many_events),
         # "Start from now" returns a position and no events.
         :ok <- check(events == [] or not is_nil(request.cursor), :events_without_cursor),
         :ok <- check(valid_cursor?(cursor), :batch_cursor_invalid),
         :ok <- check(is_boolean(truncated), :truncated_invalid),
         :ok <- check(is_boolean(more), :has_more_invalid),
         :ok <- check(is_integer(next_poll) and next_poll >= 0, :next_poll_ms_invalid),
         {:ok, events} <- occurrences(events, definition, opts) do
      {:ok,
       %{
         "resultType" => "complete",
         "events" => events,
         "cursor" => cursor,
         "truncated" => truncated,
         "hasMore" => more,
         "nextPollMs" => next_poll
       }}
    end
  end

  defp batch_result(_batch, _definition, _request, _opts),
    do: {:error, %{reason: :batch_invalid}}

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:error, %{reason: reason}}

  defp occurrences(events, definition, opts) do
    Enum.reduce_while(events, {:ok, []}, fn event, {:ok, acc} ->
      case occurrence(event, definition, opts) do
        {:ok, event} -> {:cont, {:ok, [event | acc]}}
        {:error, failure} -> {:halt, {:error, name_event(failure, event)}}
      end
    end)
    |> case do
      {:ok, events} -> {:ok, Enum.reverse(events)}
      error -> error
    end
  end

  defp name_event(failure, event) when is_map(event) and not is_struct(event),
    do: Map.put(failure, :event_id, field(event, :event_id))

  defp name_event(failure, _event), do: failure

  defp occurrence(event, definition, opts) when is_map(event) and not is_struct(event) do
    id = field(event, :event_id) || generated_id()
    cursor = field(event, :cursor)
    meta = field(event, :_meta)

    with :ok <- check(valid_event_id?(id), :event_id_invalid),
         {:ok, timestamp} <- timestamp(field(event, :timestamp)),
         :ok <- check(is_nil(cursor) or valid_cursor?(cursor), :event_cursor_invalid),
         :ok <- check(is_nil(meta) or is_map(meta), :event_meta_invalid),
         {:ok, data} <- event_data(field(event, :data, %{}), definition, opts) do
      {:ok,
       %{"eventId" => id, "name" => definition.name, "timestamp" => timestamp, "data" => data}
       |> put_present("cursor", cursor)
       |> put_present("_meta", meta)}
    end
  end

  defp occurrence(_event, _definition, _opts), do: {:error, %{reason: :event_invalid}}

  defp valid_event_id?(id),
    do: is_binary(id) and byte_size(id) in 1..@max_event_id_bytes and String.valid?(id)

  defp event_data(data, definition, opts) do
    with {:ok, data} when is_map(data) <- Output.canonicalize(data, opts) do
      case Schema.validate_with_error_message(data, definition.payload_schema, opts) do
        :ok -> {:ok, data}
        {:error, detail} -> {:error, %{reason: :payload_schema_mismatch, detail: detail}}
      end
    else
      _ -> {:error, %{reason: :event_data_invalid}}
    end
  end

  defp timestamp(nil), do: {:ok, DateTime.to_iso8601(DateTime.utc_now())}
  defp timestamp(%DateTime{} = value), do: {:ok, DateTime.to_iso8601(value)}

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> {:ok, value}
      _ -> {:error, %{reason: :event_timestamp_invalid}}
    end
  end

  defp timestamp(_value), do: {:error, %{reason: :event_timestamp_invalid}}

  defp generated_id, do: 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp valid_cursor?(value),
    do: is_binary(value) and byte_size(value) in 1..@max_cursor_bytes and String.valid?(value)

  defp field(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp invalid(reason), do: {:error, Error.invalid_params(%{"reason" => reason})}

  # -- Push delivery --------------------------------------------------------

  @doc false
  # Runs one stream in the calling process until it ends. `opened` is the
  # successful response of the opening dispatch. `emit` writes one message and
  # returns `{:ok, acc}` or `{:closed, acc}`; `poll` runs the handler again
  # from a cursor and returns a JSON-RPC response.
  #
  # Returns `{:final, response, acc}` when the transport should write the final
  # frame, or `{:cancelled | :closed, acc}` when it should not.
  def stream(server, request, opened, opts, acc, emit, poll) do
    {key, ref} = listen(server, request.params["name"])

    state = %{
      id: request.id,
      ref: ref,
      emit: emit,
      poll: poll,
      cursor: request.params["cursor"],
      heartbeat_ms: heartbeat_ms(request.params["heartbeatMs"], opts[:event_heartbeat_ms]),
      deadline: Keyword.fetch!(opts, :deadline),
      last_sent: now(),
      last_poll: now(),
      next_poll: now(),
      final: final_response(request.id, opened)
    }

    try do
      batch = opened["result"]

      with {:ok, state, acc} <- send_active(state, acc, batch),
           {:ok, state, acc} <- send_events(state, acc, batch) do
        loop(state, acc)
      end
    after
      Registry.unregister(@wakeups, key)
      drain_wakeups(ref)
    end
  end

  @doc false
  # Every later run is an ordinary bounded dispatch of the client's request
  # with a newer cursor, under its own id because the client's id is in use.
  def repoll(server, request, context, dispatch_opts) do
    fn cursor, timeout ->
      params =
        request.params |> Map.put("cursor", cursor) |> Map.drop(["heartbeatMs"])

      id = "events/stream:#{System.unique_integer([:positive])}"

      {_id, response} =
        AttestoMCP.Server.dispatch(
          server,
          %{request | id: id, params: params},
          context,
          Keyword.merge(dispatch_opts,
            event_stream: :continue,
            timeout: min(timeout, AttestoMCP.Server.options(server)[:request_timeout])
          )
        )

      response
    end
  end

  @doc false
  def heartbeat_ms(suggested, default),
    do: (suggested || default) |> max(min(@min_heartbeat_ms, default)) |> min(@max_heartbeat_ms)

  defp loop(state, acc) do
    now = now()

    cond do
      cancelled?(state) ->
        {:cancelled, acc}

      now >= state.deadline ->
        {:final, state.final, acc}

      now >= state.last_sent + state.heartbeat_ms ->
        with {:ok, state, acc} <- send_heartbeat(state, acc), do: loop(state, acc)

      now >= state.next_poll ->
        run_poll(state, acc)

      true ->
        wait(
          state,
          acc,
          Enum.min([state.deadline, state.next_poll, state.last_sent + state.heartbeat_ms]) - now
        )
    end
  end

  defp wait(%{ref: ref, id: id} = state, acc, timeout) do
    receive do
      {:mcp_event_wake, ^ref} ->
        drain_wakeups(ref)
        loop(%{state | next_poll: min(state.next_poll, state.last_poll + @min_gap_ms)}, acc)

      {:mcp_event_stream_cancel, ^id} ->
        {:cancelled, acc}
    after
      timeout -> loop(state, acc)
    end
  end

  defp run_poll(state, acc) do
    drain_wakeups(state.ref)

    # Nothing is written while the handler runs, so the run has to end before
    # the next heartbeat is due. One sent now leaves it at least half of the
    # interval.
    with {:ok, state, acc} <- heartbeat_before_poll(state, acc) do
      due = min(state.last_sent + state.heartbeat_ms, state.deadline)
      response = state.poll.(state.cursor, max(due - now(), 1))
      state = %{state | last_poll: now()}

      cond do
        cancelled?(state) -> {:cancelled, acc}
        now() >= state.deadline -> {:final, state.final, acc}
        true -> handle_poll(response, state, acc)
      end
    end
  end

  defp heartbeat_before_poll(state, acc) do
    if now() - state.last_sent > div(state.heartbeat_ms, 2),
      do: send_heartbeat(state, acc),
      else: {:ok, state, acc}
  end

  defp send_heartbeat(state, acc),
    do: send_message(state, acc, "heartbeat", %{"cursor" => state.cursor})

  defp handle_poll(%{"result" => batch}, state, acc) do
    opened =
      if batch["truncated"], do: send_active(state, acc, batch), else: {:ok, state, acc}

    with {:ok, state, acc} <- opened,
         {:ok, state, acc} <- send_events(state, acc, batch) do
      loop(state, acc)
    end
  end

  defp handle_poll(%{"error" => error}, state, acc) do
    case classify(error) do
      # The access token no longer verifies. The stream ends normally, so the
      # client reconnects from its cursor and the new request is answered by
      # the authentication boundary.
      :reauthorize ->
        {:final, state.final, acc}

      {:terminated, error} ->
        with {:ok, state, acc} <- send_message(state, acc, "terminated", %{"error" => error}),
             do: {:final, state.final, acc}

      :busy ->
        loop(retry_after(state, @busy_retry_ms), acc)

      :transient ->
        with {:ok, state, acc} <- send_message(state, acc, "error", %{"error" => error}),
             do: loop(retry_after(state, @error_retry_ms), acc)
    end
  end

  @doc false
  # What a failed handler run means for a subscription that is already open.
  def classify(%{"data" => %{"reason" => "event_reauthorization_failed"}}), do: :reauthorize
  # The server is at capacity. The run is late, not failed.
  def classify(%{"data" => %{"reason" => reason}})
      when reason in ["concurrency_limit", "worker_unavailable"],
      do: :busy

  def classify(%{"code" => code} = error) when code in [@not_found, @forbidden],
    do: {:terminated, error}

  # The stream's own arguments and cursor were accepted before, so a later
  # rejection means the event type changed under it.
  def classify(%{"code" => @invalid_params}) do
    changed =
      Error.unsupported("inputSchema", %{"reason" => "schema_changed"})
      |> Error.json(nil)
      |> Map.fetch!("error")

    {:terminated, changed}
  end

  # Delivery modes changed so that this one is no longer offered.
  def classify(%{"code" => -32_026} = error), do: {:terminated, error}
  # The method itself is gone: no event type is registered any more.
  def classify(%{"code" => -32_601}),
    do: {:terminated, Error.event_not_found() |> Error.json(nil) |> Map.fetch!("error")}

  def classify(_error), do: :transient

  defp retry_after(state, delay),
    do: %{state | next_poll: now() + min(delay, state.heartbeat_ms)}

  # The position to resume from until this batch has been delivered. The
  # batch's own cursor is already past its events, so it is only safe to hand
  # out when there are none.
  defp send_active(state, acc, batch) do
    cursor = if batch["events"] == [], do: batch["cursor"], else: state.cursor

    send_message(state, acc, "active", %{
      "cursor" => cursor,
      "truncated" => batch["truncated"],
      "heartbeatMs" => state.heartbeat_ms
    })
  end

  defp send_events(state, acc, batch) do
    last = length(batch["events"])

    batch["events"]
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, state, acc}, fn {event, index}, {:ok, state, acc} ->
      # An event without its own cursor repeats the position before it, except
      # the last, which completes the batch. Resuming can repeat events but
      # never skips one.
      cursor = event["cursor"] || if(index == last, do: batch["cursor"], else: state.cursor)

      if cancelled?(state) do
        {:halt, {:cancelled, acc}}
      else
        case send_message(state, acc, "event", Map.put(event, "cursor", cursor)) do
          {:ok, state, acc} -> {:cont, {:ok, %{state | cursor: cursor}, acc}}
          ended -> {:halt, ended}
        end
      end
    end)
    |> case do
      {:ok, state, acc} ->
        progressed? = batch["events"] != [] or batch["cursor"] != state.cursor

        next =
          if batch["hasMore"] and progressed?,
            do: now(),
            else: now() + max(batch["nextPollMs"], @min_gap_ms)

        {:ok, %{state | cursor: batch["cursor"], next_poll: next}, acc}

      ended ->
        ended
    end
  end

  defp send_message(state, acc, kind, params) do
    meta = params |> Map.get("_meta", %{}) |> Map.put(@subscription_id, state.id)

    message = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/events/" <> kind,
      "params" => Map.put(params, "_meta", meta)
    }

    case state.emit.(message, acc) do
      {:ok, acc} -> {:ok, %{state | last_sent: now()}, acc}
      {:closed, acc} -> {:closed, acc}
    end
  end

  defp final_response(id, opened) do
    meta =
      opened |> get_in(["result", "_meta"]) |> Kernel.||(%{}) |> Map.put(@subscription_id, id)

    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{"resultType" => "complete", "_meta" => meta}
    }
  end

  defp cancelled?(%{id: id}) do
    receive do
      {:mcp_event_stream_cancel, ^id} -> true
    after
      0 -> false
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
