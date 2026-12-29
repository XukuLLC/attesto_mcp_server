defmodule AttestoMCP.Server.EventWebhooks do
  @moduledoc false
  # Webhook delivery of MCP Events: what `events/subscribe` and
  # `events/unsubscribe` do, and the parts a delivery worker shares with them.
  #
  # The server passes a `webhooks` map: the validated configuration
  # (`EventWebhooks.Config`) with `:namespace`, `:dispatcher`, `:task_supervisor`
  # and `:telemetry_metadata`.

  alias AttestoMCP.Server.{
    Error,
    EventSubscription,
    EventSubscriptionStore,
    HostCallback,
    InteractionOwner,
    Session,
    Telemetry
  }

  alias AttestoMCP.Server.EventWebhooks.{CallbackURL, Client, Dispatcher, Signature}

  @callback_timeout_ms 10_000

  # -- Subscribe --------------------------------------------------------------

  @doc """
  Creates or refreshes a subscription.

  `request` is the result of `Events.validate_request/4`. `position` runs the
  event handler once, as `events/poll` does, and returns its batch.
  `allow_verification` spends one unit of the endpoint-check rate limit.
  """
  def subscribe(webhooks, params, request, context, position, allow_verification) do
    now = System.system_time(:millisecond)

    with {:ok, identity} <- identity(context),
         {:ok, url, secret} <- delivery(params["delivery"], webhooks),
         {:ok, ttl_ms} <- ttl(params, webhooks) do
      identity = Map.merge(identity, grant(context, webhooks))

      subscription = %EventSubscription{
        namespace: webhooks.namespace,
        id: subscription_id(webhooks.namespace, identity, url, params["name"], request.arguments),
        generation: random(16),
        owner: owner(identity),
        url: url,
        name: params["name"],
        arguments: request.arguments,
        identity: identity,
        secret: secret,
        cursor: "",
        created_at_ms: now,
        expires_at_ms: now + ttl_ms,
        verified_at_ms: now
      }

      with {:ok, _context} <- authorized(webhooks, subscription),
           {:ok, found} <- lookup(webhooks, subscription, now) do
        if found.subscription,
          do: store(webhooks, subscription, false),
          else: create(webhooks, subscription, found, request, position, allow_verification)
      end
    end
  end

  defp create(webhooks, subscription, found, request, position, allow_verification) do
    with :ok <- within_limits(webhooks, found),
         {:ok, batch} <- position.(),
         subscription = start_from(subscription, request, batch),
         {:ok, subscription} <- verified(webhooks, subscription, found, allow_verification) do
      store(webhooks, subscription, batch["truncated"])
    end
  end

  # The batch only answers where delivery starts. Its events are read again by
  # the worker, so the start is before them. A replay limit is kept as a point
  # in time for that first read, and 0 stands for "no limit": either value
  # says that the client has been told about a truncated start.
  defp start_from(subscription, request, batch) do
    if batch["events"] == [] do
      %{subscription | cursor: batch["cursor"]}
    else
      replay_from_ms =
        cond do
          request.max_age_ms -> max(subscription.created_at_ms - request.max_age_ms, 0)
          batch["truncated"] -> 0
          true -> nil
        end

      %{subscription | cursor: request.cursor, replay_from_ms: replay_from_ms}
    end
  end

  defp store(webhooks, subscription, truncated) do
    opts = %{
      now_ms: System.system_time(:millisecond),
      secret_grace_ms: webhooks.secret_grace_ms,
      max_per_owner: webhooks.max_per_principal,
      max_total: webhooks.max_subscriptions
    }

    case EventSubscriptionStore.call(webhooks.store, :subscribe, [subscription, opts]) do
      {:ok, stored, nil} ->
        telemetry(webhooks, :subscription, stored.name, %{outcome: :created})
        Dispatcher.claim(webhooks.dispatcher)
        {:ok, result(stored, truncated)}

      {:ok, stored, previous} ->
        telemetry(webhooks, :subscription, stored.name, %{outcome: :refreshed})
        Dispatcher.refreshed(webhooks.dispatcher, stored.id)

        {:ok, stored |> result(previous.truncated) |> Map.put("deliveryStatus", status(previous))}

      {:error, {:limit, limit}} ->
        limited(webhooks, limit)

      {:error, _reason} ->
        store_unavailable()
    end
  end

  defp result(subscription, truncated) do
    %{
      "resultType" => "complete",
      "id" => subscription.id,
      "refreshBefore" => iso8601(subscription.expires_at_ms),
      "cursor" => subscription.cursor,
      "truncated" => truncated
    }
  end

  # What a refresh reports is the state before it, since the refresh itself
  # makes delivery active again.
  defp status(previous) do
    status = %{
      "active" => previous.active,
      "lastDeliveryAt" => previous.last_delivery_at_ms && iso8601(previous.last_delivery_at_ms),
      "lastError" => previous.last_error
    }

    if previous.failed_since_ms,
      do: Map.put(status, "failedSince", iso8601(previous.failed_since_ms)),
      else: status
  end

  # -- Unsubscribe ------------------------------------------------------------

  @doc """
  Ends a subscription. It succeeds when there is none, and does not ask
  whether the event type still exists or is still allowed, so a client can
  always stop deliveries.
  """
  def unsubscribe(webhooks, params, context) do
    arguments = Map.get(params, "arguments") || %{}
    name = params["name"]
    delivery = params["delivery"]
    url = if is_map(delivery), do: delivery["url"]

    with {:ok, identity} <- identity(context),
         true <- is_binary(name) || invalid("event_name_required"),
         true <- is_map(arguments) || invalid("event_arguments_invalid"),
         true <- CallbackURL.valid?(url) || invalid("event_callback_url_invalid") do
      id = subscription_id(webhooks.namespace, identity, url, name, arguments)

      case EventSubscriptionStore.call(webhooks.store, :unsubscribe, [webhooks.namespace, id]) do
        :ok ->
          telemetry(webhooks, :subscription, nil, %{outcome: :unsubscribed})
          Dispatcher.refreshed(webhooks.dispatcher, id)
          {:ok, %{"resultType" => "complete"}}

        {:error, _reason} ->
          store_unavailable()
      end
    end
  end

  # -- Identity ---------------------------------------------------------------

  @doc "Whether the caller is someone a webhook subscription can belong to."
  def authenticated?(context), do: match?({:ok, _identity}, identity(context))

  # The credentials of a stdio server come from its environment. They name the
  # process owner and authenticate no one.
  defp identity(%{credentials: :environment}), do: {:error, Error.forbidden()}

  defp identity(context) do
    owner = InteractionOwner.from_context(context)
    principal = owner.principal_binding

    with true <- present?(context) and principal not in [nil, "", "anonymous"],
         {:ok, encoded_principal} <- Session.encode_binding_for_store(principal),
         {:ok, tenant} <- Session.encode_binding_for_store(owner.tenant) do
      {:ok,
       %{
         "principal" => encoded_principal,
         "tenant" => tenant,
         "issuer" => text(owner.issuer),
         "subject" => text(owner.subject),
         "client_id" => text(owner.client_id),
         "scopes" => strings(context[:scopes] || context["scopes"]),
         "scope_hierarchy" => hierarchy(context[:scope_hierarchy])
       }}
    else
      _ -> {:error, Error.forbidden()}
    end
  end

  # What the host needs to ask whether the grant behind a subscription still
  # stands: the `jti` of the access token that made or last refreshed it, and
  # the value of the claim `:grant_id_claim` names. They are not part of the
  # subscription id, so a refresh with a new token addresses the same
  # subscription and replaces them. Subscriptions that an earlier release
  # stored have neither, and `:authorize` gets `nil` for both.
  defp grant(context, webhooks) do
    case field(context, :attesto_mcp_claims) do
      claims when is_map(claims) ->
        claim = webhooks.grant_id_claim
        %{"jti" => text(claims["jti"]), "grant_id" => text(claim && claims[claim])}

      _none ->
        %{"jti" => text(field(context, :jti)), "grant_id" => text(field(context, :grant_id))}
    end
  end

  defp field(context, key), do: Map.get(context, key, Map.get(context, Atom.to_string(key)))

  defp present?(context),
    do:
      Enum.any?(
        [:principal_binding, "principal_binding", :principal, "principal"],
        &(not is_nil(Map.get(context, &1)))
      )

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: nil

  defp strings(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp strings(_values), do: []

  defp hierarchy(hierarchy) when is_map(hierarchy) do
    for {scope, implied} <- hierarchy, is_binary(scope), into: %{}, do: {scope, strings(implied)}
  end

  defp hierarchy(_hierarchy), do: %{}

  # The authenticated subject: the principal, within its issuer and tenant.
  # The OAuth client is not part of it, so a client that registers again keeps
  # addressing the subscriptions it made.
  defp owner(identity), do: hash(subject(identity))
  defp subject(identity), do: [identity["issuer"], identity["tenant"], identity["principal"]]

  defp subscription_id(namespace, identity, url, name, arguments) do
    "sub_" <> binary_part(hash([namespace, subject(identity), url, name, arguments]), 0, 32)
  end

  # Subscriptions outlive a release of the runtime, so the hash is over
  # canonical JSON and not over Erlang's term format.
  defp hash(value) do
    :sha256 |> :crypto.hash(canonical_json(value)) |> Base.encode16(case: :lower)
  end

  defp canonical_json(value) when is_map(value) do
    members =
      value
      |> Enum.sort()
      |> Enum.map_intersperse(?,, fn {key, item} ->
        [Jason.encode!(key), ?:, canonical_json(item)]
      end)

    [?{, members, ?}]
  end

  defp canonical_json(value) when is_list(value),
    do: [?[, Enum.map_intersperse(value, ?,, &canonical_json/1), ?]]

  # JSON has one number type, so 1 and 1.0 are the same argument.
  defp canonical_json(value) when is_float(value) do
    integer = trunc(value)
    Jason.encode!(if(integer == value, do: integer, else: value))
  end

  defp canonical_json(value), do: Jason.encode!(value)

  # -- Request fields ---------------------------------------------------------

  defp delivery(%{"mode" => "webhook", "url" => url} = delivery, webhooks) do
    secret = delivery["secret"]

    cond do
      not CallbackURL.valid?(url) ->
        invalid("event_callback_url_invalid")

      webhooks.allowed_urls && not CallbackURL.under?(url, webhooks.allowed_urls) ->
        invalid("event_callback_url_not_allowed")

      Signature.key(secret) == :error ->
        invalid("event_secret_invalid")

      true ->
        {:ok, url, secret}
    end
  end

  defp delivery(%{"mode" => mode}, _webhooks) when is_binary(mode) and mode != "webhook",
    do: {:error, Error.unsupported("deliveryMode", %{"value" => mode})}

  defp delivery(_delivery, _webhooks), do: invalid("event_delivery_invalid")

  # An explicit null asks for no expiry, which this server does not grant.
  defp ttl(params, webhooks) do
    case Map.fetch(params, "ttlMs") do
      :error ->
        {:ok, webhooks.ttl_ms}

      {:ok, nil} ->
        {:ok, webhooks.max_ttl_ms}

      {:ok, ttl} when is_integer(ttl) ->
        {:ok, ttl |> max(webhooks.min_ttl_ms) |> min(webhooks.max_ttl_ms)}

      {:ok, _other} ->
        invalid("event_ttl_invalid")
    end
  end

  # -- Checks before a subscription is created --------------------------------

  defp authorized(webhooks, subscription) do
    case authorize(webhooks, subscription) do
      {:ok, context} ->
        {:ok, context}

      {:error, :forbidden} ->
        {:error, Error.forbidden()}

      {:error, :unavailable} ->
        {:error, Error.internal(%{"reason" => "event_authorization_unavailable"})}
    end
  end

  defp lookup(webhooks, subscription, now) do
    %{namespace: namespace, id: id, owner: owner, url: url} = subscription

    case EventSubscriptionStore.call(webhooks.store, :lookup, [namespace, id, owner, url, now]) do
      {:ok, found} -> {:ok, found}
      {:error, _reason} -> store_unavailable()
    end
  end

  # The store enforces the limits. Checking here first spares a third party
  # the endpoint check of a subscription that would be refused anyway.
  defp within_limits(webhooks, found) do
    cond do
      found.owner_count >= webhooks.max_per_principal -> limited(webhooks, :owner)
      found.total_count >= webhooks.max_subscriptions -> limited(webhooks, :total)
      true -> :ok
    end
  end

  defp limited(webhooks, :owner), do: exhausted("subscriptions", webhooks.max_per_principal)
  defp limited(_webhooks, :total), do: exhausted("serverSubscriptions", nil)

  defp exhausted(limit, max), do: {:error, Error.resource_exhausted(limit, max)}

  defp verified(webhooks, subscription, found, allow_verification) do
    verified_at = found.verified_at_ms

    cond do
      CallbackURL.under?(subscription.url, webhooks.verified_urls) ->
        {:ok, subscription}

      is_integer(verified_at) and
          subscription.created_at_ms - verified_at < webhooks.verification_ttl_ms ->
        {:ok, %{subscription | verified_at_ms: verified_at}}

      allow_verification.(CallbackURL.host(subscription.url)) != :ok ->
        exhausted("endpointVerifications", nil)

      true ->
        with :ok <- verify_endpoint(webhooks, subscription),
             do: {:ok, %{subscription | verified_at_ms: System.system_time(:millisecond)}}
    end
  end

  defp verify_endpoint(webhooks, subscription) do
    challenge = random(32)

    message =
      control_message(subscription, "verification", %{"challenge" => challenge}, [
        subscription.secret
      ])

    started = System.monotonic_time()

    outcome =
      case bounded(webhooks, webhooks.delivery_timeout_ms, fn ->
             Client.post(message, webhooks)
           end) do
        {:ok, {:ok, %{status: status, body: body}}} when status in 200..299 ->
          if echoes?(body, challenge), do: :ok, else: "challenge_failed"

        {:ok, {:ok, %{status: status}}} ->
          status_category(status)

        {:ok, {:error, failure}} ->
          Atom.to_string(failure)

        :timeout ->
          "timeout"

        :failed ->
          "connection_refused"
      end

    telemetry(
      webhooks,
      :verification,
      subscription.name,
      %{outcome: if(outcome == :ok, do: :ok, else: :error)} |> put_reason(outcome),
      System.monotonic_time() - started
    )

    if outcome == :ok, do: :ok, else: {:error, Error.callback_endpoint(outcome)}
  end

  defp echoes?(body, challenge) do
    case Jason.decode(body) do
      {:ok, %{"challenge" => echoed}} when is_binary(echoed) ->
        Plug.Crypto.secure_compare(echoed, challenge)

      _other ->
        false
    end
  end

  # -- Shared with the delivery worker ----------------------------------------

  @doc """
  Asks the host whether a subscription may go on, and returns the context its
  handler runs with.
  """
  def authorize(webhooks, subscription) do
    with {:ok, context, request} <- stored_context(subscription) do
      case bounded(webhooks, @callback_timeout_ms, fn ->
             HostCallback.invoke(webhooks.authorize, [request])
           end) do
        {:ok, allowed} when allowed in [true, :ok] -> {:ok, context}
        {:ok, {:ok, extra}} when is_map(extra) -> {:ok, Map.merge(context, extra)}
        {:ok, refused} when refused in [false, {:error, :forbidden}] -> {:error, :forbidden}
        _other -> {:error, :unavailable}
      end
    end
  end

  defp stored_context(%{identity: identity} = subscription) do
    with {:ok, principal} <- Session.decode_binding_from_store(identity["principal"]),
         {:ok, tenant} <- Session.decode_binding_from_store(identity["tenant"]) do
      context = %{
        principal: principal,
        principal_binding: principal,
        tenant: tenant,
        issuer: identity["issuer"],
        subject: identity["subject"],
        client_id: identity["client_id"],
        scopes: identity["scopes"],
        scope_hierarchy: identity["scope_hierarchy"],
        jti: identity["jti"],
        grant_id: identity["grant_id"]
      }

      request =
        context
        |> Map.drop([:principal_binding, :scope_hierarchy])
        |> Map.merge(Map.take(subscription, [:id, :name, :arguments]))

      {:ok, context, request}
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc "A signed control envelope. Its `webhook-id` is `msg_<type>_<random>`."
  def control_message(subscription, type, fields, secrets) do
    %{
      url: subscription.url,
      subscription_id: subscription.id,
      webhook_id: "msg_#{type}_#{random(16)}",
      body: Jason.encode!(Map.put(fields, "type", type)),
      secrets: secrets
    }
  end

  @doc "The fixed category a status is reported as. Redirects are not followed and count as 4xx."
  def status_category(status) when status >= 500, do: "http_5xx"
  def status_category(_status), do: "http_4xx"

  @doc "A random identifier of `bytes` bytes: ASCII letters, digits, `_` and `-`."
  def random(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc false
  def telemetry(webhooks, event, name, metadata, duration \\ nil) do
    measurements = if duration, do: %{count: 1, duration: duration}, else: %{count: 1}

    Telemetry.execute(
      [:event_webhook, event],
      measurements,
      Map.merge(metadata, %{
        primitive_type: :event,
        primitive_identity: name,
        telemetry_metadata: webhooks.telemetry_metadata
      })
    )
  end

  @doc "Adds a failure category to telemetry metadata."
  def put_reason(metadata, category) when is_binary(category),
    do: Map.put(metadata, :reason, String.to_existing_atom(category))

  def put_reason(metadata, _category), do: metadata

  # The atoms `put_reason/2` relies on.
  @doc false
  def categories,
    do: [:connection_refused, :timeout, :tls_error, :http_4xx, :http_5xx, :challenge_failed]

  # Runs host code or a request in its own process, which is killed at the
  # limit. The crash of either is not the caller's.
  defp bounded(webhooks, timeout_ms, fun) do
    task =
      Task.Supervisor.async_nolink(webhooks.task_supervisor, fn ->
        try do
          {:ok, fun.()}
        catch
          _kind, _reason -> :failed
        end
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> :timeout
      {:exit, _reason} -> :failed
    end
  end

  defp iso8601(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp store_unavailable,
    do: {:error, Error.internal(%{"reason" => "event_subscription_store_unavailable"})}

  defp invalid(reason), do: {:error, Error.invalid_params(%{"reason" => reason})}
end
