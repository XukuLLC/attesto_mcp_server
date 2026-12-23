defmodule AttestoMCP.Server.EventSubscriptionStore.ETS do
  @moduledoc """
  In-memory webhook subscriptions, held by one process.

  Start it in the application's supervision tree under a name and pass the name
  as the store handle:

      children = [
        {AttestoMCP.Server.EventSubscriptionStore.ETS, name: MyApp.EventSubscriptions},
        ...
      ]

      event_webhooks: [
        store: {AttestoMCP.Server.EventSubscriptionStore.ETS, MyApp.EventSubscriptions},
        ...
      ]

  A restart loses every subscription. Clients recover when they refresh, so
  the server grants at most one hour with this store unless `:max_ttl_ms` says
  otherwise. Use `AttestoMCP.Server.EventSubscriptionStore.Ecto` in production.
  """

  use GenServer

  alias AttestoMCP.Server.{EventSubscription, EventSubscriptionStore}

  @behaviour EventSubscriptionStore

  @max_cleanup 1_000

  @doc "Starts a store. Accepts `:name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, [], Keyword.take(opts, [:name]))

  @impl EventSubscriptionStore
  def lookup(store, namespace, id, owner, url, now_ms),
    do: GenServer.call(store, {:lookup, {namespace, id}, owner, url, now_ms})

  @impl EventSubscriptionStore
  def subscribe(store, %EventSubscription{} = subscription, opts),
    do: GenServer.call(store, {:subscribe, subscription, opts})

  @impl EventSubscriptionStore
  def unsubscribe(store, namespace, id),
    do: GenServer.call(store, {:unsubscribe, {namespace, id}})

  @impl EventSubscriptionStore
  def claim(store, opts), do: GenServer.call(store, {:claim, opts})

  @impl EventSubscriptionStore
  def checkpoint(store, %EventSubscription{} = subscription, lease, changes),
    do: GenServer.call(store, {:checkpoint, key(subscription), lease, changes})

  @impl EventSubscriptionStore
  def release(store, %EventSubscription{} = subscription, lease_owner),
    do: GenServer.call(store, {:release, key(subscription), lease_owner})

  @impl EventSubscriptionStore
  def terminate(store, %EventSubscription{} = subscription, lease_owner),
    do: GenServer.call(store, {:terminate, key(subscription), lease_owner})

  @impl EventSubscriptionStore
  def cleanup_expired(store, now_ms), do: GenServer.call(store, {:cleanup_expired, now_ms})

  # -- Server -----------------------------------------------------------------
  #
  # `entries` maps `{namespace, id}` to `{subscription, lease}`, where a lease
  # is `{owner, monotonic_deadline}` or `nil`.

  @impl GenServer
  def init(_opts), do: {:ok, %{}}

  @impl GenServer
  def handle_call({:lookup, {namespace, _id} = key, owner, url, now_ms}, _from, entries) do
    live = live(entries, namespace, now_ms)
    owned = Enum.filter(live, &(&1.owner == owner))

    verified_at_ms =
      owned
      |> Enum.filter(&(&1.url == url))
      |> Enum.map(& &1.verified_at_ms)
      |> Enum.max(fn -> nil end)

    {:reply,
     {:ok,
      %{
        subscription: live_entry(entries, key, now_ms),
        verified_at_ms: verified_at_ms,
        owner_count: length(owned),
        total_count: length(live)
      }}, entries}
  end

  def handle_call({:subscribe, incoming, opts}, _from, entries) do
    key = {incoming.namespace, incoming.id}

    case live_entry(entries, key, opts.now_ms) do
      nil ->
        live = live(entries, incoming.namespace, opts.now_ms)

        cond do
          Enum.count(live, &(&1.owner == incoming.owner)) >= opts.max_per_owner ->
            {:reply, {:error, {:limit, :owner}}, entries}

          length(live) >= opts.max_total ->
            {:reply, {:error, {:limit, :total}}, entries}

          true ->
            {:reply, {:ok, incoming, nil}, Map.put(entries, key, {incoming, nil})}
        end

      current ->
        updated =
          EventSubscription.refresh(current, incoming, opts.now_ms, opts.secret_grace_ms)

        {_current, lease} = Map.fetch!(entries, key)
        {:reply, {:ok, updated, current}, Map.put(entries, key, {updated, lease})}
    end
  end

  def handle_call({:unsubscribe, key}, _from, entries),
    do: {:reply, :ok, Map.delete(entries, key)}

  def handle_call({:claim, opts}, _from, entries) do
    now = monotonic_ms()

    claimed =
      entries
      |> Enum.filter(fn {{namespace, _id}, {subscription, lease}} ->
        namespace == opts.namespace and subscription.name in opts.names and
          EventSubscription.live?(subscription, opts.now_ms) and lease_free?(lease, now)
      end)
      |> Enum.take(opts.limit)

    entries =
      Enum.reduce(claimed, entries, fn {key, {subscription, _lease}}, acc ->
        Map.put(acc, key, {subscription, {opts.lease_owner, now + opts.lease_ms}})
      end)

    {:reply, {:ok, Enum.map(claimed, fn {_key, {subscription, _lease}} -> subscription end)},
     entries}
  end

  def handle_call({:checkpoint, ref, lease, changes}, _from, entries) do
    with_lease(entries, ref, lease.owner, fn key, subscription ->
      updated = struct!(subscription, Map.take(changes, EventSubscription.progress_fields()))
      deadline = monotonic_ms() + lease.ms
      {:reply, {:ok, updated}, Map.put(entries, key, {updated, {lease.owner, deadline}})}
    end)
  end

  def handle_call({:release, ref, lease_owner}, _from, entries) do
    {:reply, _result, entries} =
      with_lease(entries, ref, lease_owner, fn key, subscription ->
        {:reply, :ok, Map.put(entries, key, {subscription, nil})}
      end)

    {:reply, :ok, entries}
  end

  def handle_call({:terminate, ref, lease_owner}, _from, entries) do
    with_lease(entries, ref, lease_owner, fn key, _subscription ->
      {:reply, :ok, Map.delete(entries, key)}
    end)
  end

  def handle_call({:cleanup_expired, now_ms}, _from, entries) do
    expired =
      entries
      |> Enum.reject(fn {_key, {subscription, _lease}} ->
        EventSubscription.live?(subscription, now_ms)
      end)
      |> Enum.take(@max_cleanup)
      |> Enum.map(&elem(&1, 0))

    {:reply, {:ok, length(expired)}, Map.drop(entries, expired)}
  end

  defp key(subscription),
    do: {subscription.namespace, subscription.id, subscription.generation}

  defp with_lease(entries, {namespace, id, generation}, lease_owner, fun) do
    case Map.get(entries, {namespace, id}) do
      {%{generation: ^generation} = subscription, {^lease_owner, _deadline}} ->
        fun.({namespace, id}, subscription)

      _other ->
        {:reply, {:error, :lease_lost}, entries}
    end
  end

  defp live(entries, namespace, now_ms) do
    for {{^namespace, _id}, {subscription, _lease}} <- entries,
        EventSubscription.live?(subscription, now_ms),
        do: subscription
  end

  defp live_entry(entries, key, now_ms) do
    case Map.get(entries, key) do
      {subscription, _lease} ->
        if EventSubscription.live?(subscription, now_ms), do: subscription

      nil ->
        nil
    end
  end

  defp lease_free?(nil, _now), do: true
  defp lease_free?({_owner, deadline}, now), do: deadline <= now

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
