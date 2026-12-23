defmodule AttestoMCP.Server.EventSubscriptionStore do
  @moduledoc """
  Storage contract for webhook subscriptions of the MCP Events extension.

  Records are `AttestoMCP.Server.EventSubscription` structs. Two
  implementations are bundled:

    * `AttestoMCP.Server.EventSubscriptionStore.Ecto` keeps subscriptions in
      PostgreSQL, for production and for more than one node.
    * `AttestoMCP.Server.EventSubscriptionStore.ETS` keeps them in one process,
      for development, tests, and single nodes that grant short lifetimes.

  ## Leases

  One worker delivers a subscription at a time. `c:claim/2` gives a worker's
  node a lease, `c:checkpoint/4` extends it, and `c:release/3` gives it up. A
  lease that is not extended ends, and another node may claim the
  subscription. A store must measure leases on its own clock, not on the
  caller's, and must make a claim atomic.

  `c:checkpoint/4`, `c:release/3` and `c:terminate/3` only act for the current
  holder of the lease and the same `:generation`. The worker calls
  `c:checkpoint/4` before every delivery, so a store that answers
  `{:error, :lease_lost}` stops a worker whose subscription was removed,
  recreated or taken over.

  A store must not log or return signing secrets in errors.
  """

  alias AttestoMCP.Server.EventSubscription

  @type store :: term()
  @type namespace :: String.t()
  @type id :: String.t()
  @type now_ms :: non_neg_integer()

  @typedoc "A configured adapter module and its opaque store handle."
  @type adapter :: {module(), store()}

  @typedoc "Limits and times for `c:subscribe/3`."
  @type subscribe_opts :: %{
          now_ms: now_ms(),
          secret_grace_ms: non_neg_integer(),
          max_per_owner: pos_integer(),
          max_total: pos_integer()
        }

  @typedoc "What `c:claim/2` should take. Only subscriptions to `:names` are claimed."
  @type claim_opts :: %{
          namespace: namespace(),
          lease_owner: String.t(),
          lease_ms: pos_integer(),
          now_ms: now_ms(),
          names: [String.t()],
          limit: pos_integer()
        }

  @typedoc "The holder and length of a lease."
  @type lease :: %{owner: String.t(), ms: pos_integer()}

  @doc """
  Reads what `events/subscribe` decides on before it contacts the endpoint.

  `:subscription` is the live record with this id, or `nil`. `:verified_at_ms`
  is the latest verification among the owner's live subscriptions to `url`.
  The counts are of live subscriptions.
  """
  @callback lookup(store(), namespace(), id(), String.t(), String.t(), now_ms()) ::
              {:ok,
               %{
                 subscription: EventSubscription.t() | nil,
                 verified_at_ms: non_neg_integer() | nil,
                 owner_count: non_neg_integer(),
                 total_count: non_neg_integer()
               }}
              | {:error, term()}

  @doc """
  Creates the subscription, or refreshes the live one with the same id.

  Returns the stored record and the record as it was before, which is `nil`
  for a new subscription. A refresh follows
  `AttestoMCP.Server.EventSubscription.refresh/4` and never fails a limit. The
  limits must hold under concurrent calls.
  """
  @callback subscribe(store(), EventSubscription.t(), subscribe_opts()) ::
              {:ok, EventSubscription.t(), EventSubscription.t() | nil}
              | {:error, {:limit, :owner | :total} | term()}

  @doc "Removes a subscription. Removing one that does not exist succeeds."
  @callback unsubscribe(store(), namespace(), id()) :: :ok | {:error, term()}

  @doc "Leases live subscriptions that no one holds a current lease on."
  @callback claim(store(), claim_opts()) :: {:ok, [EventSubscription.t()]} | {:error, term()}

  @doc """
  Extends the lease, writes `changes`, and returns the current record.

  `changes` holds only fields from
  `AttestoMCP.Server.EventSubscription.progress_fields/0`. The returned record
  carries whatever a refresh on another node changed.
  """
  @callback checkpoint(store(), EventSubscription.t(), lease(), changes :: map()) ::
              {:ok, EventSubscription.t()} | {:error, :lease_lost | term()}

  @doc "Gives up the lease and keeps the subscription."
  @callback release(store(), EventSubscription.t(), lease_owner :: String.t()) ::
              :ok | {:error, term()}

  @doc "Removes a subscription the server ended, for the current lease holder only."
  @callback terminate(store(), EventSubscription.t(), lease_owner :: String.t()) ::
              :ok | {:error, :lease_lost | term()}

  @doc "Deletes at most 1,000 expired subscriptions and returns how many."
  @callback cleanup_expired(store(), now_ms()) :: {:ok, non_neg_integer()} | {:error, term()}

  @callbacks [
    lookup: 6,
    subscribe: 3,
    unsubscribe: 3,
    claim: 2,
    checkpoint: 4,
    release: 3,
    terminate: 3,
    cleanup_expired: 2
  ]

  @doc false
  def callbacks, do: @callbacks

  @doc false
  # The one way the server calls a store. A store that raises, exits or
  # returns something else is unavailable; the reason is not kept because it
  # can carry the record, and with it the secret.
  def call({module, store}, function, arguments) do
    case apply(module, function, [store | arguments]) do
      :ok -> :ok
      result when elem(result, 0) in [:ok, :error] -> result
      _other -> {:error, :store_unavailable}
    end
  catch
    _kind, _reason -> {:error, :store_unavailable}
  end
end
