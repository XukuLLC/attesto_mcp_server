defmodule AttestoMCP.Server.EventSubscription do
  @moduledoc """
  One webhook subscription of the MCP Events extension, as an
  `AttestoMCP.Server.EventSubscriptionStore` holds it.

  A subscription is identified by `:namespace` and `:id`. The id is derived
  from the principal, callback URL, event name and arguments, so the same
  `events/subscribe` call always addresses the same record. `:generation` is
  random and changes when a lapsed subscription is created again.

  `:secret` and `:previous_secret` are the client's signing secrets. They and
  the callback URL are left out of `inspect/1`. A durable store must encrypt
  the secrets.

  `:cursor` is the watermark: the endpoint has acknowledged, or the server has
  given up on, every event at or before it. Timestamps are Unix milliseconds.
  """

  @derive {Inspect, except: [:secret, :previous_secret, :url, :arguments, :identity, :cursor]}
  @enforce_keys [
    :namespace,
    :id,
    :generation,
    :owner,
    :url,
    :name,
    :arguments,
    :identity,
    :secret,
    :cursor,
    :created_at_ms,
    :expires_at_ms,
    :verified_at_ms
  ]
  defstruct @enforce_keys ++
              [
                previous_secret: nil,
                previous_secret_expires_at_ms: nil,
                replay_from_ms: nil,
                truncated: false,
                gap: false,
                active: true,
                last_delivery_at_ms: nil,
                last_error: nil,
                failed_since_ms: nil
              ]

  @type t :: %__MODULE__{
          namespace: String.t(),
          id: String.t(),
          generation: String.t(),
          owner: String.t(),
          url: String.t(),
          name: String.t(),
          arguments: map(),
          identity: map(),
          secret: String.t(),
          previous_secret: String.t() | nil,
          previous_secret_expires_at_ms: non_neg_integer() | nil,
          cursor: String.t(),
          replay_from_ms: non_neg_integer() | nil,
          truncated: boolean(),
          gap: boolean(),
          active: boolean(),
          created_at_ms: non_neg_integer(),
          expires_at_ms: non_neg_integer(),
          verified_at_ms: non_neg_integer(),
          last_delivery_at_ms: non_neg_integer() | nil,
          last_error: String.t() | nil,
          failed_since_ms: non_neg_integer() | nil
        }

  @progress_fields [
    :cursor,
    :replay_from_ms,
    :truncated,
    :gap,
    :active,
    :last_delivery_at_ms,
    :last_error,
    :failed_since_ms
  ]

  @doc "The fields a delivery worker may write through `c:AttestoMCP.Server.EventSubscriptionStore.checkpoint/4`."
  @spec progress_fields() :: [atom()]
  def progress_fields, do: @progress_fields

  @doc """
  Applies a repeated subscribe to a live subscription.

  Every store uses this rule. The secret, identity and expiry are replaced,
  delivery is active again, and `:truncated` is cleared because the caller
  reports the old value to the client. The delivery position is kept. A
  replaced secret stays usable for signing for `grace_ms`.
  """
  @spec refresh(t(), t(), non_neg_integer(), non_neg_integer()) :: t()
  def refresh(%__MODULE__{} = live, %__MODULE__{} = incoming, now_ms, grace_ms) do
    live =
      if live.secret == incoming.secret,
        do: live,
        else: %{
          live
          | secret: incoming.secret,
            previous_secret: live.secret,
            previous_secret_expires_at_ms: live.secret && now_ms + grace_ms
        }

    %{
      live
      | identity: incoming.identity,
        expires_at_ms: incoming.expires_at_ms,
        active: true,
        truncated: false
    }
  end

  @doc "Whether the subscription's granted lifetime has not ended."
  @spec live?(t(), non_neg_integer()) :: boolean()
  def live?(%__MODULE__{expires_at_ms: expires_at_ms}, now_ms), do: expires_at_ms > now_ms
end
