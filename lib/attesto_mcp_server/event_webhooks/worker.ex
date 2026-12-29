defmodule AttestoMCP.Server.EventWebhooks.Worker do
  @moduledoc false
  # Delivers one webhook subscription while this node holds its lease.
  #
  # The process keeps the schedule and the state. Host code and requests run in
  # tasks, one at a time for the event handler and up to `@max_in_flight` for
  # deliveries, so nothing here blocks except a store call.
  #
  # Every delivery is preceded by a checkpoint. It extends the lease for longer
  # than a delivery can take, returns the current secret, and fails when the
  # subscription was removed, recreated or taken over. That is what stops
  # deliveries after an unsubscribe on another node.
  #
  # What is not acknowledged is kept only here. A worker that takes over starts
  # from the stored watermark and may repeat events, but skips none.

  use GenServer

  alias AttestoMCP.Server.{Error, Events, EventSubscriptionStore, EventWebhooks}
  alias AttestoMCP.Server.EventWebhooks.{Client, Queue}

  @modern "2026-07-28"
  @max_in_flight 5
  # No more events are read while this many wait for an acknowledgement.
  @max_pending 100
  @min_gap_ms 100
  @busy_retry_ms 1_000
  @error_retry_ms 5_000
  @store_retry_ms 1_000
  # A gap is announced as soon as the endpoint accepts anything. When there is
  # nothing else to send, the announcement itself is tried this often.
  @gap_retry_ms 300_000

  @failure_window_minutes 60
  @min_failure_sample 100
  @suspend_above 0.95

  @webhook_id_pattern ~r/\A[A-Za-z0-9_-]{1,256}\z/

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl GenServer
  def init({server, webhooks, lease_owner, subscription}) do
    Process.flag(:trap_exit, true)
    {_key, wake_ref} = Events.listen(server, subscription.name)
    now = now()

    state = %{
      server: server,
      webhooks: webhooks,
      lease: %{owner: lease_owner, ms: webhooks.lease_ms},
      subscription: subscription,
      changes: %{},
      renew_at: now,
      store_retry_at: now,
      wake_ref: wake_ref,
      timer: nil,
      # Reading events.
      queue: Queue.new(subscription.cursor),
      position: subscription.cursor,
      replay_from_ms: subscription.replay_from_ms,
      run: nil,
      woken: false,
      read_at: now,
      last_read: now - @min_gap_ms,
      # The host's last answer about this subscription.
      context: nil,
      authorize_at: now,
      authorized_until: now,
      # Sending.
      sending: %{},
      paused_until: now,
      failures: %{},
      suspended_at: nil,
      gap: nil,
      gap_at: now,
      ending: nil
    }

    # Everything that follows a message happens in `continue`, so that a
    # worker does not hold up the dispatcher that starts it.
    {:ok, suspend_if_inactive(state), {:continue, :step}}
  end

  @impl GenServer
  def handle_continue(:step, state), do: step(state)

  @impl GenServer
  def handle_info(:step, state), do: step(%{state | timer: nil})

  # A refresh or an unsubscribe on this node. The checkpoint tells which.
  def handle_info(:refreshed, state), do: step(%{state | renew_at: now()})

  def handle_info({:mcp_event_wake, ref}, %{wake_ref: ref} = state) do
    Events.drain_wakeups(ref)

    if state.run,
      do: {:noreply, %{state | woken: true}},
      else: step(%{state | read_at: min(state.read_at, state.last_read + @min_gap_ms)})
  end

  def handle_info({ref, outcome}, %{run: %{ref: ref} = run} = state) do
    finish_task(run)
    outcome = if run.identity == state.subscription.identity, do: outcome, else: :stale
    state |> Map.put(:run, nil) |> ran(outcome) |> step()
  end

  def handle_info({ref, outcome}, state) when is_map_key(state.sending, ref),
    do: state |> sent(ref, outcome) |> step()

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{run: %{ref: ref}} = state),
    do: state |> Map.put(:run, nil) |> ran({:unavailable, nil}) |> step()

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.sending, ref),
      do: state |> sent(ref, {:error, :connection_refused}) |> step()

  def handle_info({:overdue, ref}, %{run: %{ref: ref} = run} = state) do
    kill_task(run)
    state |> Map.put(:run, nil) |> ran({:unavailable, nil}) |> step()
  end

  def handle_info({:overdue, ref}, state) when is_map_key(state.sending, ref) do
    kill_task(state.sending[ref].task)
    state |> sent(ref, {:error, :timeout}) |> step()
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %{ending: nil} = state) do
    stop_tasks(state)

    with {:ok, _subscription} <- store(state, :checkpoint, [state.lease, state.changes]),
         do: store(state, :release, [state.lease.owner])
  end

  def terminate(_reason, state), do: stop_tasks(state)

  # A crash report must not carry secrets, event data or the callback URL.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &Map.take(&1.subscription, [:namespace, :id, :name]))
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  # -- One step ---------------------------------------------------------------
  #
  # Runs after every message: write what changed, then start whatever is due,
  # then sleep until the next thing is.

  defp step(%{ending: %{removed: true}} = state), do: say_goodbye(state)

  defp step(state) do
    now = now()

    cond do
      now < state.store_retry_at -> wait(state)
      state.ending -> remove(state)
      checkpoint_due?(state, now) -> checkpoint(state)
      true -> state |> run_handler(now) |> wait()
    end
  end

  defp checkpoint_due?(state, now) do
    state.changes != %{} or now >= state.renew_at or expired?(state) or
      (sendable?(state, now) and due_messages(state, now) != [])
  end

  defp checkpoint(state) do
    case store(state, :checkpoint, [state.lease, state.changes]) do
      {:ok, subscription} ->
        # A refresh can carry other scopes, so the host is asked again.
        authorize_at =
          if subscription.identity == state.subscription.identity,
            do: state.authorize_at,
            else: now()

        state = %{
          state
          | subscription: subscription,
            changes: %{},
            authorize_at: authorize_at,
            renew_at: now() + div(state.lease.ms, 3)
        }

        if expired?(state) do
          report(state, :subscription, %{outcome: :expired})
          {:stop, :normal, state}
        else
          state |> resume_if_active() |> work()
        end

      # The subscription is gone or another node has it.
      {:error, :lease_lost} ->
        {:stop, :normal, state}

      # Nothing is sent without a checkpoint, so deliveries wait.
      {:error, _reason} ->
        wait(%{state | store_retry_at: now() + @store_retry_ms})
    end
  end

  # Only a checkpoint leads here, and only here is anything sent.
  defp work(state) do
    now = now()
    state = state |> run_handler(now) |> send_due(now)

    # Sending can give up on an event that cannot be sent at all.
    if state.changes == %{}, do: wait(state), else: step(state)
  end

  defp wait(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :step, max(next_step_at(state) - now(), 1))
    {:noreply, %{state | timer: timer}}
  end

  defp next_step_at(state) do
    now = now()
    expires_at = now + state.subscription.expires_at_ms - System.system_time(:millisecond)

    [
      if(state.store_retry_at > now, do: state.store_retry_at),
      if(state.store_retry_at <= now, do: next_work_at(state, now)),
      if(state.ending == nil, do: max(expires_at, state.store_retry_at))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.min()
  end

  defp next_work_at(%{suspended_at: at} = state, _now) when is_integer(at), do: state.renew_at

  defp next_work_at(state, now) do
    sends =
      if map_size(state.sending) < @max_in_flight and authorized?(state, now),
        do: Enum.map(waiting_messages(state, now), &max(&1.at, state.paused_until)),
        else: []

    Enum.min([state.renew_at | List.wrap(next_run_at(state))] ++ sends)
  end

  defp expired?(state),
    do: state.subscription.expires_at_ms <= System.system_time(:millisecond)

  # -- Reading events ---------------------------------------------------------

  defp next_run_at(%{run: run}) when not is_nil(run), do: nil

  defp next_run_at(state) do
    if length(Queue.pending(state.queue)) < @max_pending,
      do: min(state.read_at, state.authorize_at),
      else: state.authorize_at
  end

  defp run_handler(state, now) do
    run_at = next_run_at(state)

    if state.suspended_at == nil and is_integer(run_at) and run_at <= now,
      do: start_run(state, now),
      else: state
  end

  defp start_run(state, now) do
    %{webhooks: webhooks, server: server, subscription: subscription} = state
    context = if now < state.authorize_at, do: state.context
    read? = now >= state.read_at and length(Queue.pending(state.queue)) < @max_pending
    request = if read?, do: request(state)
    Events.drain_wakeups(state.wake_ref)

    # The server bounds the handler. This limit is for everything around it.
    task =
      start_task(state, run_limit_ms(state), fn ->
        case if(context,
               do: {:ok, context},
               else: EventWebhooks.authorize(webhooks, subscription)
             ) do
          {:ok, authorized} ->
            {:ran, authorized, context == nil, request && dispatch(server, request, authorized)}

          {:error, reason} ->
            {reason, nil}
        end
      end)

    %{state | run: Map.put(task, :identity, subscription.identity), woken: false}
  end

  defp run_limit_ms(state), do: state.webhooks.request_timeout_ms + 15_000

  # A handler run is an ordinary bounded dispatch, as it is for an open stream,
  # so it counts against the principal's concurrency and shows in telemetry.
  defp dispatch(server, request, context) do
    {_id, response} =
      AttestoMCP.Server.dispatch(server, request, context,
        version: @modern,
        event_webhook: :continue
      )

    response
  end

  defp request(state) do
    params = %{
      "name" => state.subscription.name,
      "arguments" => state.subscription.arguments,
      "cursor" => state.position,
      "_meta" => %{
        "io.modelcontextprotocol/protocolVersion" => @modern,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    }

    # The replay limit was given as an age when the client subscribed. It
    # applies until the first events after it have been read.
    params =
      if is_integer(state.replay_from_ms) and state.replay_from_ms > 0 do
        age = System.system_time(:millisecond) - state.replay_from_ms
        Map.put(params, "maxAgeMs", max(age, 0))
      else
        params
      end

    %{
      kind: :request,
      id: "events/subscribe:#{System.unique_integer([:positive])}",
      method: "events/subscribe",
      params: params
    }
  end

  # A refresh replaced the identity while the run was asking about the old one
  # or reading with it: the token, the grant or the scopes can differ. Neither
  # the host's answer nor the batch counts, and the host is asked again now.
  defp ran(state, :stale), do: %{state | authorize_at: min(state.authorize_at, now())}

  defp ran(state, {:forbidden, nil}), do: finish(state, Error.access_revoked())

  defp ran(state, {:unavailable, nil}) do
    retry_at = now() + @error_retry_ms

    %{
      state
      | authorize_at: max(state.authorize_at, retry_at),
        read_at: max(state.read_at, retry_at)
    }
  end

  defp ran(state, {:ran, context, asked?, response}) do
    now = now()
    interval = state.webhooks.authorize_interval_ms

    # The next answer is asked for one interval before this one stops counting.
    state =
      if asked?,
        do: %{state | authorize_at: now + interval, authorized_until: now + 2 * interval},
        else: state

    state = %{state | context: context}
    if response, do: read(%{state | last_read: now}, response, now), else: state
  end

  defp read(state, %{"result" => batch}, now) do
    # A first read that was told to skip old events reports what the subscribe
    # response already said.
    state =
      if batch["truncated"] and is_nil(state.replay_from_ms), do: mark_gap(state), else: state

    progressed? = batch["events"] != [] or batch["cursor"] != state.position

    read_at =
      if batch["hasMore"] and progressed?,
        do: now,
        else: now + max(batch["nextPollMs"], @min_gap_ms)

    read_at = if state.woken, do: min(read_at, now + @min_gap_ms), else: read_at

    %{state | position: batch["cursor"], replay_from_ms: nil, read_at: read_at}
    |> enqueue(batch, now)
    |> note_watermark()
  end

  defp read(state, %{"error" => error}, now) do
    case Events.classify(error) do
      {:terminated, %{"code" => -32_024}} -> finish(state, Error.access_revoked())
      {:terminated, error} -> finish(state, error)
      :busy -> %{state | read_at: now + @busy_retry_ms}
      _transient -> %{state | read_at: now + @error_retry_ms}
    end
  end

  defp enqueue(state, batch, now) do
    last = length(batch["events"])

    state =
      batch["events"]
      |> Enum.with_index(1)
      |> Enum.reduce(state, fn {event, index}, state ->
        cursor = event["cursor"] || if(index == last, do: batch["cursor"])
        enqueue_event(state, event, cursor, now)
      end)

    %{state | queue: Queue.mark(state.queue, batch["cursor"])}
  end

  defp enqueue_event(state, event, cursor, now) do
    case webhook_id(event, state.webhooks) do
      {:ok, webhook_id} ->
        item = %{
          webhook_id: webhook_id,
          event: event,
          body: nil,
          attempts: 0,
          first_at: nil,
          at: now
        }

        %{state | queue: Queue.push(state.queue, cursor, item)}

      :error ->
        report(state, :delivery, %{outcome: :abandoned, kind: :event, reason: :event_id_unsafe})
        mark_gap(state)
    end
  end

  # The spec wants a random id. Receivers in use compare the header with
  # `eventId` and refuse a delivery where they differ, so that is the default.
  defp webhook_id(_event, %{webhook_id: :random}), do: {:ok, "msg_" <> EventWebhooks.random(24)}

  defp webhook_id(%{"eventId" => id}, %{webhook_id: :event_id}),
    do: if(id =~ @webhook_id_pattern, do: {:ok, id}, else: :error)

  defp note_watermark(state) do
    if state.queue.watermark == state.subscription.cursor,
      do: state,
      else: change(state, %{cursor: state.queue.watermark, replay_from_ms: nil})
  end

  # -- Sending ----------------------------------------------------------------

  defp authorized?(state, now), do: state.context != nil and now < state.authorized_until

  defp sendable?(state, now) do
    state.suspended_at == nil and state.ending == nil and authorized?(state, now) and
      now >= state.paused_until and map_size(state.sending) < @max_in_flight
  end

  defp due_messages(state, now),
    do: state |> waiting_messages(now) |> Enum.filter(&(&1.at <= now))

  # What could be sent, oldest event first: `%{key, at}`.
  defp waiting_messages(state, now) do
    in_flight = Enum.map(state.sending, fn {_ref, %{key: key}} -> key end)
    pending = Queue.pending(state.queue)
    events = for {ref, item} <- pending, ref not in in_flight, do: %{key: ref, at: item.at}

    if state.subscription.gap and :gap not in in_flight do
      cond do
        state.subscription.failed_since_ms == nil -> [%{key: :gap, at: now} | events]
        pending == [] -> [%{key: :gap, at: state.gap_at}]
        # The events will show when the endpoint works again.
        true -> events
      end
    else
      events
    end
  end

  defp send_due(state, now) do
    if sendable?(state, now) do
      state
      |> due_messages(now)
      |> Enum.take(@max_in_flight - map_size(state.sending))
      |> Enum.reduce(state, &send_message(&2, &1.key, now))
    else
      state
    end
  end

  defp send_message(state, :gap, _now) do
    message =
      state.gap ||
        EventWebhooks.control_message(
          state.subscription,
          "gap",
          %{"cursor" => state.queue.watermark},
          []
        )

    start_sending(%{state | gap: message}, :gap, message)
  end

  defp send_message(state, ref, now) do
    {^ref, item} = List.keyfind(Queue.pending(state.queue), ref, 0)

    # Serialized once. Each attempt signs and sends these bytes.
    body =
      item.body ||
        Jason.encode!(Map.put(item.event, "cursor", Queue.payload_cursor(state.queue, ref)))

    if byte_size(body) > Client.max_body_bytes() do
      report(state, :delivery, %{outcome: :abandoned, kind: :event, reason: :body_too_large})
      state |> mark_gap() |> settle(ref)
    else
      item = %{item | body: body, attempts: item.attempts + 1, first_at: item.first_at || now}

      message = %{
        url: state.subscription.url,
        subscription_id: state.subscription.id,
        webhook_id: item.webhook_id,
        body: body
      }

      %{state | queue: Queue.update(state.queue, ref, fn _item -> item end)}
      |> start_sending(ref, message)
    end
  end

  defp start_sending(state, key, message) do
    webhooks = state.webhooks
    message = Map.put(message, :secrets, secrets(state.subscription))

    task =
      start_task(state, webhooks.delivery_timeout_ms, fn -> Client.post(message, webhooks) end)

    entry = %{key: key, task: task, started: System.monotonic_time()}
    %{state | sending: Map.put(state.sending, task.ref, entry)}
  end

  defp secrets(subscription) do
    grace_ends = subscription.previous_secret_expires_at_ms

    if subscription.previous_secret && grace_ends > System.system_time(:millisecond),
      do: [subscription.secret, subscription.previous_secret],
      else: [subscription.secret]
  end

  defp sent(state, ref, outcome) do
    {%{key: key, task: task, started: started}, sending} = Map.pop!(state.sending, ref)
    finish_task(task)
    state = %{state | sending: sending}
    verdict = verdict(outcome)
    duration = System.monotonic_time() - started

    state |> note_health(verdict) |> delivered(key, verdict, duration)
  end

  defp verdict({:ok, %{status: status}}) when status in 200..299, do: :acknowledged
  # The endpoint refuses this message on purpose. The subscription goes on.
  defp verdict({:ok, %{status: 410}}), do: :refused
  defp verdict({:ok, %{status: 413}}), do: {:too_large, "http_4xx"}

  defp verdict({:ok, %{status: status, retry_after_ms: retry_after_ms}}),
    do: {:failed, EventWebhooks.status_category(status), retry_after_ms}

  defp verdict({:error, failure}), do: {:failed, Atom.to_string(failure), nil}

  defp delivered(state, :goodbye, verdict, duration) do
    %{attempts: attempts} = goodbye = state.ending
    report_delivery(state, :terminated, verdict, duration)

    case {verdict, Enum.at(state.webhooks.retry_delays_ms, attempts - 1)} do
      {{:failed, _category, _retry_after}, delay} when is_integer(delay) ->
        %{state | ending: %{goodbye | at: now() + jitter(delay)}}

      _done ->
        %{state | ending: %{goodbye | message: nil}}
    end
  end

  defp delivered(state, :gap, verdict, duration) do
    report_delivery(state, :gap, verdict, duration)

    case verdict do
      {:failed, _category, _retry_after} ->
        %{state | gap_at: now() + @gap_retry_ms}

      # A gap found while this one was on its way has cleared `gap` to be
      # announced again.
      _settled when is_nil(state.gap) ->
        state

      _settled ->
        change(%{state | gap: nil}, %{gap: false})
    end
  end

  defp delivered(state, ref, verdict, duration) do
    {^ref, item} = List.keyfind(Queue.pending(state.queue), ref, 0)

    case verdict do
      {:failed, _category, retry_after_ms} ->
        case next_attempt_at(item, retry_after_ms, state) do
          nil ->
            report_delivery(state, :event, {:abandoned, verdict}, duration)
            state |> mark_gap() |> settle(ref)

          at ->
            report_delivery(state, :event, verdict, duration)
            %{state | queue: Queue.update(state.queue, ref, &%{&1 | at: at})}
        end

      {:too_large, _category} ->
        report_delivery(state, :event, {:abandoned, verdict}, duration)
        state |> mark_gap() |> settle(ref)

      _acknowledged_or_refused ->
        report_delivery(state, :event, verdict, duration)
        settle(state, ref)
    end
  end

  defp settle(state, ref), do: note_watermark(%{state | queue: Queue.settle(state.queue, ref)})

  # `nil` when the attempts are used up. `Retry-After` can only move an attempt
  # later, and not past the time the delays allow for in total. Slow attempts
  # cost none of the others.
  defp next_attempt_at(item, retry_after_ms, state) do
    now = now()
    delays = state.webhooks.retry_delays_ms

    case Enum.at(delays, item.attempts - 1) do
      nil ->
        nil

      delay ->
        window_ends = item.first_at + round(Enum.sum(delays) * 1.2)
        max(now + jitter(delay), min(now + (retry_after_ms || 0), window_ends))
    end
  end

  # Up to a fifth longer.
  defp jitter(delay), do: delay + :rand.uniform(div(delay, 5) + 1) - 1

  # -- Endpoint health --------------------------------------------------------

  defp note_health(%{ending: ending} = state, _verdict) when not is_nil(ending), do: state

  defp note_health(state, {:failed, category, retry_after_ms}) do
    changes = %{last_error: category}

    changes =
      if state.subscription.failed_since_ms,
        do: changes,
        else: Map.put(changes, :failed_since_ms, System.system_time(:millisecond))

    # An endpoint that names a time means all of its messages.
    paused_until = now() + min(retry_after_ms || 0, Enum.max(state.webhooks.retry_delays_ms))

    %{state | paused_until: max(state.paused_until, paused_until)}
    |> change(changes)
    |> count_attempt(:failed)
    |> suspend_if_failing()
  end

  defp note_health(state, verdict) do
    changes = %{failed_since_ms: nil, last_error: nil}

    changes =
      case verdict do
        :acknowledged ->
          Map.put(changes, :last_delivery_at_ms, System.system_time(:millisecond))

        {:too_large, category} ->
          %{changes | last_error: category}

        :refused ->
          changes
      end

    state |> change(changes) |> count_attempt(:ok)
  end

  # Counts per minute, over the last hour.
  defp count_attempt(state, result) do
    minute = div(now(), 60_000)

    failures =
      state.failures
      |> Map.filter(fn {at, _counts} -> at > minute - @failure_window_minutes end)
      |> Map.update(minute, count(result, {0, 0}), &count(result, &1))

    %{state | failures: failures}
  end

  defp count(:failed, {failed, total}), do: {failed + 1, total + 1}
  defp count(:ok, {failed, total}), do: {failed, total + 1}

  defp suspend_if_failing(%{suspended_at: nil} = state) do
    {failed, total} =
      state.failures
      |> Map.values()
      |> Enum.reduce({0, 0}, fn {f, t}, {failed, total} -> {failed + f, total + t} end)

    if total >= @min_failure_sample and failed / total > @suspend_above do
      report(state, :subscription, %{outcome: :suspended})
      change(%{state | suspended_at: now()}, %{active: false})
    else
      state
    end
  end

  defp suspend_if_failing(state), do: state

  # A subscription that was taken over while suspended.
  defp suspend_if_inactive(%{subscription: %{active: false}} = state),
    do: %{state | suspended_at: now()}

  defp suspend_if_inactive(state), do: state

  # A refresh sets `active`. The time spent suspended does not count against
  # the retry window, and what was waiting is due.
  defp resume_if_active(%{suspended_at: at, subscription: %{active: true}} = state)
       when is_integer(at) do
    now = now()

    queue =
      Queue.update_all(state.queue, fn item ->
        %{item | first_at: item.first_at && item.first_at + (now - at), at: now}
      end)

    report(state, :subscription, %{outcome: :resumed})
    %{state | queue: queue, suspended_at: nil, failures: %{}, paused_until: now}
  end

  defp resume_if_active(state), do: state

  # -- Gaps and changes -------------------------------------------------------

  # Events were skipped. The next refresh reports it, and so does a `gap`
  # envelope, since some clients read only one of the two.
  defp mark_gap(state) do
    %{state | gap: nil, gap_at: now() + @gap_retry_ms}
    |> change(%{truncated: true, gap: true})
  end

  defp change(state, changes) do
    %{
      state
      | subscription: struct!(state.subscription, changes),
        changes: Map.merge(state.changes, changes)
    }
  end

  # -- Ending -----------------------------------------------------------------

  defp finish(state, %Error{} = error),
    do: finish(state, error |> Error.json(nil) |> Map.fetch!("error"))

  defp finish(state, error) when is_map(error) do
    stop_tasks(state)
    ending = %{error: error, removed: false, message: nil, attempts: 0, at: now()}
    %{state | run: nil, sending: %{}, ending: ending}
  end

  # The subscription is removed first, so nothing can be delivered on it even
  # when the endpoint never hears that it ended.
  defp remove(state) do
    case store(state, :terminate, [state.lease.owner]) do
      :ok ->
        report(state, :subscription, %{outcome: :terminated})

        message =
          EventWebhooks.control_message(
            state.subscription,
            "terminated",
            %{"error" => state.ending.error},
            []
          )

        step(%{state | ending: %{state.ending | removed: true, message: message}})

      {:error, :lease_lost} ->
        {:stop, :normal, state}

      {:error, _reason} ->
        wait(%{state | store_retry_at: now() + @store_retry_ms})
    end
  end

  defp say_goodbye(%{ending: %{message: nil}} = state), do: {:stop, :normal, state}
  defp say_goodbye(state) when map_size(state.sending) > 0, do: {:noreply, state}

  defp say_goodbye(%{ending: ending} = state) do
    delay = ending.at - now()

    if delay > 0 do
      Process.send_after(self(), :step, delay)
      {:noreply, state}
    else
      state = %{state | ending: %{ending | attempts: ending.attempts + 1}}
      {:noreply, start_sending(state, :goodbye, ending.message)}
    end
  end

  # -- Tasks ------------------------------------------------------------------

  defp start_task(state, limit_ms, fun) do
    task = Task.Supervisor.async_nolink(state.webhooks.task_supervisor, fun)
    timer = Process.send_after(self(), {:overdue, task.ref}, limit_ms)
    %{ref: task.ref, pid: task.pid, timer: timer}
  end

  defp finish_task(task) do
    Process.cancel_timer(task.timer)
    Process.demonitor(task.ref, [:flush])
  end

  defp kill_task(task) do
    finish_task(task)
    Process.exit(task.pid, :kill)
  end

  defp stop_tasks(state) do
    if state.run, do: kill_task(state.run)
    Enum.each(state.sending, fn {_ref, %{task: task}} -> kill_task(task) end)
  end

  defp store(state, function, arguments),
    do:
      EventSubscriptionStore.call(state.webhooks.store, function, [state.subscription | arguments])

  # -- Telemetry --------------------------------------------------------------

  defp report_delivery(state, kind, verdict, duration) do
    {outcome, category} =
      case verdict do
        :acknowledged -> {:acknowledged, nil}
        :refused -> {:refused, nil}
        {:abandoned, {:too_large, category}} -> {:abandoned, category}
        {:abandoned, {:failed, category, _retry_after}} -> {:abandoned, category}
        {:too_large, category} -> {:refused, category}
        {:failed, category, _retry_after} -> {:failed, category}
      end

    metadata = EventWebhooks.put_reason(%{outcome: outcome, kind: kind}, category)
    report(state, :delivery, metadata, duration)
  end

  defp report(state, event, metadata, duration \\ nil),
    do:
      EventWebhooks.telemetry(state.webhooks, event, state.subscription.name, metadata, duration)

  defp now, do: System.monotonic_time(:millisecond)
end
