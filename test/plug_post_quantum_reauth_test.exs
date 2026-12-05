defmodule AttestoMCP.Server.PlugPostQuantumReauthTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Attesto.Key
  alias Attesto.Keystore.{Static, StaticAKP}
  alias Attesto.MLDSA
  alias AttestoMCP.Server

  @resource "https://mcp.example.com/mcp"
  @version "2026-07-28"
  @legacy "2025-11-25"
  @issuer "https://auth.example.com"
  @alt_issuer "https://alt-auth.example.com"
  @skip_mldsa (fn ->
                 otp_major = System.otp_release() |> String.to_integer()

                 openssl_35_plus? =
                   case :crypto.info_lib() do
                     [{_, version_int, _} | _] when is_integer(version_int) ->
                       version_int >= 0x30500000

                     _ ->
                       false
                   end

                 pq_advertised_capable? =
                   Attesto.CryptoAudit.capabilities().mldsa != [] or
                     (otp_major >= 29 and openssl_35_plus?)

                 require_pq? = System.get_env("ATTESTO_REQUIRE_PQ") in ["1", "true"]
                 mldsa_65_supported? = MLDSA.supported?("ML-DSA-65")

                 not mldsa_65_supported? and not pq_advertised_capable? and not require_pq?
               end).()

  defmodule ConfigHolder do
    @moduledoc false
    def fetch(agent), do: Agent.get(agent, & &1)
  end

  defmodule AuthResolver do
    @moduledoc false
    def resolve(agent), do: Agent.get(agent, & &1)
  end

  describe "deterministic prepared mount config identity" do
    test "per-mount post_quantum_signatures prepares overridden static and callback configs and validates booleans" do
      {:ok, server} = Server.start_link([])
      classical_config = AttestoMCP.Test.Factory.config()
      pq_config = %{classical_config | post_quantum_signatures: true}
      agent = start_supervised!({Agent, fn -> classical_config end})

      opt_in_static =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: classical_config,
            post_quantum_signatures: true,
            resource: @resource
          ]
        )

      assert %Attesto.Config{post_quantum_signatures: true} =
               opt_in_static.auth_boundary.authenticate[:config]

      assert %Attesto.Config{post_quantum_signatures: false} = opt_in_static.auth_opts[:config]

      opt_out_static =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: pq_config,
            post_quantum_signatures: false,
            resource: @resource
          ]
        )

      assert %Attesto.Config{post_quantum_signatures: false} =
               opt_out_static.auth_boundary.authenticate[:config]

      assert %Attesto.Config{post_quantum_signatures: true} = opt_out_static.auth_opts[:config]

      opt_in_callback =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: {ConfigHolder, :fetch, [agent]},
            post_quantum_signatures: true,
            resource: @resource
          ]
        )

      prepared_source = opt_in_callback.auth_boundary.authenticate[:config]
      refute prepared_source == opt_in_callback.auth_opts[:config]

      assert %Attesto.Config{post_quantum_signatures: true} =
               eval_config_source(prepared_source)

      assert_raise ArgumentError, ~r/post_quantum_signatures/, fn ->
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: classical_config,
            post_quantum_signatures: :yes,
            resource: @resource
          ]
        )
      end
    end

    test "subscription delivery re-verification uses the prepared boundary config override on every delivery" do
      {:ok, server} = Server.start_link([])
      valid_config = AttestoMCP.Test.Factory.config()
      wrong_source_config = %{valid_config | issuer: @alt_issuer}
      live_prepared = start_supervised!({Agent, fn -> valid_config end})
      parent = self()

      token =
        AttestoMCP.Test.Factory.access_token(valid_config,
          scopes: [AttestoMCP.Scopes.tools_read()]
        )

      base_plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: wrong_source_config,
            resource: @resource
          ]
        )

      # Simulate a prepared boundary config override diverging from auth_opts[:config]
      # (the exact structure produced by per-mount overrides in ProtectResource.prepare/1).
      plug =
        put_in(
          base_plug,
          [:auth_boundary, :authenticate],
          Keyword.put(
            base_plug.auth_boundary.authenticate,
            :config,
            {ConfigHolder, :fetch, [live_prepared]}
          )
        )

      id = 701
      pid = start_subscription_stream(parent, plug, token, id, %{"toolsListChanged" => true})

      assert :ok = await_subscriptions(server, 1)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})

      # Rotate the prepared config to reject the token; the next delivery must re-read
      # the prepared override and suppress the event.
      Process.sleep(50)
      Agent.update(live_prepared, fn _ -> wrong_source_config end)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})

      Server.close_subscription(server, id, pid)

      assert_receive {:subscription_done, ^id, conn}, 2_000
      assert conn.status == 200

      methods = Enum.map(stream_messages(conn), & &1["method"])

      assert methods == [
               "notifications/subscriptions/acknowledged",
               "notifications/tools/list_changed",
               nil
             ]

      refute Process.alive?(pid)
    end

    test "legacy SSE stream delivery re-verification uses the prepared boundary config override on every delivery" do
      {:ok, server} = Server.start_link([])
      valid_config = AttestoMCP.Test.Factory.config()
      wrong_source_config = %{valid_config | issuer: @alt_issuer}
      live_prepared = start_supervised!({Agent, fn -> valid_config end})
      parent = self()

      token =
        AttestoMCP.Test.Factory.access_token(valid_config,
          scopes: AttestoMCP.Scopes.all()
        )

      base_plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: wrong_source_config,
            resource: @resource
          ]
        )

      plug =
        put_in(
          base_plug,
          [:auth_boundary, :authenticate],
          Keyword.put(
            base_plug.auth_boundary.authenticate,
            :config,
            {ConfigHolder, :fetch, [live_prepared]}
          )
        )

      session_id = initialize_legacy_session(plug, token)
      assert :ok = Server.mark_initialized(server, session_id)

      pid = start_legacy_stream(parent, plug, token, session_id)

      assert :ok = await_legacy_streams(server, 1)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})

      Process.sleep(50)
      Agent.update(live_prepared, fn _ -> wrong_source_config end)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})

      assert :ok = Server.delete_session(server, session_id)

      assert_receive {:legacy_stream_done, conn}, 2_000
      assert conn.status == 200
      assert conn.resp_body =~ ": keepalive"
      assert length(Regex.scan(~r/notifications\/tools\/list_changed/, conn.resp_body)) == 1
      refute Process.alive?(pid)
    end

    test "subscription delivery re-resolves a dynamic auth mount after configuration rotation" do
      {:ok, server} = Server.start_link([])
      valid_config = AttestoMCP.Test.Factory.config()
      rejecting_config = %{valid_config | issuer: @alt_issuer}

      resolver = :"subscription_auth_resolver_#{System.unique_integer([:positive])}"

      start_supervised!(%{
        id: resolver,
        start:
          {Agent, :start_link,
           [fn -> [config: valid_config, resource: @resource] end, [name: resolver]]}
      })

      plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: {AuthResolver, :resolve, [resolver]}
        )

      token =
        AttestoMCP.Test.Factory.access_token(valid_config,
          scopes: [AttestoMCP.Scopes.tools_read()]
        )

      id = 703
      pid = start_subscription_stream(self(), plug, token, id, %{"toolsListChanged" => true})

      assert :ok = await_subscriptions(server, 1)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
      Process.sleep(50)

      Agent.update(resolver, fn _ -> [config: rejecting_config, resource: @resource] end)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
      Server.close_subscription(server, id, pid)

      assert_receive {:subscription_done, ^id, conn}, 2_000

      assert Enum.map(stream_messages(conn), & &1["method"]) == [
               "notifications/subscriptions/acknowledged",
               "notifications/tools/list_changed",
               nil
             ]
    end

    test "legacy SSE delivery re-resolves a dynamic auth mount after configuration rotation" do
      {:ok, server} = Server.start_link([])
      valid_config = AttestoMCP.Test.Factory.config()
      rejecting_config = %{valid_config | issuer: @alt_issuer}

      resolver = :"legacy_auth_resolver_#{System.unique_integer([:positive])}"

      start_supervised!(%{
        id: resolver,
        start:
          {Agent, :start_link,
           [fn -> [config: valid_config, resource: @resource] end, [name: resolver]]}
      })

      plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: {AuthResolver, :resolve, [resolver]}
        )

      token =
        AttestoMCP.Test.Factory.access_token(valid_config,
          scopes: AttestoMCP.Scopes.all()
        )

      session_id = initialize_legacy_session(plug, token)
      assert :ok = Server.mark_initialized(server, session_id)
      pid = start_legacy_stream(self(), plug, token, session_id)

      assert :ok = await_legacy_streams(server, 1)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
      Process.sleep(50)

      Agent.update(resolver, fn _ -> [config: rejecting_config, resource: @resource] end)
      assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
      assert :ok = Server.delete_session(server, session_id)

      assert_receive {:legacy_stream_done, conn}, 2_000
      assert length(Regex.scan(~r/notifications\/tools\/list_changed/, conn.resp_body)) == 1
      refute Process.alive?(pid)
    end
  end

  describe "ML-DSA-65 per-mount post_quantum_signatures delivery re-verification" do
    if @skip_mldsa do
      @tag skip: "ML-DSA-65 requires OTP 29+ linked to OpenSSL 3.5+"
    end

    @tag :post_quantum
    test "per-mount post_quantum_signatures: true delivers ML-DSA-65 subscription events for static, callback, and resolver mounts" do
      assert_mldsa_available!("ML-DSA-65")
      {classical_config, mint_config} = mldsa_configs("ML-DSA-65")

      token =
        AttestoMCP.Test.Factory.access_token(mint_config,
          scopes: [AttestoMCP.Scopes.tools_read()]
        )

      {:ok, server} = Server.start_link([])

      # Confirm the shared classical config without per-mount opt-in rejects the ML-DSA token.
      classical_plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [config: classical_config, resource: @resource]
        )

      rejected =
        post_listen(classical_plug, token, 800, %{"toolsListChanged" => true})

      assert rejected.status == 401

      # Static config, callback config, and dynamic :auth resolver mounts with per-mount opt-in
      # must accept the ML-DSA token AND deliver events during re-verification.
      config_agent = start_supervised!({Agent, fn -> classical_config end})

      resolver_name = :"pq_resolver_agent_#{System.unique_integer([:positive])}"

      start_supervised!(%{
        id: :pq_resolver_agent,
        start:
          {Agent, :start_link,
           [
             fn ->
               [
                 config: fn -> Agent.get(config_agent, & &1) end,
                 post_quantum_signatures: true,
                 resource: @resource
               ]
             end,
             [name: resolver_name]
           ]}
      })

      mounts = [
        {"static",
         AttestoMCP.Server.Plug.init(
           server: server,
           path: "/mcp",
           auth: [
             config: classical_config,
             post_quantum_signatures: true,
             resource: @resource
           ]
         )},
        {"callback",
         AttestoMCP.Server.Plug.init(
           server: server,
           path: "/mcp",
           auth: [
             config: fn -> Agent.get(config_agent, & &1) end,
             post_quantum_signatures: true,
             resource: @resource
           ]
         )},
        {"resolver",
         AttestoMCP.Server.Plug.init(
           server: server,
           path: "/mcp",
           auth: {AuthResolver, :resolve, [resolver_name]}
         )}
      ]

      parent = self()

      for {{label, plug}, idx} <- Enum.with_index(mounts, 1) do
        id = 810 + idx
        pid = start_subscription_stream(parent, plug, token, id, %{"toolsListChanged" => true})

        assert :ok = await_subscriptions(server, 1)
        assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
        Server.close_subscription(server, id, pid)

        assert_receive {:subscription_done, ^id, conn}, 2_000
        assert conn.status == 200, "#{label} mount returned status #{conn.status}"

        assert Enum.map(stream_messages(conn), & &1["method"]) == [
                 "notifications/subscriptions/acknowledged",
                 "notifications/tools/list_changed",
                 nil
               ],
               "#{label} mount lost ML-DSA delivery during re-verification"

        refute Process.alive?(pid)
      end
    end

    if @skip_mldsa do
      @tag skip: "ML-DSA-65 requires OTP 29+ linked to OpenSSL 3.5+"
    end

    @tag :post_quantum
    test "per-mount post_quantum_signatures: true delivers ML-DSA-65 legacy SSE stream events for static and callback mounts" do
      assert_mldsa_available!("ML-DSA-65")
      {classical_config, mint_config} = mldsa_configs("ML-DSA-65")

      token =
        AttestoMCP.Test.Factory.access_token(mint_config,
          scopes: AttestoMCP.Scopes.all()
        )

      {:ok, server} = Server.start_link([])
      config_agent = start_supervised!({Agent, fn -> classical_config end})

      mounts = [
        {"static",
         AttestoMCP.Server.Plug.init(
           server: server,
           path: "/mcp",
           auth: [
             config: classical_config,
             post_quantum_signatures: true,
             resource: @resource
           ]
         )},
        {"callback",
         AttestoMCP.Server.Plug.init(
           server: server,
           path: "/mcp",
           auth: [
             config: fn -> Agent.get(config_agent, & &1) end,
             post_quantum_signatures: true,
             resource: @resource
           ]
         )}
      ]

      parent = self()

      for {label, plug} <- mounts do
        session_id = initialize_legacy_session(plug, token)
        assert :ok = Server.mark_initialized(server, session_id)

        pid = start_legacy_stream(parent, plug, token, session_id)

        assert :ok = await_legacy_streams(server, 1)
        assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
        assert :ok = Server.delete_session(server, session_id)

        assert_receive {:legacy_stream_done, conn}, 2_000
        assert conn.status == 200, "#{label} legacy mount returned #{conn.status}"
        assert conn.resp_body =~ ": keepalive"

        assert conn.resp_body =~ "notifications/tools/list_changed",
               "#{label} legacy mount lost ML-DSA delivery during re-verification"

        refute Process.alive?(pid)
      end
    end

    if @skip_mldsa do
      @tag skip: "ML-DSA-65 requires OTP 29+ linked to OpenSSL 3.5+"
    end

    @tag :post_quantum
    test "per-mount post_quantum_signatures: false rejects ML-DSA-65 tokens even when shared config opts in" do
      assert_mldsa_available!("ML-DSA-65")
      {_classical_config, pq_shared_config} = mldsa_configs("ML-DSA-65")

      token =
        AttestoMCP.Test.Factory.access_token(pq_shared_config,
          scopes: [AttestoMCP.Scopes.tools_read()]
        )

      {:ok, server} = Server.start_link([])

      opt_out_plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [
            config: pq_shared_config,
            post_quantum_signatures: false,
            resource: @resource
          ]
        )

      conn = post_listen(opt_out_plug, token, 830, %{"toolsListChanged" => true})
      assert conn.status == 401

      assert %Attesto.Config{post_quantum_signatures: false} =
               opt_out_plug.auth_boundary.authenticate[:config]

      assert {:error, _reason} =
               Attesto.Token.verify(
                 opt_out_plug.auth_boundary.authenticate[:config],
                 token,
                 expected_typ: "access",
                 trusted_audiences: [@resource]
               )
    end
  end

  defp assert_mldsa_available!(alg) do
    assert MLDSA.supported?(alg),
           "Expected #{alg} support on a PQ-capable or ATTESTO_REQUIRE_PQ runtime " <>
             "(OTP #{System.otp_release()}, crypto=#{inspect(:crypto.info_lib())})"
  end

  defp mldsa_configs(alg) do
    {:ok, private_jwk} = MLDSA.generate_key(alg)
    previous_static = Application.fetch_env(:attesto, Static)
    previous_akp = Application.fetch_env(:attesto, StaticAKP)

    ExUnit.Callbacks.on_exit(fn ->
      restore_env(Static, previous_static)
      restore_env(StaticAKP, previous_akp)
    end)

    classical_pem = JOSE.JWK.generate_key({:rsa, 2048}) |> JOSE.JWK.to_pem() |> elem(1)

    Application.put_env(:attesto, Static,
      signing_pem: classical_pem,
      verification_jwks: [Key.public_map(private_jwk)]
    )

    Application.put_env(:attesto, StaticAKP,
      signing_jwk: private_jwk,
      verification_jwks: [Key.public_map(private_jwk)]
    )

    principal_kinds = [
      Attesto.PrincipalKind.new("user", "usr_",
        required_claims: [{"client_id", :non_empty_string}]
      )
    ]

    classical_config =
      Attesto.Config.new(
        issuer: @issuer,
        audience: @resource,
        keystore: Static,
        access_token_keystore: Static,
        post_quantum_signatures: false,
        principal_kinds: principal_kinds
      )

    mint_config =
      Attesto.Config.new(
        issuer: @issuer,
        audience: @resource,
        keystore: Static,
        access_token_keystore: StaticAKP,
        post_quantum_signatures: true,
        principal_kinds: principal_kinds
      )

    {classical_config, mint_config}
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:attesto, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:attesto, key)

  defp eval_config_source(fun) when is_function(fun, 0), do: fun.()
  defp eval_config_source({mod, fun}), do: apply(mod, fun, [])
  defp eval_config_source({mod, fun, args}), do: apply(mod, fun, args)
  defp eval_config_source(config), do: config

  defp start_subscription_stream(parent, plug, token, id, filter) do
    spawn(fn ->
      conn = post_listen(plug, token, id, filter)
      send(parent, {:subscription_done, id, conn})
    end)
  end

  defp post_listen(plug, token, id, filter) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "subscriptions/listen",
        "params" => %{
          "notifications" => filter,
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => @version,
            "io.modelcontextprotocol/clientCapabilities" => %{}
          }
        }
      })

    conn(:post, "/mcp", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "text/event-stream, application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", "subscriptions/listen")
    |> AttestoMCP.Server.Plug.call(plug)
  end

  defp initialize_legacy_session(plug, token) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => @legacy,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "pq-test", "version" => "1.0"}
        }
      })

    conn =
      conn(:post, "/mcp", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> AttestoMCP.Server.Plug.call(plug)

    assert conn.status == 200
    [session_id] = get_resp_header(conn, "mcp-session-id")
    session_id
  end

  defp start_legacy_stream(parent, plug, token, session_id) do
    spawn(fn ->
      conn =
        conn(:get, "/mcp")
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("accept", "text/event-stream")
        |> put_req_header("mcp-session-id", session_id)
        |> put_req_header("mcp-protocol-version", @legacy)

      send(parent, {:legacy_stream_done, AttestoMCP.Server.Plug.call(conn, plug)})
    end)
  end

  defp await_subscriptions(server, count, attempts \\ 80) do
    if Server.stats(server).subscriptions == count do
      :ok
    else
      if attempts == 0 do
        {:error, :timeout}
      else
        Process.sleep(10)
        await_subscriptions(server, count, attempts - 1)
      end
    end
  end

  defp await_legacy_streams(server, count, attempts \\ 80) do
    if Server.stats(server).legacy_streams == count do
      :ok
    else
      if attempts == 0 do
        {:error, :timeout}
      else
        Process.sleep(10)
        await_legacy_streams(server, count, attempts - 1)
      end
    end
  end

  defp stream_messages(conn) do
    conn.resp_body
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn frame ->
      frame
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "data: "))
      |> Enum.map(fn "data: " <> payload -> Jason.decode!(payload) end)
    end)
  end
end
