defmodule AttestoMCP.Server.Plug do
  @moduledoc """
  Plug-compatible Streamable HTTP boundary for modern and legacy MCP.

  Every protected MCP leg authenticates through `AttestoMCP.Plug.ProtectResource`
  before package-owned request decoding or registry dispatch. A host parser
  placed earlier in the endpoint runs before this Plug and must apply its own
  input limit. Metadata discovery is the one intentionally public route
  defined by RFC 9728. Hosts may select
  request-scoped tool streams with `stream_tools` or `stream_all_tools`; both
  options are validated during `init/1`.

  `:subscription_timeout` (milliseconds, default 300000) is how long a
  `subscriptions/listen` stream lasts, counted from when the listen request is
  dispatched; keepalives and notifications do not extend it. At the deadline
  the stream ends with the listen request's final response. The deadline is
  enforced once dispatch returns, so a dispatch that itself runs longer
  (bounded by `request_timeout`) delays the end by that much. When a proxy or
  hosting platform caps request duration, set it below that cap. Open
  `subscriptions/listen` streams are not counted against request concurrency
  limits once dispatch returns and have no separate open-stream cap; the
  effective bound is `rate_limits.subscriptions` multiplied by
  `subscription_timeout` (up to about 500 concurrent streams per principal and
  address with defaults), costing roughly 83 KiB per stream with a small filter
  and up to roughly 1.1 MiB with 128 maximum-length URIs (up to roughly 550 MiB
  per principal and address at the default bound).

  `:auth` accepts either a keyword list or a zero-arity remote callback/MFA
  returning one. Resolver-backed authentication is evaluated for every
  applicable MCP or metadata request, so runtime authorization configuration
  is not captured by router compilation. The trusted resolver may supply the
  canonical resource or origin at runtime; it is checked against the configured
  Plug path and reused for metadata and audience verification. A resolver may
  not replace the boundary's canonical assign keys, and failures fail the
  request closed.

  Set `:scope_hierarchy` in `:auth` to a map of broader scope tokens to lists
  of narrower tokens, such as `%{"mcp:admin" => ["mcp:tools:read"]}`. Implication
  is transitive for method checks, definition checks, and notification delivery.
  Insufficient-scope challenges list the operation's required scopes.

  Set `:allowed_origins` in `:auth` to accept additional browser origins.
  Each entry is a serialized HTTP(S) origin with an optional port. Static
  entries are validated at initialization, and resolver entries at resolution.
  The request and configured origins are normalized before comparison.

  Built-in 401 challenges omit `scope` by default. Under the MCP authorization
  scope selection strategy, clients then request the `scopes_supported` from
  Protected Resource Metadata. In `:auth`, set `:challenge_scopes` to a list of
  RFC 6749 §3.3 scope tokens or a one-arity function receiving the connection.
  An empty list, an invalid callback result, or a callback failure omits `scope`.
  A host's `:www_authenticate` callback controls the entire challenge.

  Set `auth: [challenge_scopes: &AttestoMCP.Server.Plug.method_challenge_scopes/1]`
  to advertise method scopes as in 3.11.0. Clients that request exactly the
  challenge's scope receive only the method's minimum. When a server filters
  listings by scope, those clients cannot see hidden tools and receive no
  `403 insufficient_scope` for them to trigger step-up authorization.

  `allow_dynamic_origin: true` derives the resource origin from each request's
  `Host` header and exists only for local development. In that mode the Plug
  answers only requests whose `Host` is in `:allowed_hosts` (default
  `localhost`, `127.0.0.1`, and `::1`, each with or without a port) and
  refuses every other with `403`. A browser page whose DNS name was rebound to
  the loopback address sends an `Origin` equal to the `Host` it reached, so the
  `Origin` comparison alone cannot stop it; the host allowlist does.

  A host may keep that canonical resource pinned for RFC 9728 metadata while
  accepting tokens for an explicit set of alternate gateway identifiers by
  supplying Attesto core's `:trusted_audiences` inside `:auth`. The list
  replaces the single-resource audience policy, so it must include the
  canonical resource when direct clients should remain accepted. When `:auth`
  supplies a custom `:verify` callback, returned claims are checked for sender
  confirmation only and `aud` is not re-checked after the callback returns;
  the callback is handed `:trusted_audiences` in its options and must verify
  the token's audience against it.

  `:principal_binding` may derive a bounded stable identity from the complete
  authenticated principal without replacing the value handlers receive.
  `:client_ip` may derive the canonical IPv4 or IPv6 tuple used by both
  authenticated and failed-authentication rate-limit buckets. It accepts a
  one-argument function or MFA receiving the `Plug.Conn`; when omitted,
  `conn.remote_ip` is used verbatim. Explicit callback failures and non-IP
  returns fail closed and emit neutral `client_ip/exception` telemetry.
  `:authorize` is a separate mount-level business-policy callback. It receives
  the authenticated base context once per protected HTTP leg; only literal
  `true` permits the request, and denial is a neutral 403 before POST body
  reading or protocol dispatch.

  For `{module, function, extra_args}` callbacks (`:principal_binding`,
  `:client_ip`, `:authorize`, `:context_builder`), the per-call arguments
  come first and `extra_args` after them
  (`apply(module, function, call_args ++ extra_args)`), as in every Attesto
  package. Releases before 3.0 passed `extra_args` first.
  """
  import Plug.Conn

  alias AttestoMCP.Server

  alias AttestoMCP.Server.{
    AuthOutcome,
    AuthRefusal,
    Error,
    Events,
    HeaderName,
    HostCallback,
    JSONRPC,
    LegacySession,
    Protocol,
    Schema,
    ScopeMap,
    ScopePolicy,
    Session,
    Telemetry,
    WWWAuthenticate
  }

  @behaviour Plug
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @legacy_2025_06_18 "2025-06-18"
  @legacy_versions [@legacy, @legacy_2025_06_18]
  @max_safe_integer 9_007_199_254_740_991
  @max_request_headers 64
  @max_request_header_name_bytes 256
  @max_request_header_value_bytes 8_192
  @max_request_header_bytes 65_536
  @default_max_body_bytes 2_000_000
  # Hosts a dynamic-origin (local development) mount answers for unless the
  # operator lists its own. Loopback names only: the mode exists so a
  # developer's browser can reach a server on this machine.
  @default_dynamic_origin_hosts ["localhost", "127.0.0.1", "::1"]
  @default_max_message_bytes 1_000_000
  @legacy_session_private :attesto_mcp_server_legacy_session
  @static_path_pattern ~r/\A\/(?:[A-Za-z0-9._~-]+(?:\/[A-Za-z0-9._~-]+)*)?\z/
  @resolver_assign_keys %{
    claims_key: :attesto_mcp_claims,
    context_key: :attesto_context,
    principal_key: :attesto_mcp_principal,
    scopes_key: :attesto_mcp_scopes,
    sender_key: :attesto_mcp_sender
  }
  @principal_binding_assign_key :attesto_mcp_principal_binding
  @handler_context_private_key :attesto_mcp_handler_context
  @challenge_policy_private :attesto_mcp_challenge_policy
  @allowed_plug_option_keys [
    :server,
    :path,
    :auth,
    :scope_map,
    :scope_policy,
    :default_scopes,
    :scopes_supported,
    :context_builder,
    :principal_binding,
    :client_ip,
    :authorize,
    :subscription_scopes,
    :max_body_bytes,
    :max_message_bytes,
    :allow_http,
    :allow_dynamic_origin,
    :allowed_hosts,
    :origin,
    :base_url,
    :resource,
    :resource_audience,
    :stream_keepalive_ms,
    :legacy_keepalive_ms,
    :subscription_timeout,
    :stream_queue_size,
    :subscription_queue_size,
    :max_queue,
    :stream_all_tools,
    :stream_tools
  ]

  @typedoc """
  A runtime resolver for the Plug's `:auth` keyword list.

  In static and resolved `:auth` lists, `:challenge_scopes` accepts RFC 6749
  §3.3 scope tokens as a list or a one-arity function receiving a `Plug.Conn`.
  The default `[]` omits `scope` from built-in 401 challenges. Use
  `&AttestoMCP.Server.Plug.method_challenge_scopes/1` to advertise method
  minima. Clients that request those minima miss tools hidden by scope and
  receive no 403 challenge for those tools to trigger step-up.
  """
  @type auth_options_resolver ::
          (-> keyword())
          | {module(), atom()}
          | {module(), atom(), [term()]}

  @typedoc "An explicit definition-based authorization mode for one MCP method."
  @type scope_policy_mode :: :visible_definitions | :selected_definition

  @typedoc "Per-method opt-ins to definition-based HTTP authorization."
  @type scope_policy :: %{optional(String.t()) => scope_policy_mode()}

  @typedoc "Supported Plug boundary options."
  @type plug_option ::
          {:server, pid() | atom()}
          | {:path, String.t()}
          | {:auth, keyword() | auth_options_resolver()}
          | {:scope_map, map()}
          | {:scope_policy, scope_policy()}
          | {:default_scopes, [String.t()]}
          | {:scopes_supported, [String.t()]}
          | {:context_builder,
             (Plug.Conn.t() -> map()) | {module(), atom()} | {module(), atom(), [term()]}}
          | {:principal_binding,
             (term() -> term()) | {module(), atom()} | {module(), atom(), [term()]}}
          | {:client_ip,
             (Plug.Conn.t() -> :inet.ip_address())
             | {module(), atom()}
             | {module(), atom(), [term()]}}
          | {:authorize, (map() -> boolean()) | {module(), atom()} | {module(), atom(), [term()]}}
          | {:subscription_scopes, [String.t()]}
          | {:max_body_bytes, pos_integer()}
          | {:max_message_bytes, pos_integer()}
          | {:allow_http, boolean()}
          | {:allow_dynamic_origin, boolean()}
          | {:allowed_hosts, [String.t()]}
          | {:origin, String.t()}
          | {:base_url, String.t()}
          | {:resource, String.t()}
          | {:resource_audience, String.t()}
          | {:stream_keepalive_ms, pos_integer()}
          | {:legacy_keepalive_ms, pos_integer()}
          | {:subscription_timeout, pos_integer()}
          | {:stream_queue_size, pos_integer()}
          | {:subscription_queue_size, pos_integer()}
          | {:max_queue, pos_integer()}
          | {:stream_all_tools, boolean()}
          | {:stream_tools, [String.t()]}

  @doc """
  Checks, once, that `opts` give this Plug a complete authentication
  configuration, raising `ArgumentError` when they do not.

  `init/1` already validates static options, which Phoenix runs at compile
  time in test and production. An `auth:` resolver (a function or
  `{module, function, args}`) is only called per request, so a resolver that
  returns no pinned resource or no token audience policy would otherwise
  surface as an error on the first request to the MCP route, in any
  environment. Call this from your application's `start/2`, after the
  supervision tree (including the MCP server) has started, with the same
  options the router passes to this Plug:

      def start(_type, _args) do
        with {:ok, pid} <- Supervisor.start_link(children, opts) do
          AttestoMCP.Server.Plug.verify_auth!(MyAppWeb.Router.mcp_options())
          {:ok, pid}
        end
      end

  It runs the resolver once and applies the checks a request applies,
  including the token audience policy `AttestoMCP.Plug.ProtectResource`
  requires. A resolver that depends on request data cannot be checked this
  way.
  """
  @spec verify_auth!([plug_option()]) :: :ok
  def verify_auth!(opts) when is_list(opts) do
    opts
    |> init()
    |> resolve_authentication!()

    :ok
  end

  @doc "Initializes a Plug state for an already-supervised server and pinned auth boundary."
  @spec init([plug_option()]) :: map()
  @impl Plug
  def init(opts) do
    server =
      case Keyword.fetch(opts, :server) do
        {:ok, server} when is_pid(server) ->
          if Process.alive?(server), do: server, else: raise(ArgumentError, "server is not alive")

        {:ok, server} when is_atom(server) ->
          server

        {:ok, _server} ->
          raise ArgumentError, "server must be a supervised pid or registered name"

        :error ->
          raise ArgumentError, "server must be an already-supervised pid or registered name"
      end

    path = Keyword.get(opts, :path, "/mcp")
    validate_principal_binding!(opts)
    validate_client_ip!(opts)
    validate_mount_authorizer!(opts)
    validate_plug_options!(opts)
    validate_path!(path)
    validate_initial_transport_limits!(server, opts)

    {auth_opts, auth_boundary, auth_resolver} = initialize_authentication(opts, path)

    validate_stream_options!(opts)
    scope_map = Keyword.get(opts, :scope_map)
    scope_policy = Keyword.get(opts, :scope_policy)

    deferred_scope_policy_validation? =
      is_map(scope_policy) and not server_available_at_init?(server)

    if Keyword.has_key?(opts, :scope_map),
      do: validate_scope_map_option!(scope_map)

    ScopePolicy.validate!(scope_policy)
    validate_effective_scope_policy_overlap!(server, opts, scope_policy)
    validate_scope_list_option!(opts, :default_scopes, allow_empty: false)
    validate_scope_list_option!(opts, :scopes_supported, allow_empty: false)
    validate_context_builder!(Keyword.get(opts, :context_builder))
    validate_subscription_scopes!(Keyword.get(opts, :subscription_scopes))

    %{
      server: server,
      path: path,
      auth_opts: auth_opts,
      scope_opts: Keyword.merge(auth_opts || [], opts),
      auth_boundary: auth_boundary,
      auth_resolver: auth_resolver,
      auth_source_opts: opts,
      deferred_scope_policy_validation?: deferred_scope_policy_validation?,
      opts: opts
    }
  end

  defp server_available_at_init?(server) when is_pid(server), do: Process.alive?(server)
  defp server_available_at_init?(server) when is_atom(server), do: is_pid(Process.whereis(server))

  defp validate_plug_options!(opts) do
    unknown = Keyword.keys(opts) -- @allowed_plug_option_keys

    if unknown != [],
      do: raise(ArgumentError, "unknown Plug option(s): #{inspect(Enum.uniq(unknown))}")
  end

  defp validate_path!(path) when is_binary(path) do
    invalid_segment? = Enum.any?(String.split(path, "/"), &(&1 in [".", ".."]))

    if path == "" or not Regex.match?(@static_path_pattern, path) or invalid_segment? do
      raise ArgumentError,
            ":path must be an absolute static ASCII path using only unreserved URI characters and slash separators"
    end
  end

  defp validate_path!(_), do: raise(ArgumentError, ":path must be an absolute string")

  defp validate_scope_map_option!(scope_map), do: ScopeMap.validate!(scope_map)

  defp validate_effective_scope_policy_overlap!(_server, _opts, nil), do: :ok

  defp validate_effective_scope_policy_overlap!(server, opts, scope_policy)
       when is_map(scope_policy) do
    effective_scope_map =
      if Keyword.has_key?(opts, :scope_map) do
        Keyword.get(opts, :scope_map)
      else
        server_scope_map_at_init!(server)
      end

    ScopePolicy.validate_overlap!(effective_scope_map, scope_policy)
  end

  defp server_scope_map_at_init!(server) when is_pid(server) do
    if Process.alive?(server), do: fetch_server_scope_map!(server), else: nil
  end

  defp server_scope_map_at_init!(server) when is_atom(server) do
    if is_pid(Process.whereis(server)), do: fetch_server_scope_map!(server), else: nil
  end

  defp fetch_server_scope_map!(server) do
    server
    |> Server.options()
    |> Keyword.get(:scope_map)
  rescue
    _ -> raise ArgumentError, "cannot validate server :scope_map for :scope_policy"
  catch
    _kind, _reason -> raise ArgumentError, "cannot validate server :scope_map for :scope_policy"
  end

  defp validate_subscription_scopes!(nil), do: :ok

  defp validate_subscription_scopes!(scopes)
       when is_list(scopes) and scopes != [] do
    valid? =
      Enum.all?(scopes, &(is_binary(&1) and byte_size(&1) in 1..256)) and
        length(scopes) == length(Enum.uniq(scopes))

    if valid?, do: :ok, else: raise(ArgumentError, ":subscription_scopes must be unique strings")
  end

  defp validate_subscription_scopes!([]), do: :ok

  defp validate_subscription_scopes!(_),
    do: raise(ArgumentError, ":subscription_scopes must be a list of unique strings")

  defp validate_scope_list_option!(opts, key, validation_opts) do
    case Keyword.fetch(opts, key) do
      :error ->
        :ok

      {:ok, scopes} when is_list(scopes) ->
        allow_empty? = Keyword.fetch!(validation_opts, :allow_empty)

        valid? =
          (allow_empty? or scopes != []) and length(scopes) == length(Enum.uniq(scopes)) and
            Enum.all?(scopes, &(is_binary(&1) and byte_size(&1) in 1..256))

        unless valid?,
          do: raise(ArgumentError, ":#{key} must be a non-empty list of unique scopes")

      {:ok, _other} ->
        raise ArgumentError, ":#{key} must be a list of unique scopes"
    end
  end

  defp validate_context_builder!(nil), do: :ok

  defp validate_context_builder!(callback) do
    unless HostCallback.valid?(callback, 1),
      do: raise(ArgumentError, ":context_builder must be a supported one-argument callback")
  end

  defp validate_principal_binding!(opts) do
    case Keyword.get_values(opts, :principal_binding) do
      [] ->
        :ok

      [nil] ->
        :ok

      [callback] ->
        unless HostCallback.valid?(callback, 1),
          do: raise(ArgumentError, ":principal_binding must be a supported one-argument callback")

      _multiple ->
        raise ArgumentError, ":principal_binding must be configured at most once"
    end
  end

  defp validate_client_ip!(opts) do
    case Keyword.get_values(opts, :client_ip) do
      [] ->
        :ok

      [nil] ->
        :ok

      [callback] ->
        unless HostCallback.valid?(callback, 1),
          do: raise(ArgumentError, ":client_ip must be a supported one-argument callback")

      _multiple ->
        raise ArgumentError, ":client_ip must be configured at most once"
    end
  end

  defp validate_mount_authorizer!(opts) do
    case Keyword.get_values(opts, :authorize) do
      [] ->
        :ok

      [nil] ->
        :ok

      [callback] ->
        unless HostCallback.valid?(callback, 1),
          do: raise(ArgumentError, ":authorize must be a supported one-argument callback")

      _multiple ->
        raise ArgumentError, ":authorize must be configured at most once"
    end
  end

  defp initialize_authentication(opts, path) do
    case Keyword.get(opts, :auth, []) do
      nested when is_list(nested) ->
        auth_opts = normalize_auth_options(opts, path, nested)
        validate_auth_options!(auth_opts)
        {auth_opts, prepare_protect_resource(auth_opts), nil}

      resolver ->
        validate_auth_resolver!(resolver)
        validate_resolver_static_resource_options!(opts, path)
        {nil, nil, resolver}
    end
  end

  defp normalize_auth_options(opts, path, nested) do
    unless Keyword.keyword?(nested),
      do: raise(ArgumentError, ":auth must be a keyword list")

    validate_static_bearer_methods!(nested)

    top_keys = [
      :resource,
      :resource_audience,
      :base_url,
      :origin,
      :allow_http,
      :allow_dynamic_origin,
      :allowed_hosts,
      :scopes_supported
    ]

    Enum.each(top_keys, fn key ->
      if Keyword.has_key?(opts, key) and Keyword.has_key?(nested, key) and
           Keyword.get(opts, key) != Keyword.get(nested, key) do
        raise ArgumentError, "conflicting top-level and auth option: #{key}"
      end
    end)

    top = Keyword.take(opts, top_keys)

    [resource_path: path]
    |> Keyword.merge(nested)
    |> Keyword.merge(top)
    |> Keyword.put(:bearer_methods, [:header])
    |> Keyword.put_new(:principal, &__MODULE__.default_principal/2)
    |> put_default_allowed_hosts()
  end

  defp put_default_allowed_hosts(opts) do
    if opts[:allow_dynamic_origin] == true,
      do: Keyword.put_new(opts, :allowed_hosts, @default_dynamic_origin_hosts),
      else: opts
  end

  defp validate_static_bearer_methods!(options) do
    bearer_methods = Keyword.get_values(options, :bearer_methods)

    if bearer_methods != [] and
         not Enum.all?(bearer_methods, &resolver_header_bearer_methods?/1) do
      raise ArgumentError,
            ":auth bearer_methods must contain only :header so protected-resource metadata remains exact"
    end
  end

  defp validate_auth_options!(auth_opts) do
    validate_auth_assign_keys!(auth_opts)
    validate_scope_list_option!(auth_opts, :scopes_supported, allow_empty: false)
    validate_challenge_scopes!(auth_opts)
    validate_scope_hierarchy!(auth_opts)
    validate_resource_configuration!(auth_opts)
    validate_allowed_hosts!(auth_opts)

    if not pinned_resource?(auth_opts) do
      raise ArgumentError,
            "auth must pin :resource/:resource_audience or :base_url/:origin; " <>
              "set :allow_dynamic_origin only for explicitly local development"
    end

    if not usable_auth_configuration?(auth_opts) do
      raise ArgumentError,
            "auth must configure an executable Attesto verifier (config or issuer)"
    end

    :ok
  end

  # Scope checks build an `Attesto.Scope` catalog from this hierarchy and
  # treat a refused one as not granted, so a hierarchy core refuses, such as
  # one keyed by a wildcard grant form, would refuse every scoped request.
  # Building it here raises core's `ArgumentError` when the plug initializes.
  defp validate_scope_hierarchy!(auth_opts) do
    case Keyword.fetch(auth_opts, :scope_hierarchy) do
      :error ->
        :ok

      {:ok, hierarchy} ->
        _catalog = Attesto.Scope.new_catalog([], hierarchy: hierarchy)
        :ok
    end
  end

  defp validate_challenge_scopes!(auth_opts) do
    case Keyword.get(auth_opts, :challenge_scopes, []) do
      value when is_list(value) or is_function(value, 1) ->
        Attesto.Plug.OAuthError.validate_challenge_scopes!(auth_opts)

      _value ->
        raise ArgumentError,
              ":challenge_scopes must be a list of RFC 6749 scope tokens or a one-arity function"
    end
  end

  defp validate_allowed_hosts!(auth_opts) do
    case Keyword.fetch(auth_opts, :allowed_hosts) do
      :error ->
        :ok

      {:ok, hosts} ->
        if auth_opts[:allow_dynamic_origin] != true do
          raise ArgumentError,
                ":allowed_hosts applies only with allow_dynamic_origin: true; " <>
                  "a pinned origin never consults the request Host"
        end

        unless is_list(hosts) and hosts != [] and Enum.all?(hosts, &valid_allowed_host?/1) do
          raise ArgumentError,
                ":allowed_hosts must be a non-empty list of host or host:port strings"
        end

        :ok
    end
  end

  defp valid_allowed_host?(host) when is_binary(host) do
    byte_size(host) in 1..255 and String.valid?(host) and
      not String.contains?(host, [" ", "\t", "\r", "\n", "/", "\\", "@", "?", "#"])
  end

  defp valid_allowed_host?(_host), do: false

  defp validate_auth_assign_keys!(auth_opts) do
    configured =
      Enum.map(@resolver_assign_keys, fn {option, canonical_key} ->
        {option, canonical_key, Keyword.get(auth_opts, option, canonical_key)}
      end)

    configured_keys = Enum.map(configured, &elem(&1, 2))
    canonical_keys = Map.values(@resolver_assign_keys)

    valid? =
      Enum.all?(configured_keys, &valid_auth_assign_key?/1) and
        length(configured_keys) == length(Enum.uniq(configured_keys)) and
        Enum.all?(configured, fn {_option, canonical_key, configured_key} ->
          configured_key == canonical_key or configured_key not in canonical_keys
        end)

    unless valid? do
      raise ArgumentError,
            "auth assign keys must be distinct non-nil, non-boolean atoms and cannot reuse " <>
              "another package-owned key"
    end
  end

  defp valid_auth_assign_key?(key), do: is_atom(key) and key not in [nil, true, false]

  defp validate_auth_resolver!(resolver) when is_function(resolver, 0) do
    case Function.info(resolver, :type) do
      {:type, :external} -> :ok
      _ -> invalid_auth_resolver!()
    end
  end

  defp validate_auth_resolver!({module, function})
       when is_atom(module) and is_atom(function) do
    validate_portable_mfa!({module, function})
  end

  defp validate_auth_resolver!({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args) do
    validate_portable_mfa!({module, function, args})
  end

  defp validate_auth_resolver!(_resolver), do: invalid_auth_resolver!()

  defp invalid_auth_resolver! do
    raise ArgumentError,
          ":auth must be a keyword list or a zero-arity remote callback/MFA returning one"
  end

  defp validate_portable_mfa!(resolver) do
    if resolver |> Macro.escape() |> Macro.quoted_literal?() do
      :ok
    else
      raise ArgumentError,
            ":auth resolver MFA arguments must be portable compile-time literals"
    end
  rescue
    ArgumentError ->
      raise ArgumentError,
            ":auth resolver MFA arguments must be portable compile-time literals"
  end

  defp validate_resolver_static_resource_options!(opts, path) do
    top =
      [resource_path: path]
      |> Keyword.merge(
        Keyword.take(opts, [:resource, :resource_audience, :base_url, :origin, :allow_http])
      )

    validate_resource_configuration!(top)
  end

  defp resolve_authentication!(%{auth_resolver: nil} = state), do: put_scope_opts(state)

  defp resolve_authentication!(%{auth_resolver: resolver} = state) do
    nested = invoke_auth_resolver(resolver)
    validate_resolver_boundary_options!(nested, state.path)
    auth_opts = normalize_auth_options(state.auth_source_opts, state.path, nested)
    validate_auth_options!(auth_opts)

    %{
      state
      | auth_opts: auth_opts,
        auth_boundary: prepare_protect_resource(auth_opts)
    }
    |> put_scope_opts()
  end

  defp put_scope_opts(state),
    do: Map.put(state, :scope_opts, Keyword.merge(state.auth_opts || [], state.opts))

  defp invoke_auth_resolver(resolver) when is_function(resolver, 0), do: resolver.()

  defp invoke_auth_resolver({module, function})
       when is_atom(module) and is_atom(function),
       do: apply(module, function, [])

  defp invoke_auth_resolver({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: apply(module, function, args)

  defp validate_resolver_boundary_options!(options, path) do
    unless Keyword.keyword?(options),
      do: raise(ArgumentError, ":auth resolver must return a keyword list")

    Enum.each(@resolver_assign_keys, fn {key, expected} ->
      if Enum.any?(Keyword.get_values(options, key), &(&1 != expected)) do
        raise ArgumentError,
              ":auth resolver cannot override #{inspect(key)}; expected #{inspect(expected)}"
      end
    end)

    bearer_methods = Keyword.get_values(options, :bearer_methods)

    if bearer_methods != [] and
         not Enum.all?(bearer_methods, &resolver_header_bearer_methods?/1) do
      raise ArgumentError,
            ":auth resolver bearer_methods must contain only :header so protected-resource metadata remains exact"
    end

    if Enum.any?(Keyword.get_values(options, :resource_path), &(&1 != path)) do
      raise ArgumentError,
            ":auth resolver cannot override resource_path; expected #{inspect(path)}"
    end
  end

  defp resolver_header_bearer_methods?(methods) when is_list(methods) and methods != [],
    do: Enum.all?(methods, &(&1 in [:header, "header"]))

  defp resolver_header_bearer_methods?(_methods), do: false

  @doc "Authenticates and serves one HTTP request through the MCP boundary."
  @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
  @impl Plug
  def call(conn, state) do
    started = System.monotonic_time()
    Process.delete(:attesto_mcp_json_budget)

    Telemetry.execute(
      [:http_request, :start],
      %{system_time: System.system_time()},
      %{method: conn.method, transport: :http}
    )

    try do
      result =
        cond do
          conn.method == "GET" and metadata_path?(conn, state.path) ->
            state = resolve_authentication!(state)

            if forbidden_host?(conn, state),
              do: send_resp(conn, 403, "forbidden host"),
              else: metadata(conn, state)

          conn.request_path != state.path ->
            send_resp(conn, 404, "not found")

          true ->
            case resolve_server_state(state) do
              {:ok, state} ->
                if state.deferred_scope_policy_validation? do
                  ScopePolicy.validate_overlap!(
                    state.opts[:scope_map],
                    state.opts[:scope_policy]
                  )
                end

                cond do
                  request_headers_over_budget?(conn) ->
                    send_resp(conn, 431, "request headers too large")

                  conn.method not in ["POST", "GET", "DELETE"] ->
                    send_resp(conn, 405, "method not allowed")

                  true ->
                    state = resolve_authentication!(state)

                    cond do
                      forbidden_host?(conn, state) -> send_resp(conn, 403, "forbidden host")
                      invalid_origin?(conn, state) -> send_resp(conn, 403, "forbidden origin")
                      true -> protected(conn, state)
                    end
                end

              :unavailable ->
                send_resp(conn, 503, "service unavailable")
            end
        end

      Telemetry.execute([:http_request, :stop], %{duration: System.monotonic_time() - started}, %{
        method: conn.method,
        transport: :http,
        status: result.status
      })

      result
    rescue
      _error -> recover_http_failure(conn, started)
    catch
      _kind, _reason -> recover_http_failure(conn, started)
    after
      Process.delete(:attesto_mcp_json_budget)
    end
  end

  defp recover_http_failure(conn, started) do
    Telemetry.execute(
      [:http_request, :exception],
      %{duration: System.monotonic_time() - started},
      %{
        method: conn.method,
        transport: :http,
        status: 500,
        outcome: :exception
      }
    )

    if conn.state in [:sent, :chunked],
      do: conn,
      else: send_resp(conn, 500, "internal server error")
  end

  defp resolve_server_state(%{server: server} = state) do
    available? =
      case server do
        pid when is_pid(pid) -> Process.alive?(pid)
        name when is_atom(name) -> is_pid(Process.whereis(name))
        _ -> false
      end

    if available? do
      options = Server.options(server)
      merged_opts = Keyword.merge(options, state.opts)
      validate_transport_limits!(merged_opts)
      Process.put(:attesto_mcp_json_budget, merged_opts[:max_json_bytes])
      {:ok, %{state | opts: merged_opts}}
    else
      :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _kind, _reason -> :unavailable
  end

  defp protected(conn, state) do
    # Authenticate every protected leg before reading a POST body. POST scope
    # requirements still depend on the decoded MCP method/filter and are
    # enforced later by process_post/3 without repeating authentication.
    case reserve_auth_check(conn, state) do
      {:ok, prechecked_conn, reservation_key} ->
        case authenticate_with_span(prechecked_conn, state) do
          {:ok, authenticated_conn} ->
            :ok = Server.refund_rate(state.server, reservation_key, :auth_checks)

            case authorize_mount(authenticated_conn, state) do
              {:ok, authorized_conn} ->
                protocol(authorized_conn, state)

              {:error, %Error{} = error} ->
                error_response(authenticated_conn, nil, error, state.auth_opts)

              :denied ->
                mount_forbidden(authenticated_conn)
            end

          {:halt, auth_conn} ->
            auth_refusal(state, :invalid_credentials, AuthRefusal.metadata(auth_conn))
            record_auth_failure(prechecked_conn, auth_conn, state, reservation_key)

          {:error, %Error{} = error} ->
            :ok = Server.refund_rate(state.server, reservation_key, :auth_checks)
            error_response(prechecked_conn, nil, error, state.auth_opts)
        end

      :rate_limited ->
        auth_rate_limited(conn)
    end
  end

  defp unauthorized(conn, state) do
    body =
      case conn.assigns[:attesto_mcp_oauth_error] do
        error when is_map(error) -> error
        _ -> %{"error" => "invalid_token", "error_description" => "authentication required"}
      end

    conn
    |> maybe_put_unauthorized_challenge(state)
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("vary", "authorization")
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(body))
  rescue
    _ -> send_resp(conn, 401, Jason.encode!(%{"error" => "invalid_token"}))
  end

  defp maybe_put_unauthorized_challenge(conn, state) do
    challenges = get_resp_header(conn, "www-authenticate")

    if not Keyword.has_key?(state.auth_opts, :www_authenticate) and
         (anonymous_authentication?(conn, state.auth_opts) or challenges == []) do
      metadata = {"resource_metadata", metadata_url(conn, state.auth_opts)}
      scope = unauthorized_challenge_scope(conn, state, challenges)
      {scheme, algorithm_params} = authentication_challenge_policy(state)

      put_resp_header(
        conn,
        "www-authenticate",
        Attesto.Plug.OAuthError.format_challenge(scheme, [metadata | scope] ++ algorithm_params)
      )
    else
      conn
    end
  end

  defp unauthorized_challenge_scope(conn, state, challenges) do
    if AuthOutcome.refusal(conn) == :verifier_failure or challenges == [] do
      fallback_challenge_scope(conn, state)
    else
      anonymous_challenge_scope(challenges)
    end
  end

  # The authentication boundary has already resolved and validated the scope.
  # Preserve its scope auth-param while replacing the anonymous challenge.
  defp anonymous_challenge_scope([challenge]) do
    case WWWAuthenticate.param(challenge, "scope") do
      {:ok, scopes} when scopes != "" -> [{"scope", scopes}]
      _other -> []
    end
  end

  defp anonymous_challenge_scope(_challenges), do: []

  # A verifier failure can come from a host scope callback. The static list
  # and server method hint can still be rendered without retrying that callback.
  defp fallback_challenge_scope(conn, state) do
    method_hint = &__MODULE__.method_challenge_scopes/1

    case state.auth_opts[:challenge_scopes] do
      ^method_hint -> conn |> put_challenge_policy(state) |> method_challenge_scopes()
      scopes when is_list(scopes) -> scopes
      _callback_or_default -> []
    end
    |> case do
      [] -> []
      scopes -> [{"scope", Enum.join(scopes, " ")}]
    end
  end

  defp put_authenticate_challenge(conn, challenge) do
    case get_resp_header(conn, "www-authenticate") do
      [] -> put_resp_header(conn, "www-authenticate", challenge)
      [_ | _] -> conn
    end
  end

  defp put_challenge_policy(conn, state) do
    opts = Keyword.take(state.scope_opts, [:scope_map, :default_scopes, :subscription_scopes])
    put_private(conn, @challenge_policy_private, {opts, state.opts[:scope_policy]})
  end

  @doc """
  Returns the configured method scopes for a built-in 401 challenge.

  Opt in with `auth: [challenge_scopes: &AttestoMCP.Server.Plug.method_challenge_scopes/1]`.
  A recognized MCP 2026-07-28 `Mcp-Method` selects that method's scopes.
  Legacy requests and requests without a valid method selection use the
  `initialize` scopes. Definition-scoped methods and connections without
  the server's challenge policy return `[]`.

  Clients that request exactly the challenge's scope get the method's minimum.
  When a server filters listings by scope, those clients cannot see hidden
  tools and receive no `403 insufficient_scope` for them to trigger step-up
  authorization.
  """
  @spec method_challenge_scopes(Plug.Conn.t()) :: [String.t()]
  def method_challenge_scopes(%{private: %{@challenge_policy_private => {opts, policy}}} = conn) do
    scopes =
      with {:ok, @modern} <- required_header(conn, "mcp-protocol-version"),
           {:ok, method} <- required_header(conn, "mcp-method"),
           true <- ScopeMap.supported_method?(method) do
        operation_challenge_scopes(method, opts, policy)
      else
        _ -> required_scopes_for(%{method: "initialize", params: %{}}, opts)
      end

    if Attesto.Scope.valid_list?(scopes), do: scopes, else: []
  end

  def method_challenge_scopes(_conn), do: []

  # A definition-scoped policy sets scopes per tool or resource. They are not
  # looked up for a challenge: the request is unauthenticated, and the answer
  # would tell the caller whether a definition with that name exists. The 403
  # after authentication names them.
  defp operation_challenge_scopes(method, opts, policy) do
    request = %{method: method, params: %{}}

    case ScopePolicy.mode(request, policy) do
      nil -> required_scopes_for(request, opts)
      _definition_scoped -> []
    end
  end

  defp anonymous_authentication?(conn, auth_opts) do
    get_req_header(conn, "authorization") == [] and
      get_req_header(conn, "dpop") == [] and
      not Keyword.has_key?(auth_opts, :credential_from_conn) and
      not body_credential?(conn, auth_opts)
  end

  defp body_credential?(conn, auth_opts) do
    body_enabled? =
      auth_opts
      |> Keyword.get(:bearer_methods, [:header])
      |> List.wrap()
      |> Enum.any?(&(&1 in [:body, "body"]))

    body_enabled? and
      match?(%{"access_token" => token} when is_binary(token) and token != "", conn.body_params)
  end

  defp protocol(conn, state) do
    case conn.method do
      "POST" ->
        post(conn, state)

      "GET" ->
        if not legacy_get_request?(conn) do
          send_resp(conn, 405, "method not allowed")
        else
          case rate_limit_transport(conn, state, :calls) do
            :ok -> legacy_get(conn, state)
            {:error, error} -> error_response(conn, nil, error, state.auth_opts)
          end
        end

      "DELETE" ->
        if not legacy_delete_request?(conn) do
          send_resp(conn, 405, "method not allowed")
        else
          case rate_limit_transport(conn, state, :calls) do
            :ok -> legacy_delete(conn, state)
            {:error, error} -> error_response(conn, nil, error, state.auth_opts)
          end
        end
    end
  end

  defp post(conn, state) do
    post_body(conn, state)
  end

  defp auth_failure_response(conn, auth_conn, state) do
    cond do
      auth_conn.status == 403 -> auth_conn
      auth_conn.status == 503 and auth_conn.state == :sent -> auth_conn
      auth_conn.status == 503 -> Attesto.Plug.OAuthError.temporarily_unavailable(auth_conn)
      auth_conn.status == 401 and auth_conn.state == :sent -> auth_conn
      auth_conn.status == 401 -> unauthorized(auth_conn, state)
      true -> unauthorized(conn, state)
    end
  end

  defp post_body(conn, state) do
    case validate_content_type(conn) do
      :ok ->
        with {:ok, body, conn} <-
               read_body_bounded(conn, transport_limit(state, :max_body_bytes)) do
          case JSONRPC.decode(body, max_bytes: transport_limit(state, :max_message_bytes)) do
            {:ok, request} ->
              case process_post(conn, state, request) do
                {:error, %Error{} = error} ->
                  error_response(conn, Map.get(request, :id), error, state.auth_opts)

                {:scope_error, scope_conn, %Error{} = error} ->
                  error_response(scope_conn, Map.get(request, :id), error, state.auth_opts)

                {:auth_halt, auth_conn} ->
                  auth_failure_response(conn, auth_conn, state)

                :forbidden ->
                  mount_forbidden(conn)

                result ->
                  result
              end

            {:error, %Error{} = error} ->
              error_response(
                conn,
                JSONRPC.recover_id(body, max_bytes: transport_limit(state, :max_message_bytes)),
                error,
                state.auth_opts
              )
          end
        else
          {:error, %Error{} = error} -> error_response(conn, nil, error, [])
        end

      {:error, %Error{} = error} ->
        error_response(conn, nil, error, state.auth_opts)
    end
  end

  defp process_post(conn, state, request) do
    with era <- era_for(request, conn),
         result <-
           require_scopes(
             conn,
             state,
             http_required_scopes_for(state, request)
           ),
         {:ok, conn} <- result,
         :ok <- reject_client_response(request, era),
         :ok <- accept_header(conn),
         :ok <- rate_limit_request(conn, state, request),
         :ok <- validate_modern_headers(conn, request, era, state),
         {:ok, conn} <- validate_legacy_session(request, conn, state, era),
         {:ok, conn, session_id} <- maybe_initialize_session(conn, request, state, era),
         {:ok, session_context} <-
           session_context_for_post(state, session_id, conn, request, era),
         {:ok, base_context} <- handler_context(conn, state),
         context =
           base_context
           |> Map.put(:session_id, session_id)
           |> Map.put(:scope_map, dispatch_scope_map(state, request))
           |> Map.put(:default_scopes, state.opts[:default_scopes])
           |> put_scope_hierarchy(state.auth_opts)
           |> Map.put(:http_scope_policy_resolved, true)
           |> Map.put(
             :definition_scope_policy,
             ScopePolicy.definition_mode?(scope_policy_for(request, state))
           )
           |> Map.merge(session_context)
           |> put_http_client_capabilities(request, era)
           |> maybe_subscription_authorizer(request, conn, state)
           |> Map.put(:owner, request_owner(era, session_id)),
         definition_authorizer = definition_scope_authorizer(conn, state, request),
         :ok <-
           maybe_validate_declared_headers(
             era,
             conn,
             request,
             state,
             context,
             definition_authorizer
           ) do
      cond do
        request.kind == :request and
          request.method in ["subscriptions/listen", "events/stream"] and
            not subscription_reauthorization_available?(state) ->
          error_response(
            conn,
            Map.get(request, :id),
            Error.internal(%{"reason" => "subscription_reauthorization_unavailable"}),
            state.auth_opts
          )

        request.kind == :request and request.method == "events/stream" and era == @modern ->
          dispatch_event_stream(conn, state, request, context, definition_authorizer)

        request.kind == :response and era == @legacy ->
          dispatch_legacy_response(conn, state, request, session_id)

        request.kind == :notification ->
          dispatch_notification(
            state.server,
            request,
            context,
            era,
            conn,
            session_id,
            definition_authorizer
          )

        true ->
          dispatch_response(
            conn,
            state,
            request,
            context,
            era,
            streaming_request?(request, state),
            session_id,
            definition_authorizer
          )
      end
    else
      {:scope_halt, scope_conn, scopes} ->
        {:scope_error, scope_conn, Error.insufficient_scope(scopes)}

      {:halt, auth_conn} ->
        {:auth_halt, auth_conn}

      :forbidden ->
        auth_refusal(state, :mount_policy)
        :forbidden

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  # Definition policies replace only the package-level HTTP gate for the
  # selected method. The core still receives the remaining configured scope
  # map, while its method-level authorization sees no synthetic policy atom.
  defp http_required_scopes_for(state, request) do
    if ScopePolicy.definition_mode?(scope_policy_for(request, state)),
      do: [],
      else: required_scopes_for(request, state.scope_opts, state.server)
  end

  # A listen stream always keeps the method scope. An event stream follows the
  # scope policy, because each run authorizes its event type as well.
  defp stream_required_scopes(state, %{method: "events/stream"} = request),
    do: http_required_scopes_for(state, request)

  defp stream_required_scopes(state, request), do: required_scopes_for(request, state.scope_opts)

  # An extension method's scopes come from its registration.
  defp required_scopes_for(%{kind: :request, method: method} = request, opts, server) do
    if ScopeMap.supported_method?(method) do
      required_scopes_for(request, opts)
    else
      case Server.extension_method_scopes(server, method) do
        [] -> required_scopes_for(request, opts)
        scopes -> scopes
      end
    end
  end

  defp required_scopes_for(request, opts, _server), do: required_scopes_for(request, opts)

  defp put_scope_hierarchy(context, auth_opts) do
    case Keyword.fetch(auth_opts, :scope_hierarchy) do
      {:ok, hierarchy} -> Map.put(context, :scope_hierarchy, hierarchy)
      :error -> context
    end
  end

  defp dispatch_scope_map(state, request) do
    scope_map = state.opts[:scope_map] || %{}

    if ScopePolicy.definition_mode?(scope_policy_for(request, state)) do
      Map.delete(scope_map, request.method)
    else
      case http_required_scopes_for(state, request) do
        scopes when is_list(scopes) and scopes != [] ->
          Map.put(scope_map, request.method, scopes)

        _ ->
          scope_map
      end
    end
  end

  defp scope_policy_for(request, state),
    do: ScopePolicy.mode(request, state.opts[:scope_policy])

  defp definition_scope_authorizer(conn, state, request) do
    if ScopePolicy.definition_mode?(scope_policy_for(request, state)) do
      fn required_scopes ->
        try do
          checked =
            AttestoMCP.Plug.ProtectResource.authorize(
              conn,
              state.auth_boundary,
              List.wrap(required_scopes)
            )

          if checked.halted, do: :denied, else: :ok
        rescue
          _ -> :denied
        catch
          _, _ -> :denied
        end
      end
    end
  end

  # The span covers credential verification, assign canonicalization, and the
  # principal binding. Mount policy and route scopes report through their own
  # events. `protect_resource/3` never raises, so the span's exception path is
  # reserved for a failure in this boundary itself.
  defp authenticate_with_span(conn, state) do
    Telemetry.span(
      [:auth, :authenticate],
      telemetry_options(state, %{transport: :http}),
      fn ->
        result = protect_resource(conn, state, :authenticate_only)
        {result, AuthOutcome.metadata(result)}
      end,
      exception_reporter: state.opts[:exception_reporter]
    )
  end

  defp protect_resource(conn, state, _scopes) do
    conn =
      conn
      |> clear_auth_assigns(state.auth_opts)
      |> put_private(@handler_context_private_key, nil)
      |> put_challenge_policy(state)

    try do
      {checked, captured} =
        AuthRefusal.capture(fn ->
          AttestoMCP.Plug.ProtectResource.authenticate(conn, state.auth_boundary)
        end)

      if checked.halted do
        {:halt, AuthRefusal.attach(checked, conn, state.auth_opts, captured)}
      else
        checked
        |> canonicalize_auth_assigns(state.auth_opts)
        |> resolve_principal_binding(state)
      end
    rescue
      _error ->
        auth_policy_failure(state, :verifier, :exception)
        {:halt, conn |> auth_halt(401) |> AuthOutcome.mark(:verifier_failure)}
    catch
      kind, _reason ->
        auth_policy_failure(state, :verifier, kind)
        {:halt, conn |> auth_halt(401) |> AuthOutcome.mark(:verifier_failure)}
    end
  end

  # Authentication owns both the configured assign keys and the package's
  # canonical aliases. Clear any upstream values before verification so an
  # optional nil principal cannot inherit an attacker-controlled assign.
  defp clear_auth_assigns(conn, auth_opts) do
    configured_keys =
      Enum.map(@resolver_assign_keys, fn {option, canonical_key} ->
        Keyword.get(auth_opts, option, canonical_key)
      end)

    auth_keys =
      Enum.uniq([
        @principal_binding_assign_key | Map.values(@resolver_assign_keys) ++ configured_keys
      ])

    %{conn | assigns: Map.drop(conn.assigns, auth_keys)}
  end

  # Static auth configuration may retain host-selected assign keys. Keep those
  # assigns intact while copying verified values to the package-owned keys used
  # for dispatch, ownership, rate limiting, and subscription reauthorization.
  # Resolver-backed auth already requires the canonical keys.
  defp canonicalize_auth_assigns(conn, auth_opts) do
    authenticated_assigns = conn.assigns

    Enum.reduce(@resolver_assign_keys, conn, fn {option, canonical_key}, conn ->
      configured_key = Keyword.get(auth_opts, option, canonical_key)

      cond do
        configured_key == canonical_key ->
          conn

        Map.has_key?(authenticated_assigns, configured_key) ->
          assign(conn, canonical_key, Map.fetch!(authenticated_assigns, configured_key))

        true ->
          %{conn | assigns: Map.delete(conn.assigns, canonical_key)}
      end
    end)
  end

  defp resolve_principal_binding(conn, state) do
    with {:ok, binding} <- resolve_binding(principal(conn), state) do
      {:ok, assign(conn, @principal_binding_assign_key, binding)}
    end
  end

  defp resolve_binding(principal, state) do
    case state.opts[:principal_binding] do
      nil ->
        {:ok, principal}

      callback ->
        try do
          binding = HostCallback.invoke(callback, [principal])

          case {binding, Session.validate_binding(binding)} do
            {nil, _validation} ->
              principal_binding_failure(state, :invalid_return)

            {_binding, :ok} ->
              {:ok, binding}

            {_binding, {:error, reason}} ->
              principal_binding_failure(state, reason)
          end
        catch
          kind, reason ->
            Telemetry.report_exception(
              state.opts[:exception_reporter],
              :principal_binding,
              kind,
              reason,
              __STACKTRACE__,
              telemetry_options(state, %{transport: :http})
            )

            principal_binding_failure(state, :exception)
        end
    end
  end

  defp principal_binding_failure(state, outcome) do
    Telemetry.execute(
      [:principal_binding, :exception],
      %{count: 1},
      telemetry_options(state, %{transport: :http, outcome: outcome})
    )

    {:error, Error.internal(%{"reason" => "principal_binding_failure"})}
  end

  # The initial ProtectResource call authenticates before reading the body.
  # Route-aware scopes are then checked with Attesto's native RequireScopes
  # plug, avoiding a second DPoP proof verification/replay decision.
  defp require_scopes(conn, state, scopes) do
    checked =
      AttestoMCP.Plug.ProtectResource.authorize(
        conn,
        state.auth_boundary,
        List.wrap(scopes)
      )

    if checked.halted do
      if checked.status == 403 do
        auth_refusal(
          state,
          :insufficient_scope,
          AuthRefusal.insufficient_scope(conn, state.auth_opts)
        )
      else
        auth_refusal(state, :invalid_credentials)
      end

      {:scope_halt, checked, List.wrap(scopes)}
    else
      {:ok, checked}
    end
  rescue
    _ ->
      auth_refusal(state, :invalid_credentials)
      {:halt, auth_halt(conn, 401)}
  end

  defp prepare_protect_resource(auth_opts) do
    endpoint_path = auth_opts[:resource_path] || "/mcp"
    explicit_resource = auth_opts[:resource]
    explicit_audience = auth_opts[:resource_audience]

    canonical_resource =
      cond do
        absolute_resource?(explicit_audience) -> explicit_audience
        absolute_resource?(explicit_resource) -> explicit_resource
        true -> nil
      end

    audience =
      cond do
        absolute_resource?(explicit_audience) -> explicit_audience
        Keyword.has_key?(auth_opts, :trusted_audiences) -> nil
        absolute_resource?(explicit_resource) -> explicit_resource
        absolute_origin?(auth_opts[:base_url] || auth_opts[:origin]) -> :resource
        auth_opts[:allow_dynamic_origin] == true -> :resource
        true -> nil
      end

    auth_opts
    |> maybe_configure_dynamic_origin()
    |> maybe_pin_resource_origin(canonical_resource)
    |> maybe_apply_post_quantum_signatures_opt()
    |> Keyword.delete(:scopes)
    |> Keyword.delete(:allow_dynamic_origin)
    |> Keyword.delete(:allowed_hosts)
    |> Keyword.delete(:resource)
    |> Keyword.delete(:resource_audience)
    |> Keyword.put(:resource_path, endpoint_path)
    |> maybe_put_public_audience(audience)
    |> Keyword.put_new(:challenge_scopes, [])
    |> Keyword.put(:send_error, &__MODULE__.attesto_send_error/3)
    |> AuthRefusal.wrap_boundary_options(auth_opts)
    |> AttestoMCP.Plug.ProtectResource.prepare()
  end

  defp maybe_apply_post_quantum_signatures_opt(opts) do
    if Code.ensure_loaded?(AttestoMCP.Plug.Authenticate) and
         function_exported?(AttestoMCP.Plug.Authenticate, :resolve_post_quantum_config, 2) do
      opts
    else
      apply_post_quantum_signatures_opt(opts)
    end
  end

  defp apply_post_quantum_signatures_opt(opts) do
    case Keyword.fetch(opts, :post_quantum_signatures) do
      :error ->
        opts

      {:ok, enabled} when is_boolean(enabled) ->
        opts
        |> Keyword.delete(:post_quantum_signatures)
        |> wrap_config_post_quantum!(enabled)

      {:ok, invalid} ->
        raise ArgumentError,
              "AttestoMCP.Server.Plug :post_quantum_signatures must be a boolean; got #{inspect(invalid)}"
    end
  end

  defp wrap_config_post_quantum!(opts, enabled) do
    case Keyword.fetch(opts, :config) do
      {:ok, source} ->
        Keyword.put(opts, :config, wrap_config_source!(source, enabled))

      :error ->
        raise ArgumentError, "AttestoMCP.Server.Plug :post_quantum_signatures requires :config"
    end
  end

  defp wrap_config_source!(%Attesto.Config{} = config, enabled),
    do: %{config | post_quantum_signatures: enabled}

  defp wrap_config_source!(source, enabled) when is_function(source, 0),
    do: {__MODULE__, :resolve_post_quantum_config, [source, enabled]}

  defp wrap_config_source!({module, fun} = source, enabled)
       when is_atom(module) and is_atom(fun),
       do: {__MODULE__, :resolve_post_quantum_config, [source, enabled]}

  defp wrap_config_source!({module, fun, args} = source, enabled)
       when is_atom(module) and is_atom(fun) and is_list(args),
       do: {__MODULE__, :resolve_post_quantum_config, [source, enabled]}

  defp wrap_config_source!(other, _enabled) do
    raise ArgumentError,
          "AttestoMCP.Server.Plug :post_quantum_signatures requires :config to be an %Attesto.Config{}, " <>
            "zero-arity function, or MFA tuple; got #{inspect(other)}"
  end

  @doc false
  @spec resolve_post_quantum_config(term(), boolean()) :: Attesto.Config.t()
  def resolve_post_quantum_config(source, enabled) when is_boolean(enabled) do
    resolved =
      case source do
        fun when is_function(fun, 0) -> fun.()
        {module, fun} -> apply(module, fun, [])
        {module, fun, args} -> apply(module, fun, args)
      end

    case resolved do
      %Attesto.Config{} = config ->
        %{config | post_quantum_signatures: enabled}

      other ->
        raise ArgumentError,
              "AttestoMCP.Server.Plug :post_quantum_signatures requires :config to resolve to an " <>
                "%Attesto.Config{}; got #{inspect(other)}"
    end
  end

  # Preserve the package's explicitly local legacy mode while translating it
  # to AttestoMCP's pinned-origin contract. The callback is escape-safe and
  # resolves the request origin only after the host opted into this mode.
  defp maybe_configure_dynamic_origin(opts) do
    if opts[:allow_dynamic_origin] == true and not Keyword.has_key?(opts, :base_url) and
         not Keyword.has_key?(opts, :origin) do
      opts
      |> Keyword.put(:base_url, {AttestoMCP.Metadata, :resolve_origin, [[]]})
      |> Keyword.put(:allow_http, true)
    else
      opts
    end
  end

  defp maybe_pin_resource_origin(opts, resource) when is_binary(resource) do
    if absolute_origin?(opts[:base_url] || opts[:origin]) do
      opts
    else
      Keyword.put(opts, :base_url, canonical_origin(resource))
    end
  end

  defp maybe_pin_resource_origin(opts, _resource), do: opts

  defp maybe_put_public_audience(opts, nil), do: opts

  defp maybe_put_public_audience(opts, audience),
    do: Keyword.put(opts, :resource_audience, audience)

  defp auth_halt(conn, status) do
    conn
    |> put_status(status)
    |> halt()
  end

  @doc false
  @spec attesto_send_error(Plug.Conn.t(), integer(), term()) :: Plug.Conn.t()
  def attesto_send_error(conn, status, body) do
    conn
    |> assign(:attesto_mcp_oauth_error, body)
    |> put_status(status)
    |> halt()
  end

  defp auth_refusal(state, category, diagnostics \\ %{}) when is_map(diagnostics) do
    metadata =
      diagnostics
      |> Map.take([:reason, :client_id, :token_age_seconds])
      |> Map.merge(%{category: category, transport: :http})
      |> then(&telemetry_options(state, &1))

    Telemetry.execute([:auth, :refusal], %{count: 1}, metadata)
  end

  defp auth_policy_failure(state, category, error) do
    Telemetry.execute(
      [:auth, :policy_failure],
      %{count: 1},
      telemetry_options(state, %{category: category, error: error})
    )
  end

  defp rate_limit_request(conn, state, request) do
    method = Map.get(request, :method)

    category =
      cond do
        method in ["completion/complete"] ->
          :completion

        method in [
          "subscriptions/listen",
          "events/stream",
          "events/subscribe",
          "events/unsubscribe"
        ] ->
          :subscriptions

        true ->
          :calls
      end

    rate_limit_transport(conn, state, category)
  end

  defp rate_limit_transport(conn, state, category) do
    try do
      case client_ip(conn, state) do
        {:ok, ip} ->
          key = {:principal, principal_binding(conn), ip}

          case Server.allow_rate(state.server, key, category) do
            :ok -> :ok
            {:error, :rate_limited} -> {:error, Error.rate_limited()}
          end

        :error ->
          {:error, Error.rate_limited()}
      end
    rescue
      _ -> {:error, Error.rate_limited()}
    catch
      _, _ -> {:error, Error.rate_limited()}
    end
  end

  defp auth_rate_limited(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("vary", "authorization")
    |> put_resp_content_type("application/json")
    |> send_resp(429, Jason.encode!(%{"error" => "rate_limited"}))
  end

  # A request that presents no credential is answered with the challenge
  # without verifying anything, and MCP clients send one to discover the
  # authorization server. It does not consume authentication-failure
  # capacity, which every client behind the same address shares and which
  # is checked before a valid token is verified.
  defp record_auth_failure(conn, auth_conn, state, reservation_key) do
    :ok = Server.refund_rate(state.server, reservation_key, :auth_checks)

    if anonymous_authentication?(conn, state.auth_opts) do
      auth_failure_response(conn, auth_conn, state)
    else
      case Server.allow_rate(state.server, reservation_key, :auth_failures) do
        :ok ->
          auth_failure_response(conn, auth_conn, state)

        {:error, :rate_limited} ->
          cond do
            conn.state in [:sent, :chunked] -> conn
            auth_conn.state in [:sent, :chunked] -> auth_conn
            true -> auth_rate_limited(conn)
          end
      end
    end
  rescue
    _ -> auth_rate_limited(conn)
  catch
    _, _ -> auth_rate_limited(conn)
  end

  defp reserve_auth_check(conn, state) do
    case client_ip(conn, state) do
      {:ok, ip} ->
        key = {:ip, ip}

        with :ok <- Server.rate_available?(state.server, key, :auth_failures),
             :ok <- Server.allow_rate(state.server, key, :auth_checks) do
          {:ok, assign(conn, :attesto_mcp_client_ip, ip), key}
        else
          {:error, :rate_limited} -> :rate_limited
        end

      :error ->
        :rate_limited
    end
  rescue
    _ -> :rate_limited
  catch
    _, _ -> :rate_limited
  end

  defp client_ip(conn, state) do
    case Map.fetch(conn.assigns, :attesto_mcp_client_ip) do
      {:ok, ip} ->
        {:ok, ip}

      :error ->
        resolve_client_ip(conn, state)
    end
  end

  defp resolve_client_ip(conn, state) do
    case state.opts[:client_ip] do
      nil ->
        # Preserve the pre-option behavior exactly. Bandit can expose a
        # non-IP peer term for local or otherwise unusual transports.
        {:ok, conn.remote_ip}

      callback ->
        try do
          ip = HostCallback.invoke(callback, [conn])

          if canonical_ip?(ip),
            do: {:ok, ip},
            else: client_ip_failure(state, :invalid_return)
        catch
          kind, reason ->
            Telemetry.report_exception(
              state.opts[:exception_reporter],
              :client_ip,
              kind,
              reason,
              __STACKTRACE__,
              telemetry_options(state, %{transport: :http})
            )

            client_ip_failure(state, :exception)
        end
    end
  end

  defp client_ip_failure(state, outcome) do
    Telemetry.execute(
      [:client_ip, :exception],
      %{count: 1},
      telemetry_options(state, %{transport: :http, outcome: outcome})
    )

    :error
  end

  defp canonical_ip?(ip) do
    :inet.is_ip_address(ip)
  end

  defp dispatch_notification(
         conn_server,
         request,
         context,
         era,
         conn,
         session_id,
         definition_authorizer
       ) do
    _ =
      AttestoMCP.Server.dispatch(conn_server, request, context,
        version: dispatch_version(era, request, context),
        transport: :http,
        owner: context[:owner],
        definition_authorizer: definition_authorizer
      )

    mark_result =
      if era == @legacy and request.method == "notifications/initialized" and session_id,
        do: AttestoMCP.Server.mark_initialized(conn_server, session_id),
        else: :ok

    case mark_result do
      :ok -> send_resp(conn, 202, "")
      {:error, :session_store_unavailable} -> send_resp(conn, 503, "service unavailable")
      {:error, _reason} -> send_resp(conn, 503, "service unavailable")
      _ -> send_resp(conn, 503, "service unavailable")
    end
  end

  defp session_context(nil, _conn), do: {:ok, %{}}

  defp session_context(_session_id, conn) do
    case conn.private[@legacy_session_private] do
      %Session{} = session ->
        {:ok,
         %{
           client_capabilities: session.client_capabilities,
           protocol_version: session.version,
           logging_level: session.logging_level
         }}

      _ ->
        {:error, Error.invalid_request(%{"reason" => "legacy_session_unavailable"})}
    end
  rescue
    _ -> {:error, Error.internal(%{"reason" => "legacy_session_lookup_failed"})}
  catch
    _, _ -> {:error, Error.internal(%{"reason" => "legacy_session_lookup_failed"})}
  end

  defp session_context_for_post(state, session_id, conn, request, era) do
    case session_context(session_id, conn) do
      {:ok, _context} = result ->
        result

      {:error, _error} = result ->
        if era == @legacy and request.kind == :request and request.method == "initialize" and
             is_binary(session_id) do
          _ = AttestoMCP.Server.delete_session(state.server, session_id)
        end

        result
    end
  end

  defp dispatch_version(@modern, _request, _context), do: @modern
  defp dispatch_version(@legacy, %{method: "initialize"}, _context), do: @legacy

  defp dispatch_version(@legacy, %{method: "ping"}, context)
       when not is_map_key(context, :protocol_version),
       do: @legacy

  defp dispatch_version(@legacy, _request, context), do: context[:protocol_version]

  defp dispatch_legacy_response(conn, state, request, session_id) do
    case AttestoMCP.Server.deliver_client_response(
           state.server,
           session_id,
           session_binding(conn),
           tenant(conn),
           request
         ) do
      :ok ->
        send_resp(conn, 202, "")

      {:error, {:client_error, _error}} ->
        send_resp(conn, 202, "")

      {:error, :invalid_response} ->
        error_response(
          conn,
          Map.get(request, :id),
          Error.invalid_request(%{"reason" => "invalid_client_response"}),
          state.auth_opts
        )

      {:error, :not_found} ->
        error_response(
          conn,
          Map.get(request, :id),
          Error.invalid_request(%{"reason" => "unsolicited_response"}),
          state.auth_opts
        )

      {:error, :session_store_unavailable} ->
        error_response(
          conn,
          Map.get(request, :id),
          Error.session_store_unavailable(),
          state.auth_opts
        )
    end
  end

  defp dispatch_response(
         conn,
         state,
         request,
         context,
         era,
         stream?,
         session_id,
         definition_authorizer
       ) do
    owner = request_owner(era, session_id)

    if stream? do
      if request.method == "subscriptions/listen" and era == @modern do
        conn = open_event_stream(conn)
        dispatch_subscription_stream(conn, state, request, context, era, session_id)
      else
        # 2026-07-28 gives some errors an HTTP status, such as 400 for a
        # client capability the request needs and did not declare (basic,
        # "Per-request protocol fields"), and a handler can raise that one
        # after it has started. A modern stream therefore opens at its first
        # message or keepalive, and an error that comes before either is
        # answered as JSON with the status it has without streaming.
        Process.put(
          :attesto_mcp_http_stream_conn,
          if(era == @modern, do: {:pending, conn}, else: open_event_stream(conn))
        )

        on_event = fn
          :keepalive -> stream_chunk(": keepalive\n\n")
          event -> stream_chunk(sse_event(event))
        end

        case AttestoMCP.Server.dispatch(state.server, request, context,
               version: dispatch_version(era, request, context),
               transport: :http,
               owner: owner,
               on_event: on_event,
               keepalive_ms: state.opts[:stream_keepalive_ms],
               definition_authorizer: definition_authorizer
             ) do
          {_id, response} ->
            conn = stream_response(response, era)
            maybe_touch(state.server, session_id)
            Process.delete(:attesto_mcp_http_stream_conn)
            conn

          _ ->
            conn = opened_stream()
            Process.delete(:attesto_mcp_http_stream_conn)
            conn
        end
      end
    else
      case AttestoMCP.Server.dispatch(state.server, request, context,
             version: dispatch_version(era, request, context),
             transport: :http,
             owner: owner,
             definition_authorizer: definition_authorizer
           ) do
        {_id, response} ->
          case maybe_set_session_version(state.server, session_id, request, response, era) do
            {:error, :session_store_unavailable} ->
              error_response(
                conn,
                Map.get(request, :id),
                Error.session_store_unavailable(),
                state.auth_opts
              )

            _ ->
              status =
                if Map.has_key?(response, "error"), do: error_status(response, era), else: 200

              if era == @legacy and request.method == "initialize" and
                   Map.has_key?(response, "error"),
                 do: AttestoMCP.Server.delete_session(state.server, session_id)

              conn =
                if not is_nil(session_id) and
                     not (era == @legacy and request.method == "initialize" and
                            Map.has_key?(response, "error")),
                   do: put_resp_header(conn, "mcp-session-id", session_id),
                   else: conn

              send_json(conn, status, response)
          end

        :notification ->
          send_resp(conn, 202, "")
      end
    end
  end

  defp dispatch_subscription_stream(conn, state, request, context, era, session_id) do
    request_ref = make_ref()
    parent = self()

    # `subscription_timeout` is the stream's whole lifetime, counted from here.
    deadline =
      System.monotonic_time(:millisecond) + (state.opts[:subscription_timeout] || 300_000)

    Telemetry.execute([:stream, :open], %{count: 1}, %{transport: :http, method: request.method})

    on_event = fn event -> send(parent, {:mcp_subscription_pre_ack, request_ref, event}) end

    result =
      AttestoMCP.Server.dispatch(state.server, request, context,
        version: dispatch_version(era, request, context),
        transport: :http,
        owner: self(),
        on_event: on_event,
        request_ref: request_ref
      )

    case result do
      {_id, response} ->
        subscription_id =
          get_in(response, ["result", "_meta", "io.modelcontextprotocol/subscriptionId"])

        # The listen request's id is the subscription id.
        listen_id = Map.get(request, :id)

        case continue_subscription_pre_ack_flush(conn, state, request_ref, deadline, nil) do
          {:closed, conn, acknowledged_id} ->
            # The client went away during the flush; release what this request
            # opened instead of waiting for a keepalive write to fail.
            release_request_subscription(state.server, listen_id, request_ref, acknowledged_id)
            conn

          {:ok, conn, acknowledged_id} ->
            if is_binary(subscription_id) or is_integer(subscription_id) do
              subscription_stream(
                conn,
                state,
                subscription_id,
                request_ref,
                session_id,
                response,
                deadline
              )
            else
              release_request_subscription(state.server, listen_id, request_ref, acknowledged_id)
              finish_failed_listen(conn, state, response, session_id)
            end
        end

      _ ->
        Telemetry.execute([:stream, :close], %{count: 1}, %{
          transport: :http,
          outcome: :error
        })

        conn
    end
  end

  # The stream opens only after the first handler run succeeds, so an invalid
  # subscription is an ordinary JSON-RPC error response. The connection process
  # then runs the stream until the client leaves or the deadline passes.
  defp dispatch_event_stream(conn, state, request, context, definition_authorizer) do
    options = Server.options(state.server)
    lifetime = state.opts[:subscription_timeout] || options[:subscription_timeout] || 300_000
    deadline = System.monotonic_time(:millisecond) + lifetime

    dispatch_opts = [
      version: @modern,
      transport: :http,
      owner: self(),
      definition_authorizer: definition_authorizer
    ]

    {_id, opened} =
      Server.dispatch(
        state.server,
        request,
        context,
        Keyword.put(dispatch_opts, :event_stream, :open)
      )

    if Map.has_key?(opened, "error") do
      send_json(conn, error_status(opened, @modern), opened)
    else
      Telemetry.execute([:stream, :open], %{count: 1}, %{transport: :http, method: request.method})

      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("vary", "authorization")
        |> put_resp_header("x-accel-buffering", "no")
        |> send_chunked(200)

      stream_opts = [
        deadline: deadline,
        event_heartbeat_ms: options[:event_heartbeat_ms]
      ]

      {outcome, conn} =
        state.server
        |> Events.stream(
          request,
          opened,
          stream_opts,
          conn,
          fn message, conn -> chunk_event(conn, message) end,
          Events.repoll(state.server, request, context, dispatch_opts)
        )
        |> finish_event_stream()

      Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: outcome})
      conn
    end
  end

  defp finish_event_stream({:final, response, conn}) do
    {_result, conn} = chunk_event(conn, response)
    {:completed, conn}
  end

  defp finish_event_stream({outcome, conn}), do: {outcome, conn}

  defp chunk_event(conn, message) do
    case chunk(conn, sse_event(message)) do
      {:ok, conn} -> {:ok, conn}
      {:error, _reason} -> {:closed, conn}
    end
  end

  defp finish_failed_listen(conn, state, response, session_id) do
    _ = chunk(conn, sse_event(response))
    maybe_touch(state.server, session_id)
    Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :completed})
    conn
  end

  # Closes the subscription this listen request opened, if it is still open,
  # then drops its queued messages. A dispatch that fails after the
  # subscription opened (a request timeout, for example) leaves it registered
  # to this process. Close notices and backpressure carry only the
  # subscription id, so they are dropped only when they are this request's:
  # when it closed the subscription here, or when it saw the subscription's
  # acknowledgement, which carries its request tag, and so knows that
  # subscription opened and was closed by something else. A subscription this
  # process opened some other way under the same id keeps its notices.
  defp release_request_subscription(server, listen_id, request_ref, acknowledged_id) do
    reply =
      if is_binary(listen_id) or is_integer(listen_id),
        do: AttestoMCP.Server.close_request_subscription(server, listen_id, self(), request_ref),
        else: :not_found

    # Read after the registry call: a still-queued open sends its
    # acknowledgement before the registry answers the close.
    acknowledged_id = acknowledged_id || unread_acknowledgement_id(request_ref)

    subscription_id =
      case reply do
        :closed -> listen_id
        :mismatch -> nil
        _not_found_or_unknown -> acknowledged_id
      end

    if not is_nil(subscription_id), do: drain_subscription_controls(subscription_id)
    drain_subscription_messages(request_ref, subscription_id)
  end

  defp unread_acknowledgement_id(request_ref) do
    case unread_acknowledgement(request_ref) do
      nil -> nil
      event -> event_subscription_id(event)
    end
  end

  # This request's acknowledgement, if it is still queued. It arrives directly,
  # or relayed through `on_event` when it reached this process while dispatch
  # was still running.
  defp unread_acknowledgement(request_ref) do
    receive do
      {:mcp_subscription, ^request_ref, _subscription_id,
       %{"method" => "notifications/subscriptions/acknowledged"} = event} ->
        event

      {:mcp_subscription_pre_ack, ^request_ref,
       %{"method" => "notifications/subscriptions/acknowledged"} = event} ->
        event
    after
      0 -> nil
    end
  end

  defp acknowledgement_id(%{"method" => "notifications/subscriptions/acknowledged"} = event, _),
    do: event_subscription_id(event)

  defp acknowledgement_id(_event, acknowledged_id), do: acknowledged_id

  # Returns the subscription id from the acknowledgement once the flush has
  # read it, whether or not writing it succeeded.
  defp flush_subscription_pre_ack(conn, state, request_ref, deadline, acknowledged_id) do
    receive do
      {:mcp_subscription, ^request_ref, _subscription_id, event} ->
        acknowledged_id = acknowledgement_id(event, acknowledged_id)

        case emit_subscription(conn, state.server, event_subscription_id(event), event) do
          {:ok, conn} ->
            if event["method"] != "notifications/subscriptions/acknowledged" do
              AttestoMCP.Server.ack_subscription(
                state.server,
                event_subscription_id(event),
                self()
              )
            end

            continue_subscription_pre_ack_flush(
              conn,
              state,
              request_ref,
              deadline,
              acknowledged_id
            )

          {:closed, conn} ->
            {:closed, conn, acknowledged_id}
        end

      {:mcp_subscription_pre_ack, ^request_ref, event} ->
        acknowledged_id = acknowledgement_id(event, acknowledged_id)

        case emit_subscription(conn, state.server, event_subscription_id(event), event) do
          {:ok, conn} ->
            continue_subscription_pre_ack_flush(
              conn,
              state,
              request_ref,
              deadline,
              acknowledged_id
            )

          {:closed, conn} ->
            {:closed, conn, acknowledged_id}
        end
    after
      0 -> {:ok, conn, acknowledged_id}
    end
  end

  # Each ack can release another queued event, so a steady flow would keep the
  # flush going; it stops at the stream's deadline and the stream then ends.
  defp continue_subscription_pre_ack_flush(conn, state, request_ref, deadline, acknowledged_id) do
    if System.monotonic_time(:millisecond) < deadline,
      do: flush_subscription_pre_ack(conn, state, request_ref, deadline, acknowledged_id),
      else: end_subscription_pre_ack_flush(conn, state, request_ref, acknowledged_id)
  end

  # Past the deadline only the acknowledgement is still written, wherever it
  # sits in the buffer, so the client sees the subscription open before its
  # final response. The rest of this request's buffer is dropped rather than
  # kept in a connection process that may serve further requests.
  defp end_subscription_pre_ack_flush(conn, state, request_ref, acknowledged_id) do
    result =
      case unread_acknowledgement(request_ref) do
        nil ->
          {:ok, conn, acknowledged_id}

        event ->
          case emit_subscription(conn, state.server, event_subscription_id(event), event) do
            {:ok, conn} -> {:ok, conn, event_subscription_id(event)}
            {:closed, conn} -> {:closed, conn, event_subscription_id(event)}
          end
      end

    drain_subscription_messages(request_ref, nil)
    result
  end

  # Keepalives and events re-enter `DeadlineLoop.run/4`, waiting only for the
  # remaining time before `deadline`. Each delivery also checks the deadline
  # before writing in case the process is descheduled between receive and write.
  defp subscription_stream(
         conn,
         state,
         subscription_id,
         request_ref,
         session_id,
         final_response,
         deadline
       ) do
    AttestoMCP.Server.DeadlineLoop.run(
      deadline,
      conn,
      fn current_conn, remaining ->
        await_subscription_message(
          current_conn,
          state,
          subscription_id,
          request_ref,
          session_id,
          final_response,
          deadline,
          remaining
        )
      end,
      fn current_conn ->
        end_subscription_stream_at_deadline(
          current_conn,
          state,
          subscription_id,
          request_ref,
          session_id,
          final_response
        )
      end
    )
  end

  defp await_subscription_message(
         conn,
         state,
         subscription_id,
         request_ref,
         session_id,
         final_response,
         deadline,
         remaining
       ) do
    keepalive_ms = state.opts[:stream_keepalive_ms] || state.opts[:legacy_keepalive_ms]

    if is_integer(keepalive_ms) and keepalive_ms > 0 and
         is_nil(Process.get({:mcp_subscription_keepalive, request_ref})) do
      schedule_subscription_keepalive(request_ref, keepalive_ms)
    end

    receive do
      {:mcp_subscription_keepalive, ^request_ref} ->
        Process.delete({:mcp_subscription_keepalive, request_ref})

        if AttestoMCP.Server.DeadlineLoop.past?(deadline) do
          {:done,
           end_subscription_stream_at_deadline(
             conn,
             state,
             subscription_id,
             request_ref,
             session_id,
             final_response
           )}
        else
          case chunk(conn, ": keepalive\n\n") do
            {:ok, conn} ->
              if is_integer(keepalive_ms) and keepalive_ms > 0,
                do: schedule_subscription_keepalive(request_ref, keepalive_ms)

              {:cont, conn}

            {:error, _reason} ->
              cancel_subscription_keepalive(request_ref)
              close_owned_subscription(state.server, subscription_id)
              drain_subscription_messages(request_ref, subscription_id)
              {:done, conn}
          end
        end

      {:mcp_subscription, ^request_ref, ^subscription_id, event} ->
        if AttestoMCP.Server.DeadlineLoop.past?(deadline) do
          {:done,
           end_subscription_stream_at_deadline(
             conn,
             state,
             subscription_id,
             request_ref,
             session_id,
             final_response
           )}
        else
          case emit_subscription(conn, state.server, subscription_id, event) do
            {:ok, conn} ->
              if event["method"] != "notifications/subscriptions/acknowledged" do
                AttestoMCP.Server.ack_subscription(state.server, subscription_id, self())
              end

              {:cont, conn}

            {:closed, conn} ->
              cancel_subscription_keepalive(request_ref)
              drain_subscription_messages(request_ref, subscription_id)
              {:done, conn}
          end
        end

      {:mcp_subscription_pre_ack, ^request_ref, event} ->
        if AttestoMCP.Server.DeadlineLoop.past?(deadline) do
          {:done,
           end_subscription_stream_at_deadline(
             conn,
             state,
             subscription_id,
             request_ref,
             session_id,
             final_response
           )}
        else
          case emit_subscription(conn, state.server, subscription_id, event) do
            {:ok, conn} ->
              {:cont, conn}

            {:closed, conn} ->
              cancel_subscription_keepalive(request_ref)
              drain_subscription_messages(request_ref, subscription_id)
              {:done, conn}
          end
        end

      {:mcp_subscription_backpressure, ^subscription_id} ->
        {:cont, conn}

      {:mcp_subscription_cancel, ^subscription_id} ->
        cancel_subscription_keepalive(request_ref)
        cancel_owned_subscription(state.server, subscription_id)
        maybe_touch(state.server, session_id)

        Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :cancelled})

        {:done,
         emit_final_subscription_response(conn, state.server, subscription_id, final_response)}

      {:mcp_subscription_close, ^subscription_id} ->
        cancel_subscription_keepalive(request_ref)
        close_owned_subscription(state.server, subscription_id)
        maybe_touch(state.server, session_id)
        Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :closed})

        {:done,
         emit_final_subscription_response(conn, state.server, subscription_id, final_response)}
    after
      remaining ->
        {:done,
         end_subscription_stream_at_deadline(
           conn,
           state,
           subscription_id,
           request_ref,
           session_id,
           final_response
         )}
    end
  end

  defp end_subscription_stream_at_deadline(
         conn,
         state,
         subscription_id,
         request_ref,
         session_id,
         final_response
       ) do
    cancel_subscription_keepalive(request_ref)
    close_owned_subscription(state.server, subscription_id)
    # The deadline can pass with events still queued. Close has returned, so
    # nothing more arrives for this subscription; drop what is left rather than
    # keep it in a connection process that may serve further requests.
    drain_subscription_messages(request_ref, subscription_id)
    maybe_touch(state.server, session_id)
    Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :timeout})
    emit_final_subscription_response(conn, state.server, subscription_id, final_response)
  end

  # Drops this request's queued events and pre-acknowledgement messages, and
  # the backpressure notices of its subscription when one is known.
  defp drain_subscription_messages(request_ref, subscription_id) do
    receive do
      {:mcp_subscription, ^request_ref, _subscription_id, _event} ->
        drain_subscription_messages(request_ref, subscription_id)

      {:mcp_subscription_pre_ack, ^request_ref, _event} ->
        drain_subscription_messages(request_ref, subscription_id)

      {:mcp_subscription_backpressure, ^subscription_id} when not is_nil(subscription_id) ->
        drain_subscription_messages(request_ref, subscription_id)
    after
      0 -> :ok
    end
  end

  defp schedule_subscription_keepalive(request_ref, keepalive_ms) do
    timer = Process.send_after(self(), {:mcp_subscription_keepalive, request_ref}, keepalive_ms)
    Process.put({:mcp_subscription_keepalive, request_ref}, timer)
  end

  defp cancel_subscription_keepalive(request_ref) do
    case Process.delete({:mcp_subscription_keepalive, request_ref}) do
      timer when is_reference(timer) ->
        _ = Process.cancel_timer(timer)

        receive do
          {:mcp_subscription_keepalive, ^request_ref} -> :ok
        after
          0 -> :ok
        end

      _ ->
        :ok
    end
  end

  defp close_owned_subscription(server, subscription_id) do
    AttestoMCP.Server.close_subscription(server, subscription_id, self())
    drain_subscription_controls(subscription_id)
  end

  defp cancel_owned_subscription(server, subscription_id) do
    AttestoMCP.Server.cancel_subscription(server, subscription_id, self())
    drain_subscription_controls(subscription_id)
  end

  defp drain_subscription_controls(subscription_id) do
    receive do
      {:mcp_subscription_close, ^subscription_id} ->
        drain_subscription_controls(subscription_id)

      {:mcp_subscription_cancel, ^subscription_id} ->
        drain_subscription_controls(subscription_id)
    after
      0 -> :ok
    end
  end

  defp event_subscription_id(%{
         "params" => %{"_meta" => %{"io.modelcontextprotocol/subscriptionId" => id}}
       }),
       do: id

  defp event_subscription_id(_), do: nil

  defp emit_subscription(conn, server, subscription_id, event) do
    case chunk(conn, sse_event(event)) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, _reason} ->
        Telemetry.execute([:stream, :exception], %{count: 1}, %{
          transport: :http,
          outcome: :closed
        })

        if not is_nil(subscription_id), do: close_owned_subscription(server, subscription_id)

        {:closed, conn}
    end
  end

  defp emit_final_subscription_response(conn, server, subscription_id, response) do
    case chunk(conn, sse_event(response)) do
      {:ok, conn} ->
        conn

      {:error, _reason} ->
        Telemetry.execute([:stream, :exception], %{count: 1}, %{
          transport: :http,
          outcome: :closed
        })

        if not is_nil(subscription_id), do: close_owned_subscription(server, subscription_id)

        conn
    end
  end

  defp legacy_get(conn, state) do
    if Session.nil_principal?(session_binding(conn)) do
      auth_refusal(state, :mount_policy)
      mount_forbidden(conn)
    else
      with {:ok, session_id} <- header_session(conn),
           true <- Session.valid_id?(session_id),
           {:ok, session} <-
             AttestoMCP.Server.get_session(
               state.server,
               session_id,
               session_binding(conn),
               tenant(conn)
             ) do
        cond do
          not session.initialized ->
            send_resp(conn, 404, "session not found")

          true ->
            case validate_legacy_version(conn, session) do
              :ok -> open_legacy_get_stream(conn, state, session_id)
              {:error, %Error{} = error} -> error_response(conn, nil, error, state.auth_opts)
            end
        end
      else
        {:error, :session_store_unavailable} -> send_resp(conn, 503, "service unavailable")
        _ -> send_resp(conn, 404, "session not found")
      end
    end
  end

  defp open_legacy_get_stream(conn, state, session_id) do
    case AttestoMCP.Server.open_legacy_stream(
           state.server,
           session_id,
           session_binding(conn),
           tenant(conn),
           self(),
           legacy_stream_authorizer(conn, state),
           conn.assigns[:attesto_mcp_scopes] || [],
           Keyword.get(state.auth_opts, :scope_hierarchy, %{})
         ) do
      {:ok, stream_ref} ->
        Telemetry.execute([:stream, :open], %{count: 1}, %{transport: :http, method: "legacy"})

        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache")
          |> put_resp_header("vary", "authorization")
          |> put_resp_header("x-accel-buffering", "no")
          |> put_resp_header("connection", "close")
          |> send_chunked(200)

        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} ->
            legacy_stream_loop(conn, state, stream_ref, legacy_stream_deadline(conn))

          {:error, _reason} ->
            Telemetry.execute([:stream, :close], %{count: 1}, %{
              transport: :http,
              outcome: :closed
            })

            AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
            conn
        end

      {:error, :session_store_unavailable} ->
        send_resp(conn, 503, "service unavailable")

      {:error, :stream_limit} ->
        send_resp(conn, 429, "stream limit reached")

      _ ->
        send_resp(conn, 404, "session not found")
    end
  end

  defp legacy_stream_authorizer(conn, state) do
    token = access_token(conn)
    initial_context = auth_context(conn)

    fn owner ->
      with {:ok, delivery_state} <- resolve_delivery_authentication(state),
           {:ok, event_scope_sets} <- owner_required_scope_sets(owner),
           {:ok, required_scope_sets} <-
             prepend_required_scopes(
               legacy_event_scopes(owner[:event], delivery_state.opts),
               event_scope_sets
             ) do
        canonical = canonical_resource(conn, delivery_state.auth_opts)
        trusted_audiences = trusted_audience_policy(delivery_state.auth_opts, canonical)

        reauthorize_delivery?(
          token,
          auth_config(delivery_state),
          trusted_audiences,
          initial_context,
          owner,
          required_scope_sets,
          delivery_state
        )
      else
        _ -> false
      end
    end
  end

  defp legacy_event_scopes(%{"method" => "notifications/tools/list_changed"}, _opts),
    do: [AttestoMCP.Scopes.tools_read()]

  defp legacy_event_scopes(%{"method" => "notifications/prompts/list_changed"}, _opts),
    do: [AttestoMCP.Scopes.prompts_read()]

  defp legacy_event_scopes(%{"method" => "notifications/resources/list_changed"}, _opts),
    do: [AttestoMCP.Scopes.resources_read()]

  defp legacy_event_scopes(%{"method" => "notifications/resources/updated"}, _opts),
    do: [AttestoMCP.Scopes.resources_read()]

  defp legacy_event_scopes(_, _opts), do: []

  defp legacy_stream_deadline(conn) do
    case claim_value(conn, "exp") || claim_value(conn, :exp) do
      exp when is_integer(exp) or is_float(exp) ->
        remaining_ms = max(trunc(exp * 1_000) - System.os_time(:millisecond), 0)
        System.monotonic_time(:millisecond) + remaining_ms

      _ ->
        nil
    end
  end

  defp legacy_stream_loop(conn, state, stream_ref, deadline) when is_integer(deadline) do
    AttestoMCP.Server.DeadlineLoop.run(
      deadline,
      conn,
      fn current_conn, remaining ->
        await_legacy_stream_message(current_conn, state, stream_ref, deadline, remaining)
      end,
      fn current_conn ->
        close_legacy_stream_at_deadline(current_conn, state, stream_ref)
      end
    )
  end

  defp legacy_stream_loop(conn, state, stream_ref, nil) do
    legacy_stream_loop_unbounded(conn, state, stream_ref)
  end

  defp await_legacy_stream_message(conn, state, stream_ref, deadline, remaining) do
    keepalive_ms = state.opts[:stream_keepalive_ms] || state.opts[:legacy_keepalive_ms] || 15_000
    wait_ms = min(keepalive_ms, remaining)

    receive do
      {:mcp_legacy_event, ^stream_ref, event_id, event} ->
        if AttestoMCP.Server.DeadlineLoop.past?(deadline) do
          {:done, close_legacy_stream_at_deadline(conn, state, stream_ref)}
        else
          case chunk(conn, legacy_sse_event(event_id, event)) do
            {:ok, conn} ->
              AttestoMCP.Server.ack_legacy_stream(state.server, stream_ref)
              {:cont, conn}

            {:error, _reason} ->
              Telemetry.execute([:stream, :exception], %{count: 1}, %{
                transport: :http,
                outcome: :closed
              })

              AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
              drain_legacy_stream_messages(stream_ref)
              {:done, conn}
          end
        end

      {:mcp_legacy_close, ^stream_ref, _reason} ->
        Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :closed})
        AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
        drain_legacy_stream_messages(stream_ref)
        {:done, conn}
    after
      wait_ms ->
        if AttestoMCP.Server.DeadlineLoop.past?(deadline) do
          {:done, close_legacy_stream_at_deadline(conn, state, stream_ref)}
        else
          case chunk(conn, ": keepalive\n\n") do
            {:ok, conn} ->
              {:cont, conn}

            {:error, _reason} ->
              Telemetry.execute([:stream, :exception], %{count: 1}, %{
                transport: :http,
                outcome: :closed
              })

              AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
              drain_legacy_stream_messages(stream_ref)
              {:done, conn}
          end
        end
    end
  end

  defp close_legacy_stream_at_deadline(conn, state, stream_ref) do
    Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :expired})
    AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
    drain_legacy_stream_messages(stream_ref)
    conn
  end

  defp drain_legacy_stream_messages(stream_ref) do
    receive do
      {:mcp_legacy_event, ^stream_ref, _event_id, _event} ->
        drain_legacy_stream_messages(stream_ref)

      {:mcp_legacy_close, ^stream_ref, _reason} ->
        drain_legacy_stream_messages(stream_ref)
    after
      0 -> :ok
    end
  end

  defp legacy_stream_loop_unbounded(conn, state, stream_ref) do
    receive do
      {:mcp_legacy_event, ^stream_ref, event_id, event} ->
        case chunk(conn, legacy_sse_event(event_id, event)) do
          {:ok, conn} ->
            AttestoMCP.Server.ack_legacy_stream(state.server, stream_ref)
            legacy_stream_loop_unbounded(conn, state, stream_ref)

          {:error, _reason} ->
            Telemetry.execute([:stream, :exception], %{count: 1}, %{
              transport: :http,
              outcome: :closed
            })

            AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
            conn
        end

      {:mcp_legacy_close, ^stream_ref, _reason} ->
        Telemetry.execute([:stream, :close], %{count: 1}, %{transport: :http, outcome: :closed})
        AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
        conn
    after
      state.opts[:stream_keepalive_ms] || state.opts[:legacy_keepalive_ms] || 15_000 ->
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} ->
            legacy_stream_loop_unbounded(conn, state, stream_ref)

          {:error, _reason} ->
            Telemetry.execute([:stream, :exception], %{count: 1}, %{
              transport: :http,
              outcome: :closed
            })

            AttestoMCP.Server.close_legacy_stream(state.server, stream_ref)
            conn
        end
    end
  end

  defp legacy_delete(conn, state) do
    if Session.nil_principal?(session_binding(conn)) do
      auth_refusal(state, :mount_policy)
      mount_forbidden(conn)
    else
      with {:ok, session_id} <- header_session(conn),
           true <- Session.valid_id?(session_id),
           {:ok, session} <-
             AttestoMCP.Server.get_session(
               state.server,
               session_id,
               session_binding(conn),
               tenant(conn)
             ) do
        case validate_legacy_version(conn, session) do
          :ok ->
            case AttestoMCP.Server.delete_session(state.server, session_id) do
              :ok -> send_resp(conn, 200, "")
              {:error, _reason} -> send_resp(conn, 503, "service unavailable")
            end

          {:error, %Error{} = error} ->
            error_response(conn, nil, error, state.auth_opts)
        end
      else
        {:error, :session_store_unavailable} -> send_resp(conn, 503, "service unavailable")
        _ -> send_resp(conn, 404, "session not found")
      end
    end
  end

  defp maybe_initialize_session(conn, request, state, @legacy)
       when request.kind == :request and request.method == "initialize" do
    case AttestoMCP.Server.new_session(state.server, session_binding(conn), tenant(conn)) do
      {:ok, session} ->
        {:ok, put_private(conn, @legacy_session_private, session), session.id}

      {:error, :nil_principal} ->
        :forbidden

      {:error, reason}
      when reason in [:nonportable_binding, :binding_too_large, :record_too_large] ->
        {:error, Error.internal(%{"reason" => "invalid_session_binding"})}

      {:error, :session_store_unavailable} ->
        {:error, Error.session_store_unavailable()}

      {:error, :session_limit} ->
        {:error, Error.rate_limited()}

      _ ->
        {:error, Error.internal(%{"reason" => "session_create_failed"})}
    end
  end

  defp maybe_initialize_session(conn, _request, _state, @modern), do: {:ok, conn, nil}

  defp maybe_initialize_session(conn, _request, _state, _era),
    do: {:ok, conn, session_header(conn)}

  defp validate_legacy_session(_request, conn, _state, @modern) do
    if is_binary(session_header(conn)),
      do: {:error, Error.invalid_header(%{"reason" => "modern_session_forbidden"})},
      else: {:ok, conn}
  end

  defp validate_legacy_session(request, conn, state, @legacy) do
    if request.kind == :request and request.method == "initialize" do
      with :ok <- validate_legacy_initialize_header(conn, state),
           {:error, :missing_session} <- header_session(conn) do
        if Session.nil_principal?(session_binding(conn)),
          do: :forbidden,
          else: {:ok, conn}
      else
        {:ok, _id} ->
          {:error, Error.invalid_request(%{"reason" => "initialize_session_forbidden"})}

        {:error, %Error{} = error} ->
          {:error, error}
      end
    else
      if Map.get(request, :method) == "ping" and
           header_session(conn) == {:error, :missing_session} do
        {:ok, conn}
      else
        validate_legacy_session_bound(request, conn, state)
      end
    end
  end

  defp validate_legacy_initialize_header(conn, state) do
    case get_req_header(conn, "mcp-protocol-version") do
      [] ->
        :ok

      [version] ->
        if version in @legacy_versions and version in state.opts[:protocol_versions],
          do: :ok,
          else:
            {:error, Error.invalid_header(%{"reason" => "unsupported_protocol_version_header"})}

      _ ->
        {:error, Error.invalid_header(%{"reason" => "unsupported_protocol_version_header"})}
    end
  end

  defp validate_legacy_session_bound(request, conn, state) do
    if Session.nil_principal?(session_binding(conn)) do
      :forbidden
    else
      with {:ok, id} <- header_session(conn),
           true <- Session.valid_id?(id) do
        case LegacySession.lookup(
               state.server,
               id,
               session_binding(conn),
               tenant(conn),
               request,
               touch: not streaming_request?(request, state)
             ) do
          {:ok, session} ->
            with :ok <- validate_legacy_version(conn, session),
                 :ok <-
                   validate_legacy_initialized(
                     request,
                     session,
                     state,
                     id,
                     session_binding(conn),
                     tenant(conn)
                   ) do
              {:ok, put_private(conn, @legacy_session_private, session)}
            end

          {:error, :not_found} ->
            {:error, Error.session_not_found()}

          {:error, :session_store_unavailable} ->
            {:error, Error.session_store_unavailable()}
        end
      else
        false -> {:error, Error.session_not_found()}
        _ -> {:error, Error.invalid_request(%{"reason" => "legacy_session_required"})}
      end
    end
  end

  defp validate_legacy_initialized(request, session, state, id, principal, tenant) do
    if session.initialized or Map.get(request, :method) in ["notifications/initialized", "ping"] do
      :ok
    else
      case await_legacy_initialized(
             state.server,
             id,
             principal,
             tenant,
             state.opts[:legacy_initialized_grace_ms] || 50,
             request
           ) do
        :ok ->
          :ok

        {:error, :session_store_unavailable} ->
          {:error, Error.session_store_unavailable()}

        _ ->
          {:error, Error.invalid_request(%{"reason" => "initialized_notification_required"})}
      end
    end
  end

  defp await_legacy_initialized(server, id, principal, tenant, timeout, %{method: method})
       when method in ["resources/subscribe", "resources/unsubscribe"],
       do:
         AttestoMCP.Server.await_initialized_without_touch(
           server,
           id,
           principal,
           tenant,
           timeout
         )

  defp await_legacy_initialized(server, id, principal, tenant, timeout, _request),
    do: AttestoMCP.Server.await_initialized(server, id, principal, tenant, timeout)

  defp validate_legacy_version(conn, session) do
    case get_req_header(conn, "mcp-protocol-version") do
      [] -> :ok
      [version] when version == session.version -> :ok
      [_] -> {:error, Error.invalid_header(%{"reason" => "negotiated_version_mismatch"})}
      _ -> {:error, Error.invalid_header(%{"reason" => "duplicate_protocol_version"})}
    end
  end

  defp required_scopes_for(%{kind: :response}, _opts), do: []

  defp required_scopes_for(%{method: method, params: params}, opts) do
    ScopeMap.required_http_scopes(
      method,
      params,
      opts[:scope_map],
      opts[:default_scopes],
      opts[:subscription_scopes]
    )
  end

  defp required_scopes_for(_request, _opts), do: []

  defp validate_modern_headers(_conn, _request, @legacy, _state), do: :ok

  defp validate_modern_headers(conn, request, @modern, _state) do
    meta = if is_map(request.params), do: Map.get(request.params, "_meta"), else: nil

    cond do
      not is_map(meta) ->
        {:error, Error.invalid_params(%{"reason" => "meta_required"})}

      not is_binary(meta["io.modelcontextprotocol/protocolVersion"]) ->
        {:error, Error.invalid_params(%{"reason" => "protocolVersion_required"})}

      not is_map(meta["io.modelcontextprotocol/clientCapabilities"]) ->
        {:error, Error.invalid_params(%{"reason" => "clientCapabilities_required"})}

      not AttestoMCP.Server.valid_modern_client_capabilities?(
        meta["io.modelcontextprotocol/clientCapabilities"]
      ) ->
        {:error, Error.invalid_params(%{"reason" => "invalid_client_capabilities"})}

      true ->
        body_version = meta["io.modelcontextprotocol/protocolVersion"]

        with {:ok, version} <- required_header(conn, "mcp-protocol-version"),
             true <- version == body_version,
             {:ok, method} <- required_header(conn, "mcp-method"),
             true <- method == request.method,
             :ok <- maybe_header_match(conn, "mcp-name", request_name(request)) do
          :ok
        else
          _ -> {:error, Error.invalid_header(%{"reason" => "body_header_mismatch"})}
        end
    end
  end

  defp maybe_header_match(_conn, _name, nil), do: :ok

  defp maybe_header_match(conn, name, expected) do
    case request_header_values(conn, name) do
      [] ->
        {:error, :missing_header}

      [value] ->
        if sentinel_match?(decode_sentinel(value), expected), do: :ok, else: {:error, :mismatch}

      _ ->
        {:error, :duplicate_header}
    end
  end

  defp maybe_validate_declared_headers(
         @modern,
         conn,
         request,
         state,
         context,
         definition_authorizer
       ) do
    case validate_declared_headers(conn, request, state, context, definition_authorizer) do
      :ok -> :ok
      _ -> {:error, Error.invalid_header(%{"reason" => "body_header_mismatch"})}
    end
  end

  defp maybe_validate_declared_headers(
         _era,
         _conn,
         _request,
         _state,
         _context,
         _definition_authorizer
       ),
       do: :ok

  defp put_http_client_capabilities(context, request, @modern) do
    capabilities =
      get_in(request, [:params, "_meta", "io.modelcontextprotocol/clientCapabilities"])

    if is_map(capabilities),
      do: Map.put(context, :client_capabilities, capabilities),
      else: context
  end

  defp put_http_client_capabilities(context, _request, _era), do: context

  defp validate_declared_headers(conn, request, state, context, definition_authorizer) do
    declarations =
      registered_header_declarations(
        state.server,
        request,
        context,
        definition_authorizer
      )

    declared_names =
      MapSet.new(Enum.map(declarations, fn {name, _key} -> String.downcase(name) end))

    with :ok <- valid_declared_names(Enum.map(declarations, &{elem(&1, 0), nil})),
         :ok <- validate_registered_headers(conn, request, declarations),
         :ok <- reject_undeclared_param_headers(conn, declared_names) do
      :ok
    end
  end

  defp validate_registered_headers(conn, request, declarations) do
    arguments = request.params["arguments"] || %{}

    Enum.reduce_while(declarations, :ok, fn {name, path}, :ok ->
      expected = fetch_argument(arguments, path)
      normalized = String.downcase(name)

      case request_header_values(conn, normalized) do
        [] when expected in [:missing, {:ok, nil}] ->
          {:cont, :ok}

        [_value] when expected in [:missing, {:ok, nil}] ->
          {:halt, {:error, :declared_header_mismatch}}

        [value] ->
          if match?({:ok, _}, expected) and
               sentinel_match?(decode_sentinel(value), elem(expected, 1)),
             do: {:cont, :ok},
             else: {:halt, {:error, :declared_header_mismatch}}

        _ ->
          {:halt, {:error, :declared_header_mismatch}}
      end
    end)
  end

  defp reject_undeclared_param_headers(conn, declared_names) do
    conn.req_headers
    |> Enum.filter(fn {name, _value} ->
      String.starts_with?(String.downcase(name), "mcp-param-")
    end)
    |> Enum.reduce_while(:ok, fn {name, _value}, :ok ->
      if MapSet.member?(declared_names, String.downcase(name)),
        do: {:cont, :ok},
        else: {:halt, {:error, :undeclared_header}}
    end)
  end

  defp registered_header_declarations(
         server,
         %{method: "tools/call", params: params},
         context,
         definition_authorizer
       ) do
    tool_name = params["name"]

    with {:ok, tool} <-
           AttestoMCP.Server.selected_tool_definition(
             server,
             tool_name,
             context,
             definition_authorizer
           ),
         schema when is_map(schema) <- tool[:input_schema] || tool["inputSchema"] do
      collect_runtime_header_declarations(schema, [])
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp registered_header_declarations(
         server,
         %{method: method, params: params},
         context,
         definition_authorizer
       )
       when method in ["events/poll", "events/stream", "events/subscribe", "events/unsubscribe"] do
    case Server.event_definition(server, params["name"], context, definition_authorizer) do
      {:ok, event} -> collect_runtime_header_declarations(event.input_schema, [])
      :error -> []
    end
  end

  defp registered_header_declarations(_server, _request, _context, _definition_authorizer),
    do: []

  defp collect_runtime_header_declarations(schema, path) when is_map(schema) do
    properties = Map.get(schema, "properties", Map.get(schema, :properties, %{}))

    if is_map(properties) do
      Enum.flat_map(properties, fn {property, property_schema} ->
        if is_binary(property) and is_map(property_schema) do
          header_annotations(property_schema, path ++ [property]) ++
            collect_runtime_header_declarations(property_schema, path ++ [property])
        else
          []
        end
      end)
    else
      []
    end
  end

  defp collect_runtime_header_declarations(_schema, _path), do: []

  defp header_annotations(property_schema, path)
       when is_map(property_schema) and is_list(path) do
    annotation = property_schema["x-mcp-header"] || property_schema[:"x-mcp-header"]

    if is_binary(annotation) and HeaderName.valid_suffix?(annotation) and
         property_primitive?(property_schema) do
      [{"mcp-param-" <> annotation, path}]
    else
      []
    end
  end

  defp header_annotations(_property_schema, _path), do: []

  defp valid_declared_names(entries) do
    names = Enum.map(entries, fn {name, _} -> String.downcase(name) end)

    cond do
      Enum.uniq(names) != names -> {:error, :duplicate_header_name}
      Enum.all?(entries, fn {name, _} -> HeaderName.valid?(name) end) -> :ok
      true -> {:error, :invalid_header_name}
    end
  end

  defp request_header_values(conn, name) do
    wanted = String.downcase(name)

    conn.req_headers
    |> Enum.filter(fn {header, _value} -> String.downcase(header) == wanted end)
    |> Enum.map(fn {_header, value} -> trim_ows(value) end)
  end

  defp trim_ows(value) when is_binary(value) do
    Regex.replace(~r/\A[ \t]+|[ \t]+\z/, value, "")
  end

  defp trim_ows(value), do: value

  defp property_primitive?(schema) when is_map(schema) do
    Map.get(schema, "type") in ["string", "integer", "boolean"] and
      not Map.has_key?(schema, "$ref") and
      not Map.has_key?(schema, "anyOf") and
      not Map.has_key?(schema, "oneOf") and
      not Map.has_key?(schema, "allOf") and
      not Map.has_key?(schema, "if") and
      not Map.has_key?(schema, "then") and
      not Map.has_key?(schema, "else")
  end

  defp fetch_argument(arguments, path) when is_map(arguments) and is_list(path) do
    Enum.reduce_while(path, {:ok, arguments}, fn key, {:ok, current} when is_map(current) ->
      case Map.fetch(current, key) do
        {:ok, value} -> {:cont, {:ok, value}}
        :error -> {:halt, :missing}
      end
    end)
  end

  defp fetch_argument(_arguments, _path), do: :missing

  defp request_name(%{params: params, method: method})
       when method in [
              "tasks/get",
              "tasks/update",
              "tasks/cancel"
            ],
       do: params["taskId"]

  # Mcp-Name mirrors the body field the method acts on, so an intermediary
  # that routes or authorizes on the header sees the target that is used.
  defp request_name(%{params: params, method: method})
       when method in [
              "tools/call",
              "prompts/get",
              "events/poll",
              "events/stream",
              "events/subscribe",
              "events/unsubscribe"
            ],
       do: params["name"]

  defp request_name(%{params: params, method: "resources/read"}), do: params["uri"]

  defp request_name(_), do: nil

  defp required_header(conn, name) do
    case request_header_values(conn, name) do
      [value] when is_binary(value) and byte_size(value) > 0 ->
        {:ok, value}

      _ ->
        {:error, :missing_header}
    end
  end

  defp decode_sentinel("=?base64?" <> rest = value) do
    if String.ends_with?(rest, "?=") do
      encoded = binary_part(rest, 0, byte_size(rest) - 2)

      case Base.decode64(encoded, padding: true) do
        {:ok, decoded} -> decoded
        :error -> :invalid_sentinel
      end
    else
      value
    end
  end

  defp decode_sentinel(value), do: value

  defp sentinel_match?(decoded, expected) when is_binary(decoded) and is_number(expected) do
    with true <- safe_integer_value?(expected),
         {integer, ""} <- Integer.parse(decoded),
         true <- abs(integer) <= @max_safe_integer do
      integer == expected
    else
      _ -> false
    end
  end

  defp sentinel_match?(decoded, expected) when is_binary(decoded) and is_boolean(expected),
    do: decoded == to_string(expected)

  defp sentinel_match?(decoded, expected) when is_binary(decoded) and is_binary(expected),
    do: decoded == expected

  defp sentinel_match?(_, _), do: false

  defp safe_integer_value?(value) when is_integer(value),
    do: abs(value) <= @max_safe_integer

  defp safe_integer_value?(value) when is_float(value),
    do:
      value == value and value == trunc(value) and
        abs(value) <= @max_safe_integer

  defp accept_header(conn) do
    accepts = get_req_header(conn, "accept") |> Enum.join(",")

    with {:ok, ranges} <- parse_accept(accepts),
         true <- acceptable_media?(ranges, "application/json"),
         true <- acceptable_media?(ranges, "text/event-stream") do
      :ok
    else
      _ -> {:error, Error.invalid_header(%{"reason" => "accept_must_include_json_and_sse"})}
    end
  end

  defp parse_accept(value) when is_binary(value) and byte_size(value) > 0 do
    value
    |> String.split(",", trim: false)
    |> Enum.reduce_while({:ok, []}, fn range, {:ok, acc} ->
      case parse_media_range(range) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, ranges} ->
        {:ok, ranges}

      :error ->
        :error
    end
  end

  defp parse_accept(_), do: :error

  defp parse_media_range(range) do
    case String.split(range, ";", trim: false) do
      [media | parameters] ->
        media = String.downcase(String.trim(media))

        if Regex.match?(~r/^[^\s\/]+\/[^\s\/]+$/, media) do
          with {:ok, quality} <- parse_quality(parameters), do: {:ok, {media, quality}}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp parse_quality(parameters) do
    Enum.reduce_while(parameters, {:ok, 1.0, false}, fn parameter, {:ok, quality, seen_q} ->
      parameter = String.trim(parameter)

      case String.split(parameter, "=", parts: 2) do
        [key, value] ->
          key = String.trim(key)
          value = String.trim(value)

          cond do
            String.downcase(key) == "q" and not seen_q ->
              case quality_value(value) do
                {:ok, parsed} -> {:cont, {:ok, parsed, true}}
                :error -> {:halt, :error}
              end

            key != "" and value != "" and String.downcase(key) != "q" ->
              # Media-specific parameters are allowed, but must be syntactically
              # present rather than being mistaken for a quality directive.
              {:cont, {:ok, quality, seen_q}}

            true ->
              {:halt, :error}
          end

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, quality, _seen_q} -> {:ok, quality}
      :error -> :error
    end
  end

  defp quality_value("0"), do: {:ok, 0.0}
  defp quality_value("1"), do: {:ok, 1.0}

  defp quality_value(<<whole::binary-size(1), ?., fraction::binary>>) when whole in ["0", "1"] do
    if byte_size(fraction) in 1..3 and all_ascii_digits?(fraction) and
         (whole == "0" or String.trim(fraction, "0") == "") do
      denominator = :math.pow(10, byte_size(fraction))
      value = String.to_integer(fraction) / denominator
      {:ok, value + if(whole == "1", do: 1.0, else: 0.0)}
    else
      :error
    end
  end

  defp quality_value(_), do: :error

  defp all_ascii_digits?(value),
    do: value != "" and value |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?0..?9))

  defp acceptable_media?(ranges, media),
    do: Enum.any?(ranges, fn {candidate, quality} -> candidate == media and quality > 0 end)

  defp validate_content_type(conn) do
    case get_req_header(conn, "content-type") do
      [value] ->
        media = value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

        if media == "application/json",
          do: :ok,
          else:
            {:error,
             Error.unsupported_media(%{"reason" => "content_type_must_be_application_json"})}

      _ ->
        {:error, Error.unsupported_media(%{"reason" => "content_type_required"})}
    end
  end

  defp reject_client_response(%{kind: :response}, @modern),
    do: {:error, Error.invalid_request(%{"reason" => "client_response_not_allowed"})}

  defp reject_client_response(_request, _era), do: :ok

  defp era_for(request, conn) do
    Protocol.era(request,
      headers: get_req_header(conn, "mcp-protocol-version"),
      session?: is_binary(session_header(conn))
    )
  end

  defp modern_request_header?(conn), do: get_req_header(conn, "mcp-protocol-version") == [@modern]

  defp legacy_get_request?(conn) do
    not modern_request_header?(conn) and is_binary(session_header(conn)) and
      get_req_header(conn, "last-event-id") == [] and
      only_sse_accept?(conn)
  end

  defp legacy_delete_request?(conn) do
    not modern_request_header?(conn) and is_binary(session_header(conn)) and
      get_req_header(conn, "last-event-id") == []
  end

  defp only_sse_accept?(conn) do
    accepts = get_req_header(conn, "accept") |> Enum.join(",")

    case parse_accept(accepts) do
      {:ok, ranges} ->
        acceptable_media?(ranges, "text/event-stream")

      :error ->
        false
    end
  end

  defp streaming_request?(%{method: "subscriptions/listen"}, _state), do: true

  defp streaming_request?(%{method: "tools/call"} = request, state) do
    stream_all = Keyword.get(state.opts, :stream_all_tools, false)
    stream_tools = Keyword.get(state.opts, :stream_tools, [])

    stream_all or get_in(request, [:params, "name"]) in stream_tools or
      streaming_request?(request)
  end

  defp streaming_request?(%{method: method, params: params}, _state)
       when method in ["resources/read", "prompts/get", "completion/complete"],
       do: Protocol.metadata_value(params, "progressToken") != nil or params["stream"] == true

  defp streaming_request?(_request, _state), do: false

  defp streaming_request?(%{params: params}),
    do: Protocol.metadata_value(params, "progressToken") != nil or params["stream"] == true

  defp streaming_request?(_request), do: false

  defp request_owner(@legacy, session_id) when is_binary(session_id),
    do: {:legacy_session, session_id}

  defp request_owner(_era, _session_id), do: self()

  defp validate_stream_options!(opts) do
    stream_all = Keyword.get(opts, :stream_all_tools, false)
    stream_tools = Keyword.get(opts, :stream_tools, [])

    unless is_boolean(stream_all) do
      raise ArgumentError, ":stream_all_tools must be a boolean"
    end

    unless is_list(stream_tools) and Enum.all?(stream_tools, &is_binary/1) and
             length(Enum.uniq(stream_tools)) == length(stream_tools) do
      raise ArgumentError,
            ":stream_tools must be a list of unique tool name strings"
    end

    for key <- [
          :max_body_bytes,
          :max_message_bytes,
          :stream_keepalive_ms,
          :legacy_keepalive_ms,
          :subscription_timeout,
          :stream_queue_size,
          :subscription_queue_size,
          :max_queue
        ],
        Keyword.has_key?(opts, key) do
      value = Keyword.get(opts, key)

      unless is_integer(value) and value > 0 do
        raise ArgumentError, ":#{key} must be a positive integer"
      end
    end

    :ok
  end

  defp validate_transport_limits!(opts) when is_list(opts) do
    budget = Keyword.get(opts, :max_json_bytes, Schema.default_instance_bytes())

    unless is_integer(budget) and budget >= Schema.min_allowed_instance_bytes() and
             budget <= Schema.max_allowed_instance_bytes() do
      raise ArgumentError,
            ":max_json_bytes must be between #{Schema.min_allowed_instance_bytes()} and #{Schema.max_allowed_instance_bytes()} bytes"
    end

    Enum.each([:max_body_bytes, :max_message_bytes], fn key ->
      case Keyword.get(opts, key) do
        nil ->
          :ok

        value when is_integer(value) and value > 0 and value <= budget ->
          :ok

        value when is_integer(value) and value > budget ->
          raise ArgumentError, ":#{key} cannot exceed the #{budget}-byte JSON value budget"

        _ ->
          raise ArgumentError, ":#{key} must be a positive integer"
      end
    end)

    :ok
  end

  defp validate_initial_transport_limits!(server, opts) do
    case server_options_at_init(server) do
      {:ok, server_opts} -> validate_transport_limits!(Keyword.merge(server_opts, opts))
      :unavailable -> validate_declared_transport_limits!(opts)
    end
  end

  defp server_options_at_init(server) when is_pid(server) do
    if Process.alive?(server), do: safe_server_options(server), else: :unavailable
  end

  defp server_options_at_init(server) when is_atom(server) do
    if is_pid(Process.whereis(server)), do: safe_server_options(server), else: :unavailable
  end

  defp safe_server_options(server) do
    {:ok, Server.options(server)}
  rescue
    _ -> :unavailable
  catch
    _kind, _reason -> :unavailable
  end

  defp validate_declared_transport_limits!(opts) do
    Enum.each([:max_body_bytes, :max_message_bytes], fn key ->
      case Keyword.get(opts, key) do
        nil -> :ok
        value when is_integer(value) and value > 0 -> :ok
        _ -> raise ArgumentError, ":#{key} must be a positive integer"
      end
    end)
  end

  defp transport_limit(state, key) when key in [:max_body_bytes, :max_message_bytes] do
    budget = Keyword.get(state.opts, :max_json_bytes, Schema.default_instance_bytes())

    default =
      case key do
        :max_body_bytes -> @default_max_body_bytes
        :max_message_bytes -> @default_max_message_bytes
      end

    case Keyword.get(state.opts, key) do
      nil -> min(default, budget)
      value -> value
    end
  end

  defp metadata(conn, state) do
    resource = canonical_resource(conn, state.auth_opts)

    doc =
      AttestoMCP.Metadata.protected_resource(
        resource: resource,
        allow_http:
          state.auth_opts[:allow_http] == true or state.auth_opts[:allow_dynamic_origin] == true,
        authorization_servers: authorization_servers(state.auth_opts),
        scopes_supported:
          state.auth_opts[:scopes_supported] || state.opts[:scopes_supported] ||
            AttestoMCP.Scopes.all(),
        bearer_methods_supported: ["header"],
        dpop_bound_access_tokens_required:
          if(state.auth_opts[:dpop_bound_access_tokens_required] == true, do: true),
        # The DPoP algorithm list follows what the mount's authentication
        # accepts, so a mount with no replay check does not advertise DPoP.
        authenticate: prepared_authenticate_options(state)
      )

    send_json(conn, 200, doc)
  rescue
    _ -> send_json(conn, 500, %{"error" => "metadata_unavailable"})
  end

  defp authorization_servers(opts) do
    explicit = opts[:authorization_servers]

    cond do
      is_list(explicit) and explicit != [] -> explicit
      is_binary(explicit) -> [explicit]
      is_binary(opts[:issuer]) -> [opts[:issuer]]
      is_binary(config_issuer(opts[:config])) -> [config_issuer(opts[:config])]
      true -> []
    end
  end

  defp config_issuer(config) when is_function(config, 0) do
    config |> then(& &1.()) |> config_issuer()
  rescue
    _ -> nil
  end

  defp config_issuer({module, function}) when is_atom(module) and is_atom(function),
    do: config_issuer(apply(module, function, []))

  defp config_issuer({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: config_issuer(apply(module, function, args))

  defp config_issuer(config) when is_map(config) do
    Map.get(config, :issuer) || Map.get(config, "issuer") ||
      get_in(config, [:oauth, :issuer]) || get_in(config, ["oauth", "issuer"])
  end

  defp config_issuer(_), do: nil

  defp usable_auth_configuration?(opts) do
    case opts[:issuer] || opts[:config] do
      issuer when is_binary(issuer) ->
        String.trim(issuer) != ""

      config when is_map(config) ->
        is_binary(config_issuer(config))

      fun when is_function(fun, 0) ->
        true

      {module, function} when is_atom(module) and is_atom(function) ->
        true

      {module, function, args} when is_atom(module) and is_atom(function) and is_list(args) ->
        true

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp pinned_resource?(opts) do
    absolute_resource?(opts[:resource]) or absolute_resource?(opts[:resource_audience]) or
      absolute_origin?(opts[:base_url]) or absolute_origin?(opts[:origin]) or
      opts[:allow_dynamic_origin] == true
  end

  defp validate_resource_configuration!(opts) do
    resource = opts[:resource]
    audience = opts[:resource_audience]
    base_url = opts[:base_url]
    origin = opts[:origin]
    endpoint_path = opts[:resource_path] || "/mcp"

    if not is_nil(resource) and not is_binary(resource) do
      raise ArgumentError, ":resource must be an absolute URL or the configured Plug path"
    end

    if is_binary(resource) and not absolute_resource?(resource) and resource != endpoint_path do
      raise ArgumentError, "relative :resource must match the configured Plug :path"
    end

    if not is_nil(audience) and not absolute_resource?(audience) do
      raise ArgumentError, ":resource_audience must be an absolute URL"
    end

    if not is_nil(base_url) and not absolute_origin?(base_url),
      do: raise(ArgumentError, ":base_url must be an HTTP origin without a path")

    if not is_nil(origin) and not absolute_origin?(origin),
      do: raise(ArgumentError, ":origin must be an HTTP origin without a path")

    if absolute_origin?(base_url) and absolute_origin?(origin) and
         not Attesto.URI.same_origin?(base_url, origin) do
      raise ArgumentError, ":base_url and :origin must identify the same origin"
    end

    if absolute_resource?(resource) and absolute_resource?(audience) and resource != audience do
      raise ArgumentError, ":resource and :resource_audience must agree when both are absolute"
    end

    for configured <- [resource, audience], absolute_resource?(configured) do
      canonical_path = URI.parse(configured).path || "/"

      if canonical_path != endpoint_path do
        raise ArgumentError, "canonical resource path must match Plug :path"
      end
    end

    configured_absolute =
      cond do
        absolute_resource?(audience) -> audience
        absolute_resource?(resource) -> resource
        true -> nil
      end

    configured_origin = base_url || origin

    if not is_nil(configured_absolute) and absolute_origin?(configured_origin) and
         not Attesto.URI.same_origin?(configured_absolute, configured_origin) do
      raise ArgumentError, "canonical resource and base origin must agree"
    end

    :ok
  end

  defp canonical_resource(conn, opts) do
    configured =
      cond do
        absolute_resource?(opts[:resource_audience]) -> opts[:resource_audience]
        absolute_resource?(opts[:resource]) -> opts[:resource]
        true -> nil
      end

    cond do
      absolute_resource?(configured) ->
        configured

      absolute_origin?(opts[:base_url] || opts[:origin]) ->
        AttestoMCP.Metadata.resource_identifier(conn, opts[:resource_path] || "/mcp", opts)

      opts[:allow_dynamic_origin] == true ->
        AttestoMCP.Metadata.resource_identifier(conn, opts[:resource_path] || "/mcp", opts)

      true ->
        raise ArgumentError, "canonical resource is not pinned"
    end
  end

  defp metadata_url(conn, opts) do
    resource = canonical_resource(conn, opts)
    %URI{path: resource_path} = URI.parse(resource)

    path =
      if is_binary(resource_path) and resource_path != "",
        do: resource_path,
        else: opts[:resource_path] || "/mcp"

    AttestoMCP.Metadata.protected_resource_url(canonical_origin(resource), path)
  end

  defp canonical_origin(resource) do
    {:ok, origin} = Attesto.URI.origin(resource)
    origin
  end

  defp absolute_resource?(value), do: Attesto.URI.issuer_identifier?(value, allow_http: true)

  defp absolute_origin?(value), do: Attesto.URI.origin?(value, allow_http: true)

  defp metadata_path?(conn, path),
    do: conn.request_path == Attesto.ProtectedResourceMetadata.well_known_path(path)

  # `allow_dynamic_origin` derives the canonical origin from the request Host,
  # which makes the Origin comparison below tautological: a browser page whose
  # DNS name was rebound to this loopback address sends an Origin equal to the
  # Host it reached. Answer only hosts the operator listed (loopback names by
  # default) so the rebound name is refused before any origin or token work.
  defp forbidden_host?(conn, state) do
    case dynamic_origin_hosts(state.auth_opts) do
      nil -> false
      hosts -> not AttestoMCP.Plug.Authenticate.host_allowed?(conn, hosts)
    end
  rescue
    _ -> true
  end

  defp dynamic_origin_hosts(auth_opts) when is_list(auth_opts) do
    if Keyword.get(auth_opts, :allow_dynamic_origin) == true,
      do: Keyword.get(auth_opts, :allowed_hosts, @default_dynamic_origin_hosts),
      else: nil
  end

  defp dynamic_origin_hosts(_auth_opts), do: nil

  defp invalid_origin?(conn, state),
    do: not AttestoMCP.Plug.Authenticate.origin_allowed?(conn, state.auth_boundary.authenticate)

  defp request_headers_over_budget?(conn) do
    headers = conn.req_headers

    length(headers) > @max_request_headers or
      Enum.any?(headers, fn {name, value} ->
        not is_binary(name) or not is_binary(value) or
          byte_size(name) > @max_request_header_name_bytes or
          byte_size(value) > @max_request_header_value_bytes
      end) or
      Enum.reduce(headers, 0, fn {name, value}, total ->
        total + byte_size(name) + byte_size(value) + 4
      end) > @max_request_header_bytes
  rescue
    _ -> true
  end

  defp auth_context(conn) do
    Map.merge(conn.assigns[:attesto_context] || %{}, %{
      principal: principal(conn),
      principal_binding: principal_binding(conn),
      tenant: tenant(conn),
      scopes: conn.assigns[:attesto_mcp_scopes] || [],
      attesto_mcp_claims: conn.assigns[:attesto_mcp_claims],
      attesto_mcp_scopes: conn.assigns[:attesto_mcp_scopes] || [],
      attesto_mcp_sender: conn.assigns[:attesto_mcp_sender],
      attesto_mcp_principal: conn.assigns[:attesto_mcp_principal],
      attesto_context: conn.assigns[:attesto_context]
    })
    |> then(fn context ->
      Map.put(context, :session_binding, AttestoMCP.Server.InteractionOwner.from_context(context))
    end)
  end

  defp handler_context(conn, state) do
    case Map.fetch(conn.private, @handler_context_private_key) do
      {:ok, context} when is_map(context) ->
        {:ok, context}

      _ ->
        build_handler_context(conn, state)
    end
  end

  defp build_handler_context(conn, state) do
    case state.opts[:context_builder] do
      nil ->
        {:ok, auth_context(conn)}

      callback ->
        try do
          case HostCallback.invoke(callback, [conn]) do
            context when is_map(context) ->
              {:ok, Map.put(auth_context(conn), :host_context, context)}

            _other ->
              context_builder_failure(state, :invalid_return)
          end
        catch
          kind, reason ->
            Telemetry.report_exception(
              state.opts[:exception_reporter],
              :context_builder,
              kind,
              reason,
              __STACKTRACE__,
              telemetry_options(state, %{transport: :http})
            )

            context_builder_failure(state, :exception)
        end
    end
  end

  defp authorize_mount(conn, state) do
    case state.opts[:authorize] do
      nil ->
        {:ok, conn}

      callback ->
        with {:ok, context} <- handler_context(conn, state) do
          allowed? =
            try do
              HostCallback.invoke(callback, [context]) == true
            catch
              kind, _reason ->
                auth_policy_failure(state, :mount_policy, kind)
                false
            end

          if allowed? do
            {:ok, put_private(conn, @handler_context_private_key, context)}
          else
            auth_refusal(state, :mount_policy)
            :denied
          end
        end
    end
  end

  defp mount_forbidden(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("vary", "authorization")
    |> send_resp(403, "forbidden")
  end

  defp context_builder_failure(state, outcome) do
    Telemetry.execute(
      [:context_builder, :exception],
      %{count: 1},
      telemetry_options(state, %{transport: :http, outcome: outcome})
    )

    {:error, Error.internal(%{"reason" => "context_builder_failure"})}
  end

  defp telemetry_options(state, metadata) do
    Map.put(metadata, :telemetry_metadata, state.opts[:telemetry_metadata])
  end

  defp maybe_subscription_authorizer(
         context,
         %{method: method} = request,
         conn,
         state
       )
       when method in ["subscriptions/listen", "events/stream"] do
    required = stream_required_scopes(state, request)
    token = access_token(conn)

    Map.put(context, :subscription_authorize, fn owner ->
      with {:ok, delivery_state} <- resolve_delivery_authentication(state),
           {:ok, event_scope_sets} <- owner_required_scope_sets(owner),
           {:ok, required_scope_sets} <- prepend_required_scopes(required, event_scope_sets) do
        canonical = canonical_resource(conn, delivery_state.auth_opts)
        trusted_audiences = trusted_audience_policy(delivery_state.auth_opts, canonical)

        reauthorize_delivery?(
          token,
          auth_config(delivery_state),
          trusted_audiences,
          context,
          owner,
          required_scope_sets,
          delivery_state
        )
      else
        _ -> false
      end
    end)
  end

  defp maybe_subscription_authorizer(context, _request, _conn, _state), do: context

  defp subscription_reauthorization_available?(state) do
    match?(%Attesto.Config{}, auth_config(state))
  end

  defp resolve_delivery_authentication(%{auth_resolver: nil} = state), do: {:ok, state}

  defp resolve_delivery_authentication(%{auth_resolver: _resolver} = state) do
    {:ok, resolve_authentication!(state)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp reauthorize_delivery?(
         token,
         config,
         trusted_audiences,
         initial_context,
         owner,
         required_scope_sets,
         state
       )
       when is_binary(token) do
    claims = Map.get(initial_context, :attesto_mcp_claims) || %{}
    confirmation = Map.get(claims, "cnf", %{})
    sender = Map.get(initial_context, :attesto_mcp_sender)

    with %Attesto.Config{} <- config,
         sender_opts when is_list(sender_opts) <- sender_verification_opts(sender),
         verify_opts <-
           [expected_typ: "access", trusted_audiences: trusted_audiences] ++ sender_opts,
         {:ok, current_claims} <- Attesto.Token.verify(config, token, verify_opts),
         true <- Map.get(current_claims, "cnf", %{}) == confirmation,
         initial_actor when not is_nil(initial_actor) <- token_actor(claims),
         ^initial_actor <- token_actor(current_claims),
         current_tenant <- current_claims["tenant"],
         current_scopes when is_list(current_scopes) <-
           Attesto.ResourceContext.scopes(current_claims),
         {:ok, principal} <- reauthorize_principal(state.auth_opts, current_claims, sender),
         {:ok, binding} <- resolve_binding(principal, state),
         true <-
           delivery_binding(binding, current_claims, current_tenant, owner) ==
             owner_value(owner, :principal),
         true <- current_tenant == owner_value(owner, :tenant),
         true <-
           ScopePolicy.scope_sets_grant?(
             required_scope_sets,
             current_scopes,
             Keyword.get(state.auth_opts, :scope_hierarchy, %{})
           ) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp reauthorize_delivery?(_, _, _, _, _, _, _), do: false

  defp delivery_binding(binding, claims, tenant, owner) do
    case owner_value(owner, :principal) do
      %AttestoMCP.Server.InteractionOwner{} ->
        AttestoMCP.Server.InteractionOwner.from_context(%{
          principal_binding: binding,
          attesto_mcp_claims: claims,
          tenant: tenant
        })

      _ ->
        binding
    end
  end

  defp reauthorize_principal(auth_opts, claims, sender) when is_list(auth_opts) do
    case Keyword.get(auth_opts, :principal) do
      nil ->
        default_principal(claims, sender)

      callback ->
        case HostCallback.invoke(callback, [claims, sender]) do
          {:ok, principal} when not is_nil(principal) -> {:ok, principal}
          _rejected_or_invalid -> :error
        end
    end
  end

  defp reauthorize_principal(_auth_opts, _claims, _sender), do: :error

  defp trusted_audience_policy(auth_opts, canonical) do
    case Keyword.fetch(auth_opts, :trusted_audiences) do
      {:ok, policy} -> policy
      :error -> [canonical]
    end
  end

  defp owner_required_scope_sets(owner) when is_map(owner) do
    case owner[:required_scope_sets] || owner["required_scope_sets"] do
      scope_sets when is_list(scope_sets) and scope_sets != [] ->
        if Enum.all?(scope_sets, &is_list/1), do: {:ok, scope_sets}, else: :error

      _ ->
        case owner[:required_scopes] || owner["required_scopes"] do
          scopes when is_list(scopes) -> {:ok, [scopes]}
          _ -> :error
        end
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp owner_required_scope_sets(_owner), do: :error

  defp prepend_required_scopes(required, scope_sets)
       when is_list(required) and is_list(scope_sets) and scope_sets != [] do
    {:ok, Enum.map(scope_sets, &Enum.uniq(required ++ &1))}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp prepend_required_scopes(_required, _scope_sets), do: :error

  defp sender_verification_opts(%{binding: :bearer}), do: []

  defp sender_verification_opts(%{binding: :dpop, jkt: jkt})
       when is_binary(jkt) and jkt != "",
       do: [dpop_jkt: jkt]

  defp sender_verification_opts(%{binding: :mtls, x5t_s256: thumbprint})
       when is_binary(thumbprint) and thumbprint != "",
       do: [mtls_cert_thumbprint: thumbprint]

  defp sender_verification_opts(_sender), do: :error

  defp token_actor(%{"sub" => subject} = claims) when is_binary(subject) and subject != "" do
    case Map.fetch(claims, "client_id") do
      {:ok, client_id} when is_binary(client_id) and client_id != "" ->
        {:subject, subject, client_id}

      client_id when client_id in [:error, {:ok, nil}, {:ok, :null}] ->
        {:subject, subject, nil}

      _invalid ->
        nil
    end
  end

  defp token_actor(%{"client_id" => client_id}) when is_binary(client_id) and client_id != "",
    do: {:client, client_id}

  defp token_actor(_claims), do: nil

  defp owner_value(owner, key) when is_map(owner) do
    case Map.fetch(owner, key) do
      {:ok, value} -> value
      :error -> Map.get(owner, Atom.to_string(key))
    end
  end

  defp owner_value(_owner, _key), do: nil

  defp auth_config(state) do
    case prepared_config_source(state) do
      config when is_function(config, 0) ->
        config.()

      {module, function} when is_atom(module) and is_atom(function) ->
        apply(module, function, [])

      {module, function, args} when is_atom(module) and is_atom(function) and is_list(args) ->
        apply(module, function, args)

      config ->
        config
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp prepared_config_source(%{auth_boundary: %{authenticate: prepared}})
       when is_list(prepared) do
    Keyword.get(prepared, :config)
  end

  defp prepared_config_source(%{auth_opts: auth_opts}) when is_list(auth_opts) do
    Keyword.get(auth_opts, :config)
  end

  defp prepared_config_source(_other), do: nil

  defp access_token(conn) do
    case get_req_header(conn, "authorization") do
      [value] ->
        case Attesto.Plug.Authenticate.parse_authorization(value) do
          {:ok, _scheme, token} -> token
          :malformed -> nil
        end

      _ ->
        nil
    end
  end

  defp principal(conn) do
    conn.assigns[:attesto_mcp_principal] ||
      get_in(conn.assigns[:attesto_context] || %{}, [:principal]) ||
      get_in(conn.assigns[:attesto_context] || %{}, ["principal"]) ||
      claim_value(conn, :sub) || claim_value(conn, "sub") ||
      claim_value(conn, :subject) || claim_value(conn, "subject") ||
      claim_value(conn, :client_id) || claim_value(conn, "client_id")
  end

  defp session_binding(conn), do: auth_context(conn).session_binding

  defp principal_binding(conn) do
    case Map.fetch(conn.assigns, @principal_binding_assign_key) do
      {:ok, binding} -> binding
      :error -> principal(conn)
    end
  end

  @doc false
  def default_principal(claims, _sender) when is_map(claims) do
    principal = claims["sub"] || claims["client_id"]

    if is_binary(principal) and principal != "",
      do: {:ok, principal},
      else: {:error, :missing_principal}
  end

  def default_principal(_claims, _sender), do: {:error, :missing_principal}

  defp tenant(conn),
    do:
      get_in(conn.assigns[:attesto_context] || %{}, [:tenant]) ||
        get_in(conn.assigns[:attesto_context] || %{}, ["tenant"]) || claim_value(conn, :tenant) ||
        claim_value(conn, "tenant")

  defp claim_value(conn, key), do: get_in(conn.assigns[:attesto_mcp_claims] || %{}, [key])

  defp header_session(conn) do
    case get_req_header(conn, "mcp-session-id") do
      [id] -> {:ok, id}
      _ -> {:error, :missing_session}
    end
  end

  defp session_header(conn) do
    case get_req_header(conn, "mcp-session-id") do
      [id] -> id
      _ -> nil
    end
  end

  defp maybe_touch(_server, nil), do: :ok

  defp maybe_touch(server, id) do
    AttestoMCP.Server.touch_session(server, id)
  catch
    :exit, _reason -> :ok
  end

  defp maybe_set_session_version(_server, _session_id, _request, _response, @modern), do: :ok

  defp maybe_set_session_version(server, session_id, request, response, @legacy)
       when is_binary(session_id) and request.method == "initialize" do
    case get_in(response, ["result", "protocolVersion"]) do
      version when is_binary(version) ->
        case AttestoMCP.Server.set_session_version(server, session_id, version) do
          {:error, :session_store_unavailable} -> {:error, :session_store_unavailable}
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  defp maybe_set_session_version(_server, _session_id, _request, _response, _era), do: :ok

  defp read_body_bounded(conn, max) do
    case conn.body_params do
      %Plug.Conn.Unfetched{} -> read_unparsed_body_bounded(conn, max)
      %{} = body when map_size(body) == 0 -> read_empty_parsed_body_bounded(conn, body, max)
      body when is_map(body) or is_list(body) -> read_parsed_body_bounded(conn, body, max)
      _other -> read_unparsed_body_bounded(conn, max)
    end
  end

  defp read_empty_parsed_body_bounded(conn, body, max) do
    case read_body(conn, length: max) do
      {:ok, "", conn} -> read_parsed_body_bounded(conn, body, max)
      {:ok, raw_body, conn} -> {:ok, raw_body, conn}
      {:more, _body, _conn} -> {:error, Error.parse(%{"reason" => "body_too_large"})}
      {:error, _reason} -> {:error, Error.parse(%{"reason" => "body_read_failed"})}
    end
  end

  defp read_parsed_body_bounded(conn, body, max) do
    case Jason.encode(body) do
      {:ok, encoded} when byte_size(encoded) <= max -> {:ok, unwrap_parsed_json(body), conn}
      {:ok, _encoded} -> {:error, Error.parse(%{"reason" => "body_too_large"})}
      {:error, _reason} -> {:error, Error.parse(%{"reason" => "body_read_failed"})}
    end
  end

  defp unwrap_parsed_json(%{"_json" => value} = body)
       when is_list(value) and map_size(body) == 1,
       do: value

  defp unwrap_parsed_json(body), do: body

  defp read_unparsed_body_bounded(conn, max) do
    case read_body(conn, length: max) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _body, _conn} -> {:error, Error.parse(%{"reason" => "body_too_large"})}
      {:error, _reason} -> {:error, Error.parse(%{"reason" => "body_read_failed"})}
    end
  end

  defp open_event_stream(conn) do
    conn
    |> put_resp_content_type("text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("vary", "authorization")
    |> put_resp_header("x-accel-buffering", "no")
    |> send_chunked(200)
  end

  # Writes to the request's event stream, which opens first if it is pending.
  # A client that has gone away fails the write, which cancels the request.
  defp stream_chunk(data) do
    case chunk(opened_stream(), data) do
      {:ok, updated} ->
        Process.put(:attesto_mcp_http_stream_conn, updated)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp opened_stream do
    case Process.get(:attesto_mcp_http_stream_conn) do
      {:pending, conn} ->
        conn = open_event_stream(conn)
        Process.put(:attesto_mcp_http_stream_conn, conn)
        conn

      conn ->
        conn
    end
  end

  # The last message: JSON with its own status when it is an error that came
  # before the stream opened, and otherwise the stream's last event.
  defp stream_response(response, era) do
    with {:pending, conn} <- Process.get(:attesto_mcp_http_stream_conn),
         true <- is_map_key(response, "error"),
         status when status != 200 <- error_status(response, era) do
      send_json(conn, status, response)
    else
      _open_or_not_an_http_error -> finish_stream(response)
    end
  end

  defp finish_stream(response) do
    with {:error, _reason} <- stream_chunk(sse_event(response)) do
      Telemetry.execute([:stream, :exception], %{count: 1}, %{
        transport: :http,
        outcome: :delivery_failed
      })
    end

    Process.get(:attesto_mcp_http_stream_conn)
  end

  defp send_json(conn, status, data),
    do:
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("vary", "authorization")
      |> send_resp(status, JSONRPC.encode(data, max_bytes: http_json_budget()))

  defp error_response(conn, id, %Error{} = error, auth_opts) do
    Telemetry.execute([:protocol, :error], %{count: 1}, %{
      status: error.http_status,
      outcome: error.code,
      correlation_id: Telemetry.correlation(id)
    })

    conn =
      if error.http_status == 403 and auth_opts != [] do
        resource_challenge(conn, auth_opts, error)
      else
        conn
      end

    send_json(conn, error.http_status, JSONRPC.error_response(id, error))
  end

  defp resource_challenge(conn, auth_opts, error) do
    metadata_url = metadata_url(conn, auth_opts)

    params =
      [{"error", "insufficient_scope"}] ++
        case error.data do
          %{"required_scopes" => scopes} when is_list(scopes) ->
            [{"scope", Enum.join(scopes, " ")}]

          _ ->
            []
        end ++ [{"resource_metadata", metadata_url}]

    {scheme, algorithm_params} = authentication_challenge_policy(auth_opts)

    put_authenticate_challenge(
      conn,
      Attesto.Plug.OAuthError.format_challenge(scheme, params ++ algorithm_params)
    )
  rescue
    _ -> conn
  end

  defp authentication_challenge_policy(auth) do
    opts = prepared_authenticate_options(auth)

    if Keyword.get(opts, :dpop_bound_access_tokens_required, false) == true do
      algorithm_params = [{"algs", Enum.join(dpop_challenge_algorithms(opts), " ")}]

      {:dpop, algorithm_params}
    else
      {:bearer, []}
    end
  rescue
    _ -> {:bearer, []}
  catch
    _, _ -> {:bearer, []}
  end

  defp prepared_authenticate_options(%{auth_boundary: %{authenticate: opts}})
       when is_list(opts),
       do: opts

  defp prepared_authenticate_options(opts) when is_list(opts) do
    %{authenticate: prepared} = prepare_protect_resource(opts)
    prepared
  end

  defp prepared_authenticate_options(_other), do: []

  defp dpop_challenge_algorithms(opts) do
    post_quantum? =
      case resolve_config_source(Keyword.get(opts, :config)) do
        %Attesto.Config{post_quantum_signatures: enabled} -> enabled
        _ -> false
      end

    Attesto.DPoP.allowed_algs(post_quantum: post_quantum?)
  end

  defp resolve_config_source(config) when is_function(config, 0), do: config.()

  defp resolve_config_source({module, function})
       when is_atom(module) and is_atom(function),
       do: apply(module, function, [])

  defp resolve_config_source({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: apply(module, function, args)

  defp resolve_config_source(config), do: config

  defp error_status(%{"error" => %{"code" => -32601}}, @modern), do: 404

  defp error_status(
         %{
           "error" => %{
             "code" => -32603,
             "data" => %{"reason" => "session_store_unavailable"}
           }
         },
         _era
       ),
       do: 503

  defp error_status(%{"error" => %{"code" => code}}, _era) when code in [-32020, -32021, -32022],
    do: 400

  defp error_status(%{"error" => %{"code" => -32603}}, _era), do: 500
  defp error_status(%{"error" => _}, _era), do: 200
  defp error_status(_, _era), do: 200

  defp sse_event(message),
    do:
      "event: message\ndata: " <> JSONRPC.encode(message, max_bytes: http_json_budget()) <> "\n\n"

  defp legacy_sse_event(event_id, message),
    do:
      "id: #{event_id}\nevent: message\ndata: " <>
        JSONRPC.encode(message, max_bytes: http_json_budget()) <> "\n\n"

  defp http_json_budget,
    do: Process.get(:attesto_mcp_json_budget, Schema.default_instance_bytes())
end
