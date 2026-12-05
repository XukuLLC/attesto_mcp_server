defmodule AttestoMCP.Server.Phoenix do
  @moduledoc """
  Narrow integration helpers for Phoenix hosts.

  `attesto_mcp_server` remains the protected resource and does not mount or
  configure an authorization server. When a host already uses
  `attesto_phoenix`, `attesto_config/1` derives the core `Attesto.Config` from
  that package's validated application configuration, while
  `protected_resource_options/1` also derives its runtime DPoP and mTLS
  callbacks, access-token revocation check, and principal loader;
  `protected_resource_options/2` can compose a post-load principal callback
  without replacing those checks. These helpers introduce no hard dependency
  in this package.
  """

  alias AttestoMCP.Server.{HostCallback, Telemetry}

  @typedoc "A post-load callback that may transform or reject the AttestoPhoenix principal."
  @type principal_wrapper ::
          (term(), map(), term() -> {:ok, term()} | {:error, term()})
          | {module(), atom()}
          | {module(), atom(), [term()]}

  @typedoc "Options for composing the automatic protected-resource principal path."
  @type protected_resource_option :: {:principal, principal_wrapper()}

  @doc """
  Derives an Attesto verifier configuration from an installed
  `attesto_phoenix` host.

  The host must configure `AttestoPhoenix.Config` under `otp_app`. This helper
  fails closed when the optional package or its supported configuration API is
  unavailable.
  """
  @spec attesto_config(atom()) :: term()
  def attesto_config(otp_app) when is_atom(otp_app) do
    config_module = Module.concat([AttestoPhoenix, Config])

    if Code.ensure_loaded?(config_module) and
         function_exported?(config_module, :from_otp_app, 1) and
         function_exported?(config_module, :to_attesto_config, 1) do
      config_module
      |> apply(:from_otp_app, [otp_app])
      |> then(&apply(config_module, :to_attesto_config, [&1]))
    else
      raise ArgumentError,
            "attesto_phoenix with Config.from_otp_app/1 and Config.to_attesto_config/1 " <>
              "is required for automatic authorization-server config reuse"
    end
  end

  def attesto_config(_otp_app),
    do: raise(ArgumentError, "otp_app must be an atom")

  @doc """
  Derives the complete protected-resource authentication options from an
  installed `attesto_phoenix` host.

  The returned keyword contains the core `Attesto.Config` plus the runtime
  DPoP replay, nonce, canonical-URL, and mTLS certificate callbacks enabled by
  the host's validated `AttestoPhoenix.Config`. Its principal callback checks
  the access-token `jti` through the host's revocation store before resolving
  the verified subject through `load_principal`. Resolve it at request time:
  the adapter callbacks close over the current validated configuration and
  must not be baked into a compiled Phoenix router.

  A host `load_principal` result of
  `{:error, {:temporarily_unavailable, reason}}` is passed through unchanged:
  `Attesto.Plug.ResourceAuthenticate` answers 503 without a challenge or
  `Retry-After`, discarding the reason. The revocation API requires a boolean;
  non-boolean results fail closed.

  A rescued `DBConnection.ConnectionError`, or `Postgrex.Error` whose
  `postgres.pg_code` starts with `"08"` or equals `"57P01"`, `"57P02"`, or
  `"57P03"`, returns `{:error, {:temporarily_unavailable, module}}`. This
  applies to failures during the revocation check and principal loading.
  These modules are matched without requiring either package. The
  `[:attesto_mcp_server, :auth, :principal_unavailable]` event carries
  `%{count: 1}` and `%{category: :principal_policy, error: :exception,
  exception: module}`. Other exceptions still fail closed with 401 and add
  only `exception: module` to the `:policy_failure` event. Throws and exits
  retain their existing failure metadata. When the callback runs through the
  server Plug, both events inherit that mount's trusted `telemetry_metadata`.
  No exception message is emitted.

  The canonical-URL callback is returned as `:htu`, so it decides the DPoP
  target URI a proof must sign ahead of the mount's `base_url`/`origin`. It
  follows the AttestoPhoenix configuration: that configuration's `:htu`, else
  its `:resource_origin` followed by the request path, else the request
  `Host` (or the forwarded host from a trusted proxy). Set `:resource_origin`
  to the mount's public origin to pin it; see "DPoP target URI" in the usage
  guide.

  `attesto_phoenix` 4.15.1 and later bind each callback to the named profile
  loaded from the `otp_app` argument, so multiple named host profiles remain isolated.
  This helper does not select a profile from `conn.private`.

  This helper fails closed when the optional package or its supported public
  configuration/adapter API is unavailable.
  """
  @spec protected_resource_options(atom()) :: keyword()
  def protected_resource_options(otp_app), do: protected_resource_options(otp_app, [])

  @doc """
  Derives protected-resource options and composes a post-load principal callback.

  The optional `:principal` callback receives the loaded principal, verified
  claims, and sender information, in that order. It must return
  `{:ok, principal}` with a non-nil final principal or `{:error, reason}`. The
  automatic JTI revocation check and AttestoPhoenix `load_principal` callback
  always run first and cannot be replaced by this option.
  """
  @spec protected_resource_options(atom(), [protected_resource_option()]) :: keyword()
  def protected_resource_options(otp_app, opts) when is_atom(otp_app) and is_list(opts) do
    validate_protected_resource_options!(opts)
    principal_wrapper = Keyword.get(opts, :principal)
    config_module = Module.concat([AttestoPhoenix, Config])
    adapter_module = Module.concat([AttestoPhoenix, DPoP, Adapter])
    protected_resource_module = Module.concat([AttestoPhoenix, ProtectedResource])
    callback_module = Module.concat([AttestoPhoenix, Callback])

    if Code.ensure_loaded?(config_module) and
         function_exported?(config_module, :from_otp_app, 1) and
         function_exported?(config_module, :to_attesto_config, 1) and
         function_exported?(config_module, :load_principal_fun, 1) and
         function_exported?(config_module, :with_request_config, 2) and
         Code.ensure_loaded?(adapter_module) and
         function_exported?(adapter_module, :protected_resource_opts, 1) and
         Code.ensure_loaded?(protected_resource_module) and
         function_exported?(protected_resource_module, :access_token_revoked?, 2) and
         Code.ensure_loaded?(callback_module) and
         function_exported?(callback_module, :invoke, 2) do
      phoenix_config = apply(config_module, :from_otp_app, [otp_app])
      attesto_config = apply(config_module, :to_attesto_config, [phoenix_config])
      adapter_options = apply(adapter_module, :protected_resource_opts, [phoenix_config])

      principal = fn claims, sender ->
        try do
          with_request_config(config_module, phoenix_config, fn ->
            case apply(protected_resource_module, :access_token_revoked?, [phoenix_config, claims]) do
              true ->
                {:error, :revoked}

              false ->
                case claims["sub"] do
                  subject when is_binary(subject) and subject != "" ->
                    load_principal = apply(config_module, :load_principal_fun, [phoenix_config])

                    case apply(callback_module, :invoke, [load_principal, [subject]]) do
                      {:ok, principal} when not is_nil(principal) ->
                        apply_principal_wrapper(principal_wrapper, principal, claims, sender)

                      {:error, _reason} = rejected ->
                        rejected

                      _other ->
                        {:error, :principal_load_failed}
                    end

                  _missing_subject ->
                    {:error, :principal_load_failed}
                end

              _other ->
                authorization_check_failed(:invalid_revocation_result)
            end
          end)
        rescue
          error -> authorization_exception(error)
        catch
          kind, _reason -> authorization_check_failed(kind)
        end
      end

      if Keyword.keyword?(adapter_options) do
        adapter_options
        |> Keyword.delete(:config)
        |> Keyword.put(:config, attesto_config)
        |> bind_request_callbacks(config_module, phoenix_config)
        |> Keyword.put(:principal, principal)
      else
        raise ArgumentError,
              "attesto_phoenix DPoP.Adapter.protected_resource_opts/1 must return a keyword list"
      end
    else
      raise ArgumentError,
            "attesto_phoenix with Config.from_otp_app/1, Config.to_attesto_config/1, " <>
              "Config.load_principal_fun/1, Config.with_request_config/2, " <>
              "DPoP.Adapter.protected_resource_opts/1, " <>
              "ProtectedResource.access_token_revoked?/2, and Callback.invoke/2 are required " <>
              "for automatic protected-resource config reuse"
    end
  end

  def protected_resource_options(otp_app, _opts) when is_atom(otp_app),
    do: raise(ArgumentError, "protected-resource options must be a keyword list")

  def protected_resource_options(_otp_app, _opts),
    do: raise(ArgumentError, "otp_app must be an atom")

  defp validate_protected_resource_options!(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "protected-resource options must be a keyword list")

    keys = Keyword.keys(opts)

    if keys != Enum.uniq(keys),
      do: raise(ArgumentError, "protected-resource options must not contain duplicate keys")

    unknown = keys -- [:principal]

    if unknown != [],
      do:
        raise(
          ArgumentError,
          "unknown protected-resource option(s): #{inspect(Enum.uniq(unknown))}"
        )

    case Keyword.get(opts, :principal) do
      nil ->
        :ok

      callback ->
        unless HostCallback.valid?(callback, 3),
          do: raise(ArgumentError, ":principal must be a supported three-argument callback")
    end
  end

  defp apply_principal_wrapper(nil, principal, _claims, _sender), do: {:ok, principal}

  defp apply_principal_wrapper(callback, principal, claims, sender) do
    case HostCallback.invoke(callback, [principal, claims, sender]) do
      {:ok, final_principal} when not is_nil(final_principal) -> {:ok, final_principal}
      {:error, _reason} = rejected -> rejected
      _other -> {:error, :principal_wrapper_failed}
    end
  end

  # AttestoPhoenix's stores intentionally resolve the current Repo and schema
  # prefix from request-local configuration. Protected-resource options may be
  # constructed for a named profile and invoked later or across requests, so
  # every callback must install that profile for the duration of its
  # invocation.
  defp bind_request_callbacks(options, config_module, phoenix_config) do
    validate_adapter_callbacks!(options)

    options
    |> bind_request_callback(:replay_check, 2, config_module, phoenix_config)
    |> bind_request_callback(:nonce_check, 1, config_module, phoenix_config)
    |> bind_request_callback(:nonce_issue, 0, config_module, phoenix_config)
    |> bind_request_callback(:cert_der, 1, config_module, phoenix_config)
    |> bind_request_callback(:htu, 1, config_module, phoenix_config)
  end

  defp validate_adapter_callbacks!(options) do
    for {key, arity} <- [replay_check: 2, nonce_check: 1, nonce_issue: 0, cert_der: 1, htu: 1] do
      case Keyword.fetch(options, key) do
        {:ok, callback} when is_function(callback, arity) ->
          :ok

        {:ok, _callback} ->
          raise ArgumentError,
                "attesto_phoenix adapter #{key} callback must be a function of arity #{arity}"

        :error ->
          :ok
      end
    end
  end

  defp bind_request_callback(options, key, arity, config_module, phoenix_config) do
    case Keyword.fetch(options, key) do
      {:ok, callback} ->
        Keyword.put(
          options,
          key,
          request_callback(callback, arity, config_module, phoenix_config)
        )

      :error ->
        options
    end
  end

  defp request_callback(callback, 0, config_module, phoenix_config) do
    fn ->
      with_request_config(config_module, phoenix_config, fn ->
        apply(callback, [])
      end)
    end
  end

  defp request_callback(callback, 1, config_module, phoenix_config) do
    fn argument ->
      with_request_config(config_module, phoenix_config, fn ->
        apply(callback, [argument])
      end)
    end
  end

  defp request_callback(callback, 2, config_module, phoenix_config) do
    fn first, second ->
      with_request_config(config_module, phoenix_config, fn ->
        apply(callback, [first, second])
      end)
    end
  end

  defp with_request_config(config_module, phoenix_config, fun),
    do: apply(config_module, :with_request_config, [phoenix_config, fun])

  defp authorization_exception(%{__struct__: module} = exception) do
    if transient_storage_exception?(exception) do
      Telemetry.execute(
        [:auth, :principal_unavailable],
        %{count: 1},
        %{category: :principal_policy, error: :exception, exception: module}
      )

      {:error, {:temporarily_unavailable, module}}
    else
      authorization_check_failed(:exception, %{exception: module})
    end
  end

  defp transient_storage_exception?(%{__struct__: DBConnection.ConnectionError}), do: true

  defp transient_storage_exception?(%{__struct__: Postgrex.Error, postgres: %{pg_code: code}})
       when is_binary(code),
       do: String.starts_with?(code, "08") or code in ["57P01", "57P02", "57P03"]

  defp transient_storage_exception?(_exception), do: false

  defp authorization_check_failed(error, metadata \\ %{}) do
    Telemetry.execute(
      [:auth, :policy_failure],
      %{count: 1},
      Map.merge(%{category: :principal_policy, error: error}, metadata)
    )

    {:error, :authorization_check_failed}
  end
end
