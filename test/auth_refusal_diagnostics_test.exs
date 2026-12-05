defmodule AttestoMCP.Server.AuthRefusalDiagnosticsTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Attesto.JWS
  alias AttestoMCP.Server
  alias AttestoMCP.Server.{AuthRefusal, Telemetry}
  alias AttestoMCP.Test.Factory

  @resource "https://mcp.example.com/mcp"
  @version "2026-07-28"
  @refusal_event [:attesto_mcp_server, :auth, :refusal]
  @auth_stop_event [:attesto_mcp_server, :auth, :authenticate, :stop]
  @policy_failure_event [:attesto_mcp_server, :auth, :policy_failure]
  @principal_unavailable_event [:attesto_mcp_server, :auth, :principal_unavailable]
  @allowed_refusal_keys MapSet.new([
                          :category,
                          :transport,
                          :reason,
                          :client_id,
                          :token_age_seconds,
                          :mount
                        ])
  @bounded_reasons MapSet.new([
                     :missing,
                     :malformed,
                     :expired,
                     :audience_mismatch,
                     :issuer_mismatch,
                     :revoked,
                     :signature_invalid,
                     :insufficient_scope
                   ])

  defmodule Callbacks do
    @moduledoc false
    def static_config, do: Factory.config()
    def noop_verify(config, token, opts), do: Attesto.Token.verify(config, token, opts)
    def ok_principal(claims, _sender), do: {:ok, %{sub: claims["sub"]}}
    def mfa_verify(_config, _token, _opts, error), do: {:error, error}
    def mfa_principal(_claims, _sender, error), do: {:error, error}
    def resolve_auth(config), do: [config: config, resource: "https://mcp.example.com/mcp"]
    def missing_credential(_conn), do: :missing
    def raise_credential(_conn), do: raise("credential-secret-boom")
    def deny_mount(_context), do: false
    def raise_mount(_context), do: raise("mount-policy-private-error")
  end

  setup do
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          @refusal_event,
          @auth_stop_event,
          @policy_failure_event,
          @principal_unavailable_event
        ],
        &__MODULE__.handle_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, server} =
      DynamicSupervisor.start_child(
        AttestoMCP.Server.DynamicSupervisor,
        {Server, [telemetry_metadata: %{mount: "primary"}]}
      )

    on_exit(fn ->
      DynamicSupervisor.terminate_child(AttestoMCP.Server.DynamicSupervisor, server)
    end)

    {:ok, server: server, config: Factory.config()}
  end

  def handle_event(event, measurements, metadata, owner) do
    send(owner, {:refusal_diag_event, event, measurements, metadata})
  end

  defp init_plug(server, config, auth_extra \\ [], plug_extra \\ []) do
    Server.Plug.init(
      [
        server: server,
        path: "/mcp",
        auth: [config: config, resource: @resource] ++ auth_extra
      ] ++ plug_extra
    )
  end

  defp mcp_request(method \\ "tools/list") do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => %{
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => @version,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    conn(:post, "/mcp", Jason.encode!(payload))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", method)
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  defp mint_token(config, opts) do
    client_id = Keyword.get(opts, :client_id, "client-diag-1")
    extra_claims = Keyword.get(opts, :extra_claims, %{})
    scopes = Keyword.get(opts, :scopes, AttestoMCP.Scopes.all())
    sub = Keyword.get(opts, :sub, "usr_sensitive_subject")

    claims =
      case client_id do
        :omit -> extra_claims
        value -> Map.put(extra_claims, "client_id", value)
      end

    principal = %{
      claims: claims,
      kind: "user",
      scopes: scopes,
      sub: sub
    }

    mint_opts = Keyword.drop(opts, [:client_id, :extra_claims, :scopes, :sub])
    {:ok, token} = Attesto.Token.mint(config, principal, mint_opts)
    token.access_token
  end

  defp sign_raw_claims(config, claims, header_opts \\ [typ: "at+jwt"]) do
    JWS.sign_current(Attesto.Config.access_token_keystore(config), claims, header_opts)
  end

  defp sign_with_untrusted_key(claims) do
    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    header = %{"alg" => "RS256", "kid" => "untrusted-kid", "typ" => "at+jwt"}
    {_jws, compact} = JOSE.JWT.sign(jwk, header, claims) |> JOSE.JWS.compact()
    compact
  end

  defp valid_base_claims(config, now, overrides) do
    %{
      "aud" => @resource,
      "client_id" => "client-diag-1",
      "exp" => now + 600,
      "iat" => now - 60,
      "iss" => config.issuer,
      "jti" => "jti-" <> Integer.to_string(System.unique_integer([:positive])),
      config.principal_kind_claim => "user",
      "scope" => Enum.join(AttestoMCP.Scopes.all(), " "),
      "sub" => "usr_sensitive_subject",
      "typ" => "access"
    }
    |> Map.merge(overrides)
  end

  defp assert_refusal(expected_fields) do
    assert_receive {:refusal_diag_event, @refusal_event, %{count: 1}, metadata}
    assert MapSet.subset?(MapSet.new(Map.keys(metadata)), @allowed_refusal_keys)

    if Map.has_key?(metadata, :reason) do
      assert MapSet.member?(@bounded_reasons, metadata.reason),
             "unexpected refusal reason: #{inspect(metadata.reason)}"
    end

    assert metadata.transport == :http

    for {key, value} <- expected_fields do
      assert Map.fetch(metadata, key) == {:ok, value},
             "expected #{inspect(key)} == #{inspect(value)}, got #{inspect(metadata)}"
    end

    metadata
  end

  defp assert_no_attribution(metadata) do
    refute Map.has_key?(metadata, :client_id)
    refute Map.has_key?(metadata, :token_age_seconds)
  end

  defp assert_no_leaks(metadata, forbidden_values) do
    rendered = inspect(metadata)

    for value <- forbidden_values do
      refute rendered =~ value, "metadata leaked #{inspect(value)}: #{rendered}"
    end
  end

  describe "missing and malformed credentials" do
    test "missing Authorization header emits reason: :missing without attribution", %{
      server: server,
      config: config
    } do
      plug = init_plug(server, config)
      response = mcp_request() |> Server.Plug.call(plug)

      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")

      assert challenge =~
               ~s(resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp")

      metadata =
        assert_refusal(category: :invalid_credentials, reason: :missing, mount: "primary")

      assert_no_attribution(metadata)

      {:ok, secondary_server} =
        DynamicSupervisor.start_child(
          AttestoMCP.Server.DynamicSupervisor,
          {Server, [telemetry_metadata: %{mount: "secondary"}]}
        )

      on_exit(fn ->
        DynamicSupervisor.terminate_child(AttestoMCP.Server.DynamicSupervisor, secondary_server)
      end)

      secondary_response = mcp_request() |> Server.Plug.call(init_plug(secondary_server, config))
      assert secondary_response.status == 401

      secondary_metadata =
        assert_refusal(category: :invalid_credentials, reason: :missing, mount: "secondary")

      assert_no_attribution(secondary_metadata)
    end

    test "bare_bearer missing credentials challenge emits reason: :missing", %{
      server: server,
      config: config
    } do
      plug = init_plug(server, config, missing_credentials_challenge: :bare_bearer)
      response = mcp_request() |> Server.Plug.call(plug)

      assert response.status == 401
      metadata = assert_refusal(category: :invalid_credentials, reason: :missing)
      assert_no_attribution(metadata)
    end

    test "credential_from_conn returning :missing emits reason: :missing", %{
      server: server,
      config: config
    } do
      plug = init_plug(server, config, credential_from_conn: &Callbacks.missing_credential/1)
      response = mcp_request() |> Server.Plug.call(plug)

      assert response.status == 401
      metadata = assert_refusal(category: :invalid_credentials, reason: :missing)
      assert_no_attribution(metadata)
    end

    test "malformed Authorization headers emit reason: :malformed without attribution", %{
      server: server,
      config: config
    } do
      plug = init_plug(server, config)

      for headers <- [
            [{"authorization", "Basic dXNlcjpwYXNz"}],
            [{"authorization", "Bearer "}],
            [{"authorization", "Bearer"}],
            [{"authorization", "garbage"}],
            [{"authorization", "Bearer one"}, {"authorization", "Bearer two"}]
          ] do
        conn =
          Enum.reduce(headers, mcp_request(), fn {k, v}, acc ->
            %{acc | req_headers: acc.req_headers ++ [{k, v}]}
          end)

        response = Server.Plug.call(conn, plug)
        assert response.status == 401
        metadata = assert_refusal(category: :invalid_credentials, reason: :malformed)
        assert_no_attribution(metadata)
        assert_no_leaks(metadata, ["dXNlcjpwYXNz", "garbage"])
      end
    end

    test "malformed JWT payloads emit reason: :malformed without attribution", %{
      server: server,
      config: config
    } do
      plug = init_plug(server, config)

      padded_header = Base.url_encode64(~s({"alg":"RS256"}), padding: true)
      padded_jwt = padded_header <> ".e30=.sig"

      crit_header =
        Base.url_encode64(~s({"alg":"RS256","crit":["exp"]}), padding: false)

      crit_payload =
        Base.url_encode64(~s({"client_id":"untrusted-crit","iat":1700000000}), padding: false)

      crit_jwt = crit_header <> "." <> crit_payload <> ".AAAA"

      for bad_token <- ["not.a.jwt", "only-one-part", padded_jwt, crit_jwt] do
        response = mcp_request() |> bearer(bad_token) |> Server.Plug.call(plug)
        assert response.status == 401
        metadata = assert_refusal(category: :invalid_credentials, reason: :malformed)
        assert_no_attribution(metadata)
        assert_no_leaks(metadata, [bad_token, "untrusted-crit"])
      end
    end
  end

  describe "signature invalid refusals" do
    test "wrong signing key emits reason: :signature_invalid and omits attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)

      forged =
        config
        |> valid_base_claims(now, %{
          "client_id" => "attacker-client",
          "iat" => now - 30,
          "secret" => "forged-secret"
        })
        |> sign_with_untrusted_key()

      response = mcp_request() |> bearer(forged) |> Server.Plug.call(init_plug(server, config))

      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")

      metadata = assert_refusal(category: :invalid_credentials, reason: :signature_invalid)
      assert_no_attribution(metadata)
      assert_no_leaks(metadata, [forged, "attacker-client", "forged-secret"])
    end

    test "cross-issuer token signed with an untrusted key reports :signature_invalid, not :issuer_mismatch",
         %{
           server: server,
           config: config
         } do
      now = System.os_time(:second)

      foreign =
        config
        |> valid_base_claims(now, %{
          "iss" => "https://untrusted-issuer.example",
          "client_id" => "foreign-client"
        })
        |> sign_with_untrusted_key()

      response = mcp_request() |> bearer(foreign) |> Server.Plug.call(init_plug(server, config))
      assert response.status == 401

      metadata = assert_refusal(category: :invalid_credentials, reason: :signature_invalid)
      assert_no_attribution(metadata)
      assert_no_leaks(metadata, [foreign, "foreign-client", "untrusted-issuer.example"])
    end

    test "tampered payload emits reason: :signature_invalid and omits attribution", %{
      server: server,
      config: config
    } do
      valid = mint_token(config, client_id: "real-client")
      [header, _payload, sig] = String.split(valid, ".")

      tampered_payload =
        Jason.encode!(%{
          "client_id" => "spoofed-client",
          "iat" => System.os_time(:second) - 10,
          "exp" => System.os_time(:second) + 600,
          "sub" => "usr_123"
        })
        |> Base.url_encode64(padding: false)

      tampered = Enum.join([header, tampered_payload, sig], ".")

      response = mcp_request() |> bearer(tampered) |> Server.Plug.call(init_plug(server, config))
      assert response.status == 401

      metadata = assert_refusal(category: :invalid_credentials, reason: :signature_invalid)
      assert_no_attribution(metadata)
      assert_no_leaks(metadata, [tampered, "spoofed-client", "real-client"])
    end

    test "alg=none unsecured JWT emits reason: :signature_invalid and omits attribution", %{
      server: server,
      config: config
    } do
      header = Base.url_encode64(~s({"alg":"none","typ":"at+jwt"}), padding: false)

      payload =
        Jason.encode!(%{
          "client_id" => "alg-none-client",
          "iat" => System.os_time(:second) - 15
        })
        |> Base.url_encode64(padding: false)

      unsecured = header <> "." <> payload <> "."

      response = mcp_request() |> bearer(unsecured) |> Server.Plug.call(init_plug(server, config))
      assert response.status == 401

      metadata = assert_refusal(category: :invalid_credentials, reason: :signature_invalid)
      assert_no_attribution(metadata)
      assert_no_leaks(metadata, [unsecured, "alg-none-client"])
    end
  end

  describe "post-signature claim, revocation, and scope refusals" do
    test "expired signed token emits :expired with client_id and token_age_seconds", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)

      token =
        mint_token(config,
          client_id: "client-expired",
          sub: "usr_private_expired",
          now: now - 3_600,
          lifetime: 60,
          extra_claims: %{"secret_note" => "do-not-log"}
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(init_plug(server, config))

      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")
      assert challenge =~ ~s(error_description="expired")

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :expired,
          client_id: "client-expired"
        )

      assert is_integer(metadata.token_age_seconds)
      assert metadata.token_age_seconds in 3_595..3_605
      assert_no_leaks(metadata, [token, "usr_private_expired", "do-not-log"])
    end

    test "wrong audience signed token emits :audience_mismatch with attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)

      token =
        mint_token(config,
          client_id: "client-aud",
          audience: "https://other.example/api",
          now: now - 120
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(init_plug(server, config))

      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")
      assert challenge =~ ~s(error_description="invalid_audience")

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :audience_mismatch,
          client_id: "client-aud"
        )

      assert metadata.token_age_seconds in 115..125
      assert_no_leaks(metadata, [token, "usr_sensitive_subject"])
    end

    test "wrong issuer signed by trusted key emits :issuer_mismatch with attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      other_issuer_config = %{config | issuer: "https://other-issuer.example"}

      token =
        mint_token(other_issuer_config,
          client_id: "client-iss",
          now: now - 90
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(init_plug(server, config))

      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")
      assert challenge =~ ~s(error_description="invalid_issuer")

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :issuer_mismatch,
          client_id: "client-iss"
        )

      assert metadata.token_age_seconds in 85..95
      assert_no_leaks(metadata, [token, "usr_sensitive_subject", "other-issuer.example"])
    end

    test "revoked signed token via :principal emits :revoked with attribution and keeps wire neutral",
         %{
           server: server,
           config: config
         } do
      now = System.os_time(:second)

      token =
        mint_token(config,
          client_id: "client-revoked",
          now: now - 75,
          extra_claims: %{"secret" => "revoked-secret"}
        )

      plug = init_plug(server, config, principal: fn _claims, _sender -> {:error, :revoked} end)
      response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)

      assert response.status == 401
      assert Jason.decode!(response.resp_body) == %{"error" => "invalid_token"}
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")
      refute challenge =~ "revoked"
      refute challenge =~ "error_description"
      refute challenge =~ "client-revoked"

      assert_receive {:refusal_diag_event, @auth_stop_event, _,
                      %{outcome: :policy_rejected, status: 401}}

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :revoked,
          client_id: "client-revoked"
        )

      assert metadata.token_age_seconds in 70..80
      assert_no_leaks(metadata, [token, "revoked-secret", "usr_sensitive_subject"])
    end

    test "Phoenix protected_resource_options retains attribution on all principal-policy events",
         %{
           server: server,
           config: config
         } do
      modules = [
        AttestoPhoenix.Config,
        AttestoPhoenix.DPoP.Adapter,
        AttestoPhoenix.ProtectedResource,
        AttestoPhoenix.Callback
      ]

      on_exit(fn ->
        for module <- modules do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      Process.put(:diag_test_attesto_config, config)

      Module.create(
        AttestoPhoenix.Config,
        quote do
          def from_otp_app(_), do: :phoenix_cfg
          def to_attesto_config(_), do: Process.get(:diag_test_attesto_config)
          def with_request_config(_, fun), do: fun.()
          def load_principal_fun(_), do: fn _ -> {:ok, :principal} end
        end,
        Macro.Env.location(__ENV__)
      )

      Module.create(
        AttestoPhoenix.DPoP.Adapter,
        quote do
          def protected_resource_opts(_), do: []
        end,
        Macro.Env.location(__ENV__)
      )

      Module.create(
        AttestoPhoenix.ProtectedResource,
        quote do
          def access_token_revoked?(_, _) do
            case Process.get(:diag_test_revocation, :revoked) do
              :revoked -> true
              :invalid -> :invalid
              {:raise, exception} -> raise exception
            end
          end
        end,
        Macro.Env.location(__ENV__)
      )

      Module.create(
        AttestoPhoenix.Callback,
        quote do
          def invoke(fun, args), do: apply(fun, args)
        end,
        Macro.Env.location(__ENV__)
      )

      now = System.os_time(:second)
      token = mint_token(config, client_id: "client-phoenix-revoked", now: now - 80)

      plug =
        Server.Plug.init(
          server: server,
          path: "/mcp",
          resource: @resource,
          auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:diag_app]}
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)

      assert response.status == 401
      assert Jason.decode!(response.resp_body) == %{"error" => "invalid_token"}
      assert [challenge] = get_resp_header(response, "www-authenticate")
      refute challenge =~ "revoked"

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :revoked,
          client_id: "client-phoenix-revoked"
        )

      assert metadata.token_age_seconds in 75..85
      assert_no_leaks(metadata, [token, "usr_sensitive_subject"])

      Process.put(:diag_test_revocation, :invalid)
      invalid_token = mint_token(config, client_id: "client-phoenix-invalid", now: now - 40)
      invalid_response = mcp_request() |> bearer(invalid_token) |> Server.Plug.call(plug)

      assert invalid_response.status == 401

      assert_receive {:refusal_diag_event, @policy_failure_event, %{count: 1},
                      %{
                        category: :principal_policy,
                        error: :invalid_revocation_result,
                        mount: "primary"
                      }}

      assert_receive {:refusal_diag_event, @auth_stop_event, _,
                      %{mount: "primary", outcome: :policy_rejected, status: 401}}

      assert_refusal(category: :invalid_credentials, mount: "primary")

      exception = %DBConnection.ConnectionError{message: "private-database-message"}
      Process.put(:diag_test_revocation, {:raise, exception})
      outage_token = mint_token(config, client_id: "client-phoenix-outage", now: now - 20)
      outage_response = mcp_request() |> bearer(outage_token) |> Server.Plug.call(plug)

      assert outage_response.status == 503

      assert_receive {:refusal_diag_event, @principal_unavailable_event, %{count: 1},
                      outage_metadata}

      assert outage_metadata == %{
               category: :principal_policy,
               error: :exception,
               exception: DBConnection.ConnectionError,
               mount: "primary"
             }

      assert_receive {:refusal_diag_event, @auth_stop_event, _,
                      %{mount: "primary", outcome: :principal_unavailable, status: 503}}

      refusal_metadata = assert_refusal(category: :invalid_credentials, mount: "primary")

      assert_no_leaks(outage_metadata, ["private-database-message", "client-phoenix-outage"])
      assert_no_leaks(refusal_metadata, ["private-database-message", "client-phoenix-outage"])
    end

    test "revoked token via custom :verify attaches attribution only when signature verifies", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      signed = mint_token(config, client_id: "client-verify-revoked", now: now - 50)

      forged =
        config
        |> valid_base_claims(now, %{"client_id" => "forged-verify-revoked", "iat" => now - 50})
        |> sign_with_untrusted_key()

      plug =
        init_plug(server, config, verify: fn _config, _token, _opts -> {:error, :revoked} end)

      signed_response = mcp_request() |> bearer(signed) |> Server.Plug.call(plug)
      assert signed_response.status == 401

      signed_meta =
        assert_refusal(
          category: :invalid_credentials,
          reason: :revoked,
          client_id: "client-verify-revoked"
        )

      assert signed_meta.token_age_seconds in 45..55

      forged_response = mcp_request() |> bearer(forged) |> Server.Plug.call(plug)
      assert forged_response.status == 401
      forged_meta = assert_refusal(category: :invalid_credentials, reason: :revoked)
      assert_no_attribution(forged_meta)
      assert_no_leaks(forged_meta, ["forged-verify-revoked"])
    end

    test "insufficient route scope emits :insufficient_scope with attribution and preserves 403 challenge",
         %{
           server: server,
           config: config
         } do
      now = System.os_time(:second)

      token =
        mint_token(config,
          client_id: "client-scope",
          scopes: [AttestoMCP.Scopes.tools_call()],
          now: now - 45,
          extra_claims: %{"secret_scope_claim" => "hidden-value"}
        )

      plug = init_plug(server, config, claims_key: :host_claims)
      response = mcp_request("tools/list") |> bearer(token) |> Server.Plug.call(plug)

      assert response.status == 403
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="insufficient_scope")
      assert challenge =~ ~s(scope="mcp:tools:read")
      assert Jason.decode!(response.resp_body)["error"]["code"] == -32003

      assert_receive {:refusal_diag_event, @auth_stop_event, _, %{outcome: :ok, binding: :bearer}}

      metadata =
        assert_refusal(
          category: :insufficient_scope,
          reason: :insufficient_scope,
          client_id: "client-scope"
        )

      assert metadata.token_age_seconds in 40..50
      assert_no_leaks(metadata, [token, "hidden-value", "usr_sensitive_subject"])
    end

    test "custom :verify :insufficient_scope preserves :invalid_credentials category and gates attribution",
         %{
           server: server,
           config: config
         } do
      now = System.os_time(:second)
      signed = mint_token(config, client_id: "client-vscope", now: now - 30)

      plug =
        init_plug(server, config,
          verify: fn _config, _token, _opts -> {:error, :insufficient_scope} end,
          required_scopes: [AttestoMCP.Scopes.tools_read()]
        )

      signed_response = mcp_request() |> bearer(signed) |> Server.Plug.call(plug)
      assert signed_response.status == 403

      signed_meta =
        assert_refusal(
          category: :invalid_credentials,
          reason: :insufficient_scope,
          client_id: "client-vscope"
        )

      assert signed_meta.token_age_seconds in 25..35

      unsigned_response = mcp_request() |> bearer("opaque-token") |> Server.Plug.call(plug)
      assert unsigned_response.status == 403

      unsigned_meta = assert_refusal(category: :invalid_credentials, reason: :insufficient_scope)
      assert_no_attribution(unsigned_meta)
    end

    test "post-signature malformed token claims emit :malformed with verified attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)

      refresh_token =
        mint_token(config,
          client_id: "client-refresh-typ",
          typ: "refresh",
          now: now - 60
        )

      response =
        mcp_request() |> bearer(refresh_token) |> Server.Plug.call(init_plug(server, config))

      assert response.status == 401

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :malformed,
          client_id: "client-refresh-typ"
        )

      assert metadata.token_age_seconds in 55..65
    end

    test "include_error_description: false still produces bounded refusal diagnostics while hiding wire descriptions",
         %{
           server: server,
           config: config
         } do
      now = System.os_time(:second)
      plug = init_plug(server, config, include_error_description: false)

      expired = mint_token(config, client_id: "client-nodsc", now: now - 3_600, lifetime: 60)
      response = mcp_request() |> bearer(expired) |> Server.Plug.call(plug)

      assert response.status == 401
      assert Jason.decode!(response.resp_body) == %{"error" => "invalid_token"}
      assert [challenge] = get_resp_header(response, "www-authenticate")
      refute challenge =~ "error_description"

      metadata =
        assert_refusal(
          category: :invalid_credentials,
          reason: :expired,
          client_id: "client-nodsc"
        )

      assert metadata.token_age_seconds in 3_595..3_605
    end
  end

  describe "unmapped refusals, privacy boundaries, and crash isolation" do
    test "non-revocation principal rejection omits reason and attribution", %{
      server: server,
      config: config
    } do
      token = mint_token(config, client_id: "client-loader-fail")

      plug =
        init_plug(server, config,
          principal: fn _claims, _sender -> {:error, :principal_load_failed} end
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)
      assert response.status == 401

      metadata = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(metadata, :reason)
      assert_no_attribution(metadata)
    end

    test "verifier and principal 503 outages omit reason, attribution, and private reasons", %{
      server: server,
      config: config
    } do
      token = mint_token(config, client_id: "client-outage")

      verifier_plug =
        init_plug(server, config,
          verify: fn _, _, _ -> {:error, {:temporarily_unavailable, "db-secret-1"}} end
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(verifier_plug)
      assert response.status == 503
      metadata = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(metadata, :reason)
      assert_no_attribution(metadata)
      assert_no_leaks(metadata, ["db-secret-1", "client-outage"])

      principal_plug =
        init_plug(server, config,
          principal: fn _, _ -> {:error, {:temporarily_unavailable, "db-secret-2"}} end
        )

      response = mcp_request() |> bearer(token) |> Server.Plug.call(principal_plug)
      assert response.status == 503
      metadata = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(metadata, :reason)
      assert_no_attribution(metadata)
      assert_no_leaks(metadata, ["db-secret-2", "client-outage"])
    end

    test "mount policy refusal keeps category: :mount_policy without reason or attribution", %{
      server: server,
      config: config
    } do
      token = mint_token(config, client_id: "client-mount-denied")

      plug =
        init_plug(server, config, [], authorize: &Callbacks.deny_mount/1)

      response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)
      assert response.status == 403
      assert response.resp_body == "forbidden"

      metadata = assert_refusal(category: :mount_policy, mount: "primary")
      refute Map.has_key?(metadata, :reason)
      assert_no_attribution(metadata)
    end

    test "mount policy failures and refusals retain mount telemetry metadata", %{
      server: server,
      config: config
    } do
      token = mint_token(config, client_id: "client-mount-error")

      plug =
        init_plug(server, config, [], authorize: &Callbacks.raise_mount/1)

      response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)
      assert response.status == 403

      assert_receive {:refusal_diag_event, @policy_failure_event, %{count: 1}, policy_metadata}

      assert policy_metadata == %{
               category: :mount_policy,
               error: :error,
               mount: "primary"
             }

      refusal_metadata = assert_refusal(category: :mount_policy, mount: "primary")
      refute Map.has_key?(refusal_metadata, :reason)
      assert_no_attribution(refusal_metadata)
      refute inspect(policy_metadata) =~ "mount-policy-private-error"
    end

    test "sender-constraint mismatch omits unmapped reason and keeps verified attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      jkt = Factory.dpop_jkt(Factory.dpop_jwk())
      token = mint_token(config, client_id: "client-dpop", dpop_jkt: jkt, now: now - 40)

      response = mcp_request() |> bearer(token) |> Server.Plug.call(init_plug(server, config))
      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert String.starts_with?(challenge, "DPoP ")

      metadata = assert_refusal(category: :invalid_credentials, client_id: "client-dpop")
      refute Map.has_key?(metadata, :reason)
      assert metadata.token_age_seconds in 35..45
    end

    test "DPoP proof errors and replay omit unmapped reason and omit attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      jwk = Factory.dpop_jwk()
      jkt = Factory.dpop_jkt(jwk)
      token = mint_token(config, client_id: "client-dpop-proof", dpop_jkt: jkt, now: now - 25)
      {proof, _jkt} = Factory.dpop_proof(token, jwk: jwk, htm: "POST", htu: @resource)

      no_replay_plug = init_plug(server, config)

      response =
        mcp_request()
        |> put_req_header("authorization", "DPoP " <> token)
        |> put_req_header("dpop", proof)
        |> Server.Plug.call(no_replay_plug)

      assert response.status == 401
      meta1 = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(meta1, :reason)
      assert_no_attribution(meta1)

      replay_plug =
        init_plug(server, config, replay_check: fn _key, _ttl -> {:error, :replay} end)

      response2 =
        mcp_request()
        |> put_req_header("authorization", "DPoP " <> token)
        |> put_req_header("dpop", proof)
        |> Server.Plug.call(replay_plug)

      assert response2.status == 401
      meta2 = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(meta2, :reason)
      assert_no_attribution(meta2)

      nonce_plug =
        init_plug(server, config,
          replay_check: fn _key, _ttl -> :ok end,
          nonce_check: fn _nonce -> {:error, :use_dpop_nonce} end,
          nonce_issue: fn -> "fresh-nonce-1" end
        )

      response3 =
        mcp_request()
        |> put_req_header("authorization", "DPoP " <> token)
        |> put_req_header("dpop", proof)
        |> Server.Plug.call(nonce_plug)

      assert response3.status == 401
      assert get_resp_header(response3, "dpop-nonce") == ["fresh-nonce-1"]
      meta3 = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(meta3, :reason)
      assert_no_attribution(meta3)
    end

    test "resolver-backed :auth and MFA :verify/:principal callbacks preserve diagnostics", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      expired = mint_token(config, client_id: "client-resolver", now: now - 3_600, lifetime: 60)

      resolver_plug =
        Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: {Callbacks, :resolve_auth, [config]}
        )

      assert (mcp_request() |> bearer(expired) |> Server.Plug.call(resolver_plug)).status == 401

      resolver_meta =
        assert_refusal(
          category: :invalid_credentials,
          reason: :expired,
          client_id: "client-resolver"
        )

      assert resolver_meta.token_age_seconds in 3_595..3_605

      signed = mint_token(config, client_id: "client-mfa", now: now - 35)

      mfa_verify_plug =
        init_plug(server, config, verify: {Callbacks, :mfa_verify, [:revoked]})

      assert (mcp_request() |> bearer(signed) |> Server.Plug.call(mfa_verify_plug)).status == 401

      mfa_verify_meta =
        assert_refusal(
          category: :invalid_credentials,
          reason: :revoked,
          client_id: "client-mfa"
        )

      assert mfa_verify_meta.token_age_seconds in 30..40

      mfa_principal_plug =
        init_plug(server, config, principal: {Callbacks, :mfa_principal, [:revoked]})

      assert (mcp_request() |> bearer(signed) |> Server.Plug.call(mfa_principal_plug)).status ==
               401

      mfa_principal_meta =
        assert_refusal(
          category: :invalid_credentials,
          reason: :revoked,
          client_id: "client-mfa"
        )

      assert mfa_principal_meta.token_age_seconds in 30..40
    end

    test "RFC 9470 step-up refusal omits unmapped reason and keeps verified attribution", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      token = mint_token(config, client_id: "client-stepup", now: now - 55)
      plug = init_plug(server, config, step_up: [acr_values: ["phr"]])

      response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)
      assert response.status == 401
      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ ~s(error="insufficient_user_authentication")

      metadata = assert_refusal(category: :invalid_credentials, client_id: "client-stepup")
      refute Map.has_key?(metadata, :reason)
      assert metadata.token_age_seconds in 50..60
    end

    test "future nbf and future iat tokens omit unmapped reason and gate token_age_seconds", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      plug = init_plug(server, config)

      future_nbf_claims =
        valid_base_claims(config, now, %{
          "client_id" => "client-nbf",
          "iat" => now - 20,
          "nbf" => now + 600
        })

      future_nbf_token = sign_raw_claims(config, future_nbf_claims)
      response1 = mcp_request() |> bearer(future_nbf_token) |> Server.Plug.call(plug)
      assert response1.status == 401

      meta1 = assert_refusal(category: :invalid_credentials, client_id: "client-nbf")
      refute Map.has_key?(meta1, :reason)
      assert meta1.token_age_seconds in 15..25

      future_iat_claims =
        valid_base_claims(config, now, %{
          "client_id" => "client-future-iat",
          "exp" => now + 7_200,
          "iat" => now + 3_600
        })

      future_iat_token = sign_raw_claims(config, future_iat_claims)
      response2 = mcp_request() |> bearer(future_iat_token) |> Server.Plug.call(plug)
      assert response2.status == 401

      meta2 = assert_refusal(category: :invalid_credentials, client_id: "client-future-iat")
      refute Map.has_key?(meta2, :reason)
      refute Map.has_key?(meta2, :token_age_seconds)
    end

    test "exceptions and arbitrary verifier error terms never leak into refusal metadata", %{
      server: server,
      config: config
    } do
      token = mint_token(config, client_id: "client-crash")

      raising_verify =
        init_plug(server, config, verify: fn _, _, _ -> raise "secret-stack-message" end)

      assert (mcp_request() |> bearer(token) |> Server.Plug.call(raising_verify)).status == 401
      meta1 = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(meta1, :reason)
      assert_no_attribution(meta1)
      assert_no_leaks(meta1, ["secret-stack-message", "RuntimeError", "client-crash"])

      raising_cred =
        init_plug(server, config, credential_from_conn: &Callbacks.raise_credential/1)

      assert (mcp_request() |> Server.Plug.call(raising_cred)).status == 401
      meta2 = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(meta2, :reason)
      assert_no_attribution(meta2)
      assert_no_leaks(meta2, ["credential-secret-boom"])

      raw_error_verify =
        init_plug(server, config, verify: fn _, _, _ -> {:error, "raw-secret-error-text"} end)

      assert (mcp_request() |> bearer(token) |> Server.Plug.call(raw_error_verify)).status == 401
      meta3 = assert_refusal(category: :invalid_credentials)
      refute Map.has_key?(meta3, :reason)
      assert_no_attribution(meta3)
      assert_no_leaks(meta3, ["raw-secret-error-text", "client-crash"])

      assert Process.get(:attesto_mcp_server_auth_refusal_capture) == nil
    end

    test "malicious or missing client_id is omitted while valid token_age_seconds remains", %{
      server: server,
      config: config
    } do
      now = System.os_time(:second)
      plug = init_plug(server, config)

      for bad_client_id <- [
            :omit,
            nil,
            "",
            "   ",
            "client\nforged: true",
            "client\r\nid",
            String.duplicate("a", 257)
          ] do
        claims =
          valid_base_claims(config, now, %{
            "aud" => "https://other.example/api",
            "iat" => now - 100
          })
          |> then(fn map ->
            if bad_client_id == :omit,
              do: Map.delete(map, "client_id"),
              else: Map.put(map, "client_id", bad_client_id)
          end)

        token = sign_raw_claims(config, claims)
        response = mcp_request() |> bearer(token) |> Server.Plug.call(plug)
        assert response.status == 401

        metadata = assert_refusal(category: :invalid_credentials, reason: :audience_mismatch)
        refute Map.has_key?(metadata, :client_id)
        assert metadata.token_age_seconds in 95..105
      end
    end

    test "compile-time escape safety holds for remote MFA/capture callbacks", %{server: server} do
      state =
        Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: &Callbacks.static_config/0,
            verify: &Callbacks.noop_verify/3,
            principal: &Callbacks.ok_principal/2,
            resource: @resource
          ]
        )

      compile_state = %{state | server: :compiled_mcp_server}
      assert Macro.escape(compile_state)
    end
  end

  describe "Telemetry and AuthRefusal unit guards" do
    test "Telemetry drops unsafe reason, client_id, token_age_seconds, and private fields" do
      Telemetry.execute([:auth, :refusal], %{count: 1}, %{
        category: :invalid_credentials,
        transport: :http,
        reason: %RuntimeError{message: "secret-exc"},
        client_id: "bad\nid",
        token_age_seconds: -10,
        token: "eyJhbGciOiJSUzI1NiJ9.secret.sig",
        claims: %{"sub" => "usr_secret"},
        stacktrace: [{__MODULE__, :test, 0, []}]
      })

      assert_receive {:refusal_diag_event, @refusal_event, %{count: 1}, metadata}
      assert metadata == %{category: :invalid_credentials, transport: :http}
    end

    test "client_id and token_age_seconds are reserved telemetry_metadata keys" do
      for key <- [:client_id, :token_age_seconds, "client_id", "token_age_seconds"] do
        assert_raise ArgumentError, ~r/no reserved keys/, fn ->
          Telemetry.validate_trusted_metadata!(%{key => "forged"})
        end
      end
    end

    test "AuthRefusal.reasons/0 matches the exact 8 bounded reasons" do
      assert MapSet.new(AuthRefusal.reasons()) == @bounded_reasons
      assert length(AuthRefusal.reasons()) == 8
    end

    test "AuthRefusal.sanitize_client_id/1 and token_age_seconds/2 enforce bounds" do
      assert {:ok, "client-1"} = AuthRefusal.sanitize_client_id("client-1")

      assert {:ok, "https://client.example.com/oauth/client.json"} =
               AuthRefusal.sanitize_client_id("https://client.example.com/oauth/client.json")

      assert {:ok, "client name=\"quoted\"\\path"} =
               AuthRefusal.sanitize_client_id("client name=\"quoted\"\\path")

      assert :error = AuthRefusal.sanitize_client_id("")
      assert :error = AuthRefusal.sanitize_client_id("   ")
      assert :error = AuthRefusal.sanitize_client_id("a\nb")
      assert :error = AuthRefusal.sanitize_client_id("a\rb")
      assert :error = AuthRefusal.sanitize_client_id("a\tb")
      assert :error = AuthRefusal.sanitize_client_id("a\u0085b")
      assert :error = AuthRefusal.sanitize_client_id("a\u061Cb")
      assert :error = AuthRefusal.sanitize_client_id("a\u200Eb")
      assert :error = AuthRefusal.sanitize_client_id("a\u202Eb")
      assert :error = AuthRefusal.sanitize_client_id("a\u2066b")
      assert :error = AuthRefusal.sanitize_client_id(<<97, 0, 98>>)
      assert :error = AuthRefusal.sanitize_client_id(<<255, 255>>)
      assert :error = AuthRefusal.sanitize_client_id(String.duplicate("x", 257))
      assert :error = AuthRefusal.sanitize_client_id(123)

      assert {:ok, 120} = AuthRefusal.token_age_seconds(%{"iat" => 1_000}, now: 1_120)
      assert {:ok, 0} = AuthRefusal.token_age_seconds(%{"iat" => 1_000}, now: 1_000)
      assert {:ok, 0} = AuthRefusal.token_age_seconds(%{"iat" => 1_030}, now: 1_000)
      assert :error = AuthRefusal.token_age_seconds(%{"iat" => 1_061}, now: 1_000)
      assert :error = AuthRefusal.token_age_seconds(%{"iat" => -1}, now: 1_000)
      assert :error = AuthRefusal.token_age_seconds(%{"iat" => "1000"}, now: 1_000)
      assert :error = AuthRefusal.token_age_seconds(%{}, now: 1_000)
    end
  end
end
