defmodule AttestoMCP.Server.EventWebhooks.Config do
  @moduledoc false
  # The `:event_webhooks` server option, validated once at startup.

  alias AttestoMCP.Server.{EventSubscriptionStore, HostCallback}
  alias AttestoMCP.Server.EventWebhooks.{CallbackURL, Client}

  @day_ms 86_400_000
  @hour_ms 3_600_000
  # Jitter adds up to a fifth, which makes this fifteen minutes between attempts.
  @max_retry_window_ms 750_000

  @positive [
    min_ttl_ms: 300_000,
    max_per_principal: 100,
    max_subscriptions: 10_000,
    verification_ttl_ms: @day_ms,
    secret_grace_ms: 900_000,
    authorize_interval_ms: 60_000,
    delivery_timeout_ms: 10_000,
    lease_ms: 45_000,
    claim_interval_ms: 5_000
  ]

  @keys [
          :store,
          :authorize,
          :grant_id_claim,
          :webhook_id,
          :ttl_ms,
          :max_ttl_ms,
          :allowed_urls,
          :verified_urls,
          :retry_delays_ms,
          :allow_loopback,
          :allowed_cidrs,
          :resolver,
          :connect_options
        ] ++ Keyword.keys(@positive)

  @doc "Validates the option and fills in defaults. `nil` leaves webhooks off."
  def new!(nil), do: nil

  def new!(opts) do
    unless Keyword.keyword?(opts), do: invalid!("must be a keyword list")

    case Enum.uniq(Keyword.keys(opts) -- @keys) do
      [] -> :ok
      unknown -> invalid!("has unknown keys: #{inspect(unknown)}")
    end

    unless Client.available?() do
      invalid!(~s(requires the optional :mint dependency. Add {:mint, ">= 1.12.2 and < 2.0.0"}))
    end

    store = store!(opts[:store])

    unless HostCallback.valid?(opts[:authorize], 1),
      do: invalid!(":authorize must be a supported one-argument callback")

    config =
      @positive
      |> Map.new(fn {key, default} -> {key, positive!(key, Keyword.get(opts, key, default))} end)
      |> Map.merge(%{
        store: store,
        authorize: opts[:authorize],
        grant_id_claim: grant_id_claim!(opts[:grant_id_claim]),
        webhook_id: webhook_id!(Keyword.get(opts, :webhook_id, :event_id)),
        allowed_urls: allowed_urls!(opts[:allowed_urls]),
        verified_urls: prefixes!(:verified_urls, Keyword.get(opts, :verified_urls, [])),
        retry_delays_ms:
          retry_delays!(Keyword.get(opts, :retry_delays_ms, [5_000, 30_000, 120_000, 480_000])),
        connect_options: connect_options!(Keyword.get(opts, :connect_options, [])),
        target_options: target_options!(opts)
      })
      |> put_ttls(opts)

    if config.lease_ms <= config.delivery_timeout_ms,
      do: invalid!(":lease_ms must be longer than :delivery_timeout_ms")

    config
  end

  # A server must keep a subscription for the lifetime it granted. The
  # in-memory store cannot promise a day.
  defp put_ttls(config, opts) do
    ceiling =
      if elem(config.store, 0) == EventSubscriptionStore.ETS, do: @hour_ms, else: @day_ms

    max_ttl = positive!(:max_ttl_ms, Keyword.get(opts, :max_ttl_ms, ceiling))
    ttl = positive!(:ttl_ms, Keyword.get(opts, :ttl_ms, max_ttl))

    if config.min_ttl_ms > ttl or ttl > max_ttl,
      do: invalid!("must have :min_ttl_ms <= :ttl_ms <= :max_ttl_ms")

    Map.merge(config, %{ttl_ms: ttl, max_ttl_ms: max_ttl})
  end

  defp store!({module, _handle} = store) when is_atom(module) and not is_nil(module) do
    unless Code.ensure_loaded?(module) and
             Enum.all?(EventSubscriptionStore.callbacks(), fn {function, arity} ->
               function_exported?(module, function, arity)
             end) do
      invalid!(":store module must implement AttestoMCP.Server.EventSubscriptionStore")
    end

    store
  end

  defp store!(_store), do: invalid!(":store must be a {module, store} adapter tuple")

  defp grant_id_claim!(nil), do: nil
  defp grant_id_claim!(claim) when is_binary(claim) and claim != "", do: claim
  defp grant_id_claim!(_claim), do: invalid!(":grant_id_claim must be nil or a non-empty string")

  defp webhook_id!(value) when value in [:event_id, :random], do: value
  defp webhook_id!(_value), do: invalid!(":webhook_id must be :event_id or :random")

  defp allowed_urls!(nil), do: nil
  defp allowed_urls!([_ | _] = prefixes), do: prefixes!(:allowed_urls, prefixes)
  defp allowed_urls!(_value), do: invalid!(":allowed_urls must be a non-empty list")

  defp prefixes!(key, prefixes) do
    if is_list(prefixes) and Enum.all?(prefixes, &CallbackURL.valid_prefix?/1),
      do: prefixes,
      else: invalid!("#{inspect(key)} must be a list of https URL prefixes without a query")
  end

  defp retry_delays!(delays) do
    valid? =
      is_list(delays) and length(delays) in 1..4 and
        Enum.all?(delays, &(is_integer(&1) and &1 > 0)) and
        Enum.sum(delays) <= @max_retry_window_ms

    if valid?,
      do: delays,
      else:
        invalid!(
          ":retry_delays_ms must be one to four positive integers that add up to at most #{@max_retry_window_ms}"
        )
  end

  # Clients choose the endpoint, so a failed handshake is not worth a line in
  # the host's log. It is counted in telemetry.
  defp connect_options!(options) do
    if Keyword.keyword?(options) and Keyword.keyword?(options[:transport_opts] || []) do
      transport_opts = Keyword.put_new(options[:transport_opts] || [], :log_level, :none)
      Keyword.put(options, :transport_opts, transport_opts)
    else
      invalid!(":connect_options must be a keyword list")
    end
  end

  defp target_options!(opts) do
    allow_loopback = Keyword.get(opts, :allow_loopback, false)
    unless is_boolean(allow_loopback), do: invalid!(":allow_loopback must be boolean")

    allowed_cidrs = Keyword.get(opts, :allowed_cidrs, [])
    _ = Attesto.IPAddress.parse_cidrs!(allowed_cidrs)

    resolver = Keyword.get(opts, :resolver)

    unless is_nil(resolver) or is_function(resolver, 2),
      do: invalid!(":resolver must be a two-argument function")

    [allow_loopback: allow_loopback, allowed_cidrs: allowed_cidrs, resolver: resolver]
  end

  defp positive!(_key, value) when is_integer(value) and value > 0, do: value
  defp positive!(key, _value), do: invalid!("#{inspect(key)} must be a positive integer")

  defp invalid!(message), do: raise(ArgumentError, ":event_webhooks " <> message)
end
