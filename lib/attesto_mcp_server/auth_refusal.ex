defmodule AttestoMCP.Server.AuthRefusal do
  @moduledoc false
  # Privacy-safe refusal diagnostics for `[:attesto_mcp_server, :auth, :refusal]`.
  #
  # Classifies resource-server authentication and scope refusals onto a bounded
  # reason set and attaches sanitized `client_id` and `token_age_seconds` only
  # when cryptographic signature verification succeeded and a later claim,
  # revocation, or scope check failed. Never stores or emits raw tokens,
  # secrets, arbitrary claims, raw exceptions, or stack traces.

  import Plug.Conn, only: [get_req_header: 2, put_private: 3]

  alias Attesto.{NumericDate, ResourceContext, Token}
  alias AttestoMCP.Server.AuthOutcome

  @diagnostic_process_key :attesto_mcp_server_auth_refusal_capture
  @diagnostic_private_key :attesto_mcp_server_auth_refusal_diagnostics
  @error_assign :attesto_mcp_oauth_error
  @default_claims_key :attesto_mcp_claims
  @max_client_id_bytes 256
  @future_iat_skew_seconds NumericDate.default_clock_skew_seconds()

  @type reason ::
          :missing
          | :malformed
          | :expired
          | :audience_mismatch
          | :issuer_mismatch
          | :revoked
          | :signature_invalid
          | :insufficient_scope

  @reasons [
    :missing,
    :malformed,
    :expired,
    :audience_mismatch,
    :issuer_mismatch,
    :revoked,
    :signature_invalid,
    :insufficient_scope
  ]

  @sender_constraint_errors [
    :dpop_proof_required,
    :dpop_binding_mismatch,
    :dpop_proof_unexpected,
    :mtls_cert_required,
    :mtls_binding_mismatch,
    :mtls_cert_unexpected
  ]

  @post_signature_malformed_errors [
    :invalid_claims,
    :invalid_principal,
    :invalid_typ,
    :unexpected_typ,
    :unsupported_confirmation
  ]

  @doc "The bounded set of refusal reasons emitted on `[:attesto_mcp_server, :auth, :refusal]`."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc "Executes an authentication call while capturing bounded per-request refusal diagnostics."
  @spec capture((-> result)) :: {result, map()} when result: var
  def capture(fun) when is_function(fun, 0) do
    previous = Process.put(@diagnostic_process_key, %{})

    try do
      result = fun.()
      captured = Process.get(@diagnostic_process_key, %{})
      {result, if(is_map(captured), do: captured, else: %{})}
    after
      restore_process_key(previous)
    end
  end

  @doc "Wraps `:verify` and optional `:principal` in prepared resource-protection options."
  @spec wrap_boundary_options(keyword(), keyword()) :: keyword()
  def wrap_boundary_options(boundary_opts, auth_opts)
      when is_list(boundary_opts) and is_list(auth_opts) do
    original_verify = Keyword.get(auth_opts, :verify)
    clock_opts = Keyword.take(auth_opts, [:now])

    boundary_opts
    |> Keyword.put(:verify, {__MODULE__, :verify_token, [original_verify, clock_opts]})
    |> maybe_wrap_principal(auth_opts)
  end

  @doc "Escape-safe `:verify` MFA wrapper that preserves verifier behavior and records bounded diagnostics."
  @spec verify_token(term(), term(), keyword(), term(), keyword()) :: term()
  def verify_token(config, token, verify_opts, original_verify, clock_opts) do
    result = invoke_verifier(original_verify, config, token, verify_opts)
    record_verifier_result(result, config, token, clock_opts)
    result
  end

  @doc "Escape-safe `:principal` MFA wrapper that preserves principal behavior and observes revocation."
  @spec invoke_principal(map(), map(), term()) :: term()
  def invoke_principal(claims, sender, original_principal) do
    result = ResourceContext.invoke(original_principal, [claims, sender])
    record_principal_result(result)
    result
  end

  @doc "Attaches finalized refusal diagnostics onto a halted authentication connection."
  @spec attach(Plug.Conn.t(), Plug.Conn.t(), keyword(), map()) :: Plug.Conn.t()
  def attach(%Plug.Conn{} = auth_conn, %Plug.Conn{} = original_conn, auth_opts, captured)
      when is_list(auth_opts) and is_map(captured) do
    put_private(
      auth_conn,
      @diagnostic_private_key,
      build(auth_conn, original_conn, auth_opts, captured)
    )
  end

  @doc "Reads finalized refusal diagnostics attached to a halted connection."
  @spec metadata(Plug.Conn.t()) :: map()
  def metadata(%Plug.Conn{private: private}) do
    case Map.get(private, @diagnostic_private_key) do
      diagnostics when is_map(diagnostics) -> diagnostics
      _other -> %{}
    end
  end

  @doc "Builds refusal diagnostics for a post-authentication `403 insufficient_scope` rejection."
  @spec insufficient_scope(Plug.Conn.t(), keyword()) :: map()
  def insufficient_scope(%Plug.Conn{} = conn, auth_opts) when is_list(auth_opts) do
    claims = canonical_or_configured_claims(conn, auth_opts)

    %{reason: :insufficient_scope}
    |> Map.merge(verified_attribution(claims, Keyword.take(auth_opts, [:now])))
  end

  @doc "Builds bounded, privacy-safe refusal metadata from a halted authentication result."
  @spec build(Plug.Conn.t(), Plug.Conn.t(), keyword(), map()) :: map()
  def build(%Plug.Conn{} = auth_conn, %Plug.Conn{} = original_conn, auth_opts, captured)
      when is_list(auth_opts) and is_map(captured) do
    outcome = AuthOutcome.refusal(auth_conn)
    error_body = Map.get(auth_conn.assigns, @error_assign)
    clock_opts = Keyword.take(auth_opts, [:now])

    cond do
      outage_or_failure?(outcome, auth_conn.status, captured) ->
        %{}

      Map.get(captured, :principal_result) == :revoked ->
        %{reason: :revoked}
        |> Map.merge(verified_conn_attribution(auth_conn, auth_opts, captured, clock_opts))

      Map.get(captured, :principal_result) == :rejected or outcome == :policy_rejected ->
        %{}

      outcome in [:dpop_replay, :dpop_nonce_required, :invalid_dpop_proof] ->
        %{}

      outcome == :step_up_required ->
        verified_conn_attribution(auth_conn, auth_opts, captured, clock_opts)

      Map.has_key?(captured, :verifier_result) ->
        verifier_diagnostics(
          Map.get(captured, :verifier_result),
          outcome,
          error_body,
          captured
        )

      true ->
        pre_verifier_diagnostics(auth_conn, original_conn, auth_opts, error_body)
    end
  end

  @doc "Sanitizes a verified `client_id` claim for telemetry metadata."
  @spec sanitize_client_id(term()) :: {:ok, String.t()} | :error
  def sanitize_client_id(value)
      when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= @max_client_id_bytes do
    if String.valid?(value) and valid_identifier?(value),
      do: {:ok, value},
      else: :error
  end

  def sanitize_client_id(_value), do: :error

  @doc "Computes a non-negative `token_age_seconds` from a verified `iat` claim."
  @spec token_age_seconds(term(), keyword()) :: {:ok, non_neg_integer()} | :error
  def token_age_seconds(claims, clock_opts \\ [])

  def token_age_seconds(%{"iat" => iat}, clock_opts)
      when is_integer(iat) and iat >= 0 and is_list(clock_opts) do
    now = NumericDate.now(clock_opts, default: :system, invalid_override: :fallback)

    cond do
      iat <= now -> {:ok, now - iat}
      iat <= now + @future_iat_skew_seconds -> {:ok, 0}
      true -> :error
    end
  end

  def token_age_seconds(_claims, _clock_opts), do: :error

  @doc "Extracts sanitized `client_id` and `token_age_seconds` from verified claims."
  @spec verified_attribution(term(), keyword()) :: map()
  def verified_attribution(claims, clock_opts \\ []) when is_list(clock_opts) do
    if is_map(claims) and not is_struct(claims) do
      %{}
      |> maybe_put_client_id(Map.get(claims, "client_id"))
      |> maybe_put_token_age(claims, clock_opts)
    else
      %{}
    end
  end

  defp maybe_wrap_principal(boundary_opts, auth_opts) do
    case Keyword.get(auth_opts, :principal) do
      nil ->
        boundary_opts

      original_principal ->
        Keyword.put(
          boundary_opts,
          :principal,
          {__MODULE__, :invoke_principal, [original_principal]}
        )
    end
  end

  defp invoke_verifier(nil, config, token, verify_opts),
    do: Token.verify(config, token, verify_opts)

  defp invoke_verifier(fun, config, token, verify_opts) when is_function(fun, 3),
    do: fun.(config, token, verify_opts)

  defp invoke_verifier({module, fun}, config, token, verify_opts)
       when is_atom(module) and is_atom(fun),
       do: apply(module, fun, [config, token, verify_opts])

  defp invoke_verifier({module, fun, extra}, config, token, verify_opts)
       when is_atom(module) and is_atom(fun) and is_list(extra),
       do: apply(module, fun, [config, token, verify_opts | extra])

  defp invoke_verifier(other, _config, _token, _verify_opts) do
    raise ArgumentError,
          "Attesto.Plug.Authenticate :verify must be a 3-arity function or MFA tuple; " <>
            "got #{inspect(other)}"
  end

  defp record_verifier_result({:ok, claims}, _config, _token, clock_opts)
       when is_map(claims) and not is_struct(claims) do
    update_capture(fn captured ->
      captured
      |> Map.put(:verifier_result, :ok)
      |> Map.put(:signed_attribution, verified_attribution(claims, clock_opts))
    end)
  end

  defp record_verifier_result({:error, reason}, config, token, clock_opts) do
    {classification, peek_signed?} = classify_verifier_error(reason)

    attribution =
      if peek_signed? do
        peek_verified_attribution(config, token, clock_opts)
      else
        %{}
      end

    update_capture(fn captured ->
      captured
      |> Map.put(:verifier_result, {:error, classification})
      |> maybe_put_signed_attribution(attribution)
    end)
  end

  defp record_verifier_result(_other, _config, _token, _clock_opts), do: :ok

  defp record_principal_result({:ok, _principal}) do
    update_capture(&Map.put(&1, :principal_result, :ok))
  end

  defp record_principal_result({:error, reason}) when reason in [:revoked, :token_revoked] do
    update_capture(&Map.put(&1, :principal_result, :revoked))
  end

  defp record_principal_result({:error, {:temporarily_unavailable, _reason}}) do
    update_capture(&Map.put(&1, :principal_result, :unavailable))
  end

  defp record_principal_result(_rejected) do
    update_capture(&Map.put(&1, :principal_result, :rejected))
  end

  defp classify_verifier_error(reason) when reason in [:expired, :token_expired],
    do: {:expired, true}

  defp classify_verifier_error(reason) when reason in [:invalid_audience, :audience_mismatch],
    do: {:audience_mismatch, true}

  defp classify_verifier_error(reason) when reason in [:invalid_issuer, :issuer_mismatch],
    do: {:issuer_mismatch, true}

  defp classify_verifier_error(reason) when reason in [:revoked, :token_revoked],
    do: {:revoked, true}

  defp classify_verifier_error(:insufficient_scope), do: {:insufficient_scope, true}

  defp classify_verifier_error(reason) when reason in [:invalid_signature, :signature_invalid],
    do: {:signature_invalid, false}

  defp classify_verifier_error(reason)
       when reason in [:invalid_token, :malformed, :unsupported_critical_header],
       do: {:malformed, false}

  defp classify_verifier_error(reason) when reason in @post_signature_malformed_errors,
    do: {:malformed_claims, true}

  defp classify_verifier_error(reason) when reason in [:not_yet_valid, :token_not_yet_valid],
    do: {:not_yet_valid, true}

  defp classify_verifier_error(reason) when reason in @sender_constraint_errors,
    do: {:sender_constraint_mismatch, true}

  defp classify_verifier_error({:temporarily_unavailable, _reason}), do: {:unavailable, false}
  defp classify_verifier_error({:jwks_refresh_failed, _reason}), do: {:unavailable, false}
  defp classify_verifier_error(_other), do: {:other, false}

  defp peek_verified_attribution(%Attesto.Config{} = config, token, clock_opts)
       when is_binary(token) do
    case Token.peek_signed_claims(config, token) do
      {:ok, signed_claims} -> verified_attribution(signed_claims, clock_opts)
      {:error, _reason} -> %{}
    end
  rescue
    _error -> %{}
  catch
    _kind, _reason -> %{}
  end

  defp peek_verified_attribution(_config, _token, _clock_opts), do: %{}

  defp outage_or_failure?(outcome, status, captured) do
    status == 503 or
      outcome in [:verifier_unavailable, :principal_unavailable, :verifier_failure] or
      Map.get(captured, :verifier_result) == {:error, :unavailable} or
      Map.get(captured, :principal_result) == :unavailable
  end

  defp verifier_diagnostics({:error, reason}, _outcome, _error_body, captured)
       when reason in [
              :expired,
              :audience_mismatch,
              :issuer_mismatch,
              :revoked,
              :insufficient_scope
            ] do
    %{reason: reason}
    |> Map.merge(Map.get(captured, :signed_attribution, %{}))
  end

  defp verifier_diagnostics({:error, :signature_invalid}, _outcome, _error_body, _captured),
    do: %{reason: :signature_invalid}

  defp verifier_diagnostics({:error, :malformed}, _outcome, _error_body, _captured),
    do: %{reason: :malformed}

  defp verifier_diagnostics({:error, :malformed_claims}, _outcome, _error_body, captured) do
    %{reason: :malformed}
    |> Map.merge(Map.get(captured, :signed_attribution, %{}))
  end

  defp verifier_diagnostics({:error, class}, _outcome, _error_body, captured)
       when class in [:not_yet_valid, :sender_constraint_mismatch] do
    Map.get(captured, :signed_attribution, %{})
  end

  defp verifier_diagnostics(:ok, outcome, error_body, captured) do
    attribution = Map.get(captured, :signed_attribution, %{})

    cond do
      match?(%{"error_description" => "unsupported_confirmation"}, error_body) ->
        Map.put(attribution, :reason, :malformed)

      outcome == :sender_constraint_mismatch ->
        attribution

      true ->
        %{}
    end
  end

  defp verifier_diagnostics(_result, _outcome, _error_body, _captured), do: %{}

  defp pre_verifier_diagnostics(auth_conn, original_conn, auth_opts, error_body) do
    cond do
      match?(
        %{"error" => "invalid_token", "error_description" => "malformed Authorization header"},
        error_body
      ) ->
        %{reason: :malformed}

      missing_or_malformed_authorization?(auth_conn.status, error_body) ->
        if credential_presented?(original_conn, auth_opts),
          do: %{reason: :malformed},
          else: %{reason: :missing}

      true ->
        %{}
    end
  end

  defp missing_or_malformed_authorization?(
         401,
         %{
           "error" => "invalid_token",
           "error_description" => "missing or malformed Authorization header"
         }
       ),
       do: true

  defp missing_or_malformed_authorization?(401, body) when is_map(body) and map_size(body) == 0,
    do: true

  defp missing_or_malformed_authorization?(_status, _body), do: false

  defp credential_presented?(conn, auth_opts) do
    get_req_header(conn, "authorization") != [] or
      form_body_access_token_presented?(conn, auth_opts)
  end

  defp form_body_access_token_presented?(
         %Plug.Conn{method: "POST", body_params: %{"access_token" => token}} = conn,
         auth_opts
       )
       when is_binary(token) do
    body_enabled? =
      auth_opts
      |> Keyword.get(:bearer_methods, [:header])
      |> List.wrap()
      |> Enum.any?(&(&1 in [:body, "body"]))

    body_enabled? and form_urlencoded?(conn)
  end

  defp form_body_access_token_presented?(_conn, _auth_opts), do: false

  defp form_urlencoded?(conn) do
    conn
    |> get_req_header("content-type")
    |> Enum.any?(fn value ->
      value
      |> String.downcase()
      |> String.starts_with?("application/x-www-form-urlencoded")
    end)
  end

  defp verified_conn_attribution(conn, auth_opts, captured, clock_opts) do
    case Map.get(captured, :signed_attribution) do
      attribution when is_map(attribution) and map_size(attribution) > 0 ->
        attribution

      _empty ->
        conn
        |> canonical_or_configured_claims(auth_opts)
        |> verified_attribution(clock_opts)
    end
  end

  defp canonical_or_configured_claims(conn, auth_opts) do
    configured_key = Keyword.get(auth_opts, :claims_key, @default_claims_key)

    case Map.get(conn.assigns, @default_claims_key) do
      claims when is_map(claims) -> claims
      _other -> Map.get(conn.assigns, configured_key)
    end
  end

  defp maybe_put_signed_attribution(captured, attribution)
       when is_map(attribution) and map_size(attribution) > 0 do
    Map.put(captured, :signed_attribution, attribution)
  end

  defp maybe_put_signed_attribution(captured, _empty), do: captured

  defp maybe_put_client_id(metadata, value) do
    case sanitize_client_id(value) do
      {:ok, client_id} -> Map.put(metadata, :client_id, client_id)
      :error -> metadata
    end
  end

  defp maybe_put_token_age(metadata, claims, clock_opts) do
    case token_age_seconds(claims, clock_opts) do
      {:ok, age} -> Map.put(metadata, :token_age_seconds, age)
      :error -> metadata
    end
  end

  defp valid_identifier?(value) do
    String.trim(value) != "" and no_control_characters?(value)
  end

  defp no_control_characters?(<<>>), do: true

  defp no_control_characters?(<<codepoint::utf8, rest::binary>>) do
    if control_codepoint?(codepoint),
      do: false,
      else: no_control_characters?(rest)
  end

  defp no_control_characters?(_invalid), do: false

  defp control_codepoint?(cp) when cp < 0x20, do: true
  defp control_codepoint?(cp) when cp >= 0x7F and cp <= 0x9F, do: true
  defp control_codepoint?(0x2028), do: true
  defp control_codepoint?(0x2029), do: true
  defp control_codepoint?(_cp), do: false

  defp update_capture(fun) when is_function(fun, 1) do
    case Process.get(@diagnostic_process_key) do
      captured when is_map(captured) ->
        Process.put(@diagnostic_process_key, fun.(captured))
        :ok

      _inactive ->
        :ok
    end
  end

  defp restore_process_key(nil), do: Process.delete(@diagnostic_process_key)
  defp restore_process_key(previous), do: Process.put(@diagnostic_process_key, previous)
end
