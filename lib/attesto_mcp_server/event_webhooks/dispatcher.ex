defmodule AttestoMCP.Server.EventWebhooks.Dispatcher do
  @moduledoc false
  # Finds the webhook subscriptions this node should deliver and runs one
  # worker for each. A worker exists only while this node holds the
  # subscription's lease.

  use GenServer

  alias AttestoMCP.Server.{EventSubscriptionStore, EventWebhooks}
  alias AttestoMCP.Server.EventWebhooks.Worker

  @claim_page 100
  @cleanup_ms 60_000
  @stop_claim_ms 1_000

  @doc """
  Starts the dispatcher of one server. `names` is asked for the event types
  this node can deliver before each claim. A subscription to another type is
  left for a node that has it, which keeps a rolling deploy, or a type that is
  registered late, from ending it.
  """
  def start_link(server, webhooks, names),
    do: GenServer.start_link(__MODULE__, {server, webhooks, names})

  @doc "The configuration with the running dispatcher, as `EventWebhooks` takes it."
  def webhooks(dispatcher), do: GenServer.call(dispatcher, :webhooks)

  @doc "Looks for subscriptions now. Used after one was created."
  def claim(dispatcher), do: GenServer.cast(dispatcher, :claim)

  @doc "Tells this node's worker, if it has one, that a client changed the subscription."
  def refreshed(dispatcher, id), do: GenServer.cast(dispatcher, {:refreshed, id})

  @impl GenServer
  def init({server, config, names}) do
    Process.flag(:trap_exit, true)
    {:ok, task_supervisor} = Task.Supervisor.start_link()
    {:ok, workers} = DynamicSupervisor.start_link(strategy: :one_for_one)

    webhooks = Map.merge(config, %{dispatcher: self(), task_supervisor: task_supervisor})
    send(self(), :claim)
    Process.send_after(self(), :cleanup, @cleanup_ms)

    {:ok,
     %{
       server: server,
       names: names,
       webhooks: webhooks,
       workers: workers,
       lease_owner: EventWebhooks.random(16),
       running: %{},
       ids: %{},
       claiming: nil,
       claim_again: false
     }}
  end

  @impl GenServer
  def handle_call(:webhooks, _from, state), do: {:reply, state.webhooks, state}

  @impl GenServer
  def handle_cast(:claim, state), do: {:noreply, claim_subscriptions(state)}

  def handle_cast({:refreshed, id}, state) do
    case state.ids do
      %{^id => {pid, _generation}} -> send(pid, :refreshed)
      _none -> :ok
    end

    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:claim, state) do
    interval = state.webhooks.claim_interval_ms
    Process.send_after(self(), :claim, interval + :rand.uniform(div(interval, 4) + 1))
    {:noreply, claim_subscriptions(state)}
  end

  def handle_info(:cleanup, state) do
    Process.send_after(self(), :cleanup, @cleanup_ms)

    start_task(state, fn ->
      now = System.system_time(:millisecond)
      EventSubscriptionStore.call(state.webhooks.store, :cleanup_expired, [now])
    end)

    {:noreply, state}
  end

  # The store is asked in a task, so that a slow one delays no message here.
  def handle_info({ref, {:claimed, subscriptions}}, %{claiming: ref} = state) do
    Process.demonitor(ref, [:flush])
    state = Enum.reduce(subscriptions, %{state | claiming: nil}, &start_worker/2)

    if state.claim_again or length(subscriptions) == @claim_page,
      do: {:noreply, claim_subscriptions(state)},
      else: {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{claiming: ref} = state),
    do: {:noreply, %{state | claiming: nil}}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state)
      when is_map_key(state.running, ref) do
    {id, running} = Map.pop!(state.running, ref)

    ids =
      case state.ids do
        %{^id => {^pid, _generation}} -> Map.delete(state.ids, id)
        ids -> ids
      end

    {:noreply, %{state | running: running, ids: ids}}
  end

  # A supervisor of this dispatcher ended. The server restarts everything.
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}
  def handle_info(_message, state), do: {:noreply, state}

  # Workers give up their leases while the tasks they use can still run.
  @impl GenServer
  def terminate(_reason, state) do
    release_claimed(state)
    DynamicSupervisor.stop(state.workers, :shutdown)
  catch
    :exit, _reason -> :ok
  end

  # A claim that was under way has taken leases no worker will give up.
  defp release_claimed(%{claiming: nil}), do: :ok

  defp release_claimed(%{claiming: ref} = state) do
    receive do
      {^ref, {:claimed, subscriptions}} ->
        for %{id: id, generation: generation} = subscription <- subscriptions,
            not match?(%{^id => {_pid, ^generation}}, state.ids) do
          EventSubscriptionStore.call(state.webhooks.store, :release, [
            subscription,
            state.lease_owner
          ])
        end

        :ok

      {:DOWN, ^ref, :process, _pid, _reason} ->
        :ok
    after
      @stop_claim_ms -> :ok
    end
  end

  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &%{running: map_size(&1.running)})
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp claim_subscriptions(%{claiming: ref} = state) when is_reference(ref),
    do: %{state | claim_again: true}

  defp claim_subscriptions(state) do
    %{webhooks: webhooks, lease_owner: lease_owner, names: names} = state

    ref =
      start_task(state, fn ->
        {:claimed, claimed(webhooks, lease_owner, names.())}
      end)

    %{state | claiming: ref, claim_again: false}
  end

  defp claimed(_webhooks, _lease_owner, []), do: []

  defp claimed(webhooks, lease_owner, names) do
    opts = %{
      namespace: webhooks.namespace,
      lease_owner: lease_owner,
      lease_ms: webhooks.lease_ms,
      now_ms: System.system_time(:millisecond),
      names: names,
      limit: @claim_page
    }

    case EventSubscriptionStore.call(webhooks.store, :claim, [opts]) do
      {:ok, subscriptions} -> subscriptions
      {:error, _reason} -> []
    end
  end

  defp start_task(state, fun),
    do: Task.Supervisor.async_nolink(state.webhooks.task_supervisor, fun).ref

  # A worker whose lease ended while the store was unavailable is still running,
  # and this claim renewed its lease. A worker of an earlier generation is about
  # to find that its subscription is gone.
  defp start_worker(%{id: id, generation: generation} = subscription, state) do
    case state.ids do
      %{^id => {_pid, ^generation}} -> state
      _none_or_earlier -> start_new_worker(subscription, state)
    end
  end

  defp start_new_worker(subscription, state) do
    child =
      Supervisor.child_spec(
        {Worker, {state.server, state.webhooks, state.lease_owner, subscription}},
        restart: :temporary
      )

    case DynamicSupervisor.start_child(state.workers, child) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        running = Map.put(state.running, ref, subscription.id)
        entry = {pid, subscription.generation}
        %{state | running: running, ids: Map.put(state.ids, subscription.id, entry)}

      {:error, _reason} ->
        state
    end
  end
end
