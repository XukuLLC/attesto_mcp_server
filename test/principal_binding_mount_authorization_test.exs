defmodule AttestoMCP.Server.PrincipalBindingMountAuthorizationTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.Session

  import AttestoMCP.Server.TestSupport.Async, only: [eventually: 1]

  @resource "https://mcp.example.com/mcp"
  @modern "2026-07-28"
  @legacy "2025-11-25"

  defmodule Callbacks do
    @moduledoc false

    def binding(%{id: id}), do: id
    def shared_binding(_principal), do: "shared-binding"

    def authorize(context, events) do
      Agent.update(events, &(&1 ++ [{:authorize, context}]))
      context.principal.role == :admin
    end
  end

  defmodule BodyReadProbeAdapter do
    @moduledoc false

    def read_req_body({payload, events}, opts) do
      Agent.update(events, &(&1 ++ [:body_read]))
      {result, body, next_payload} = Plug.Adapters.Test.Conn.read_req_body(payload, opts)
      {result, body, {next_payload, events}}
    end

    def send_resp({payload, events}, status, headers, body) do
      {:ok, sent_body, next_payload} =
        Plug.Adapters.Test.Conn.send_resp(payload, status, headers, body)

      {:ok, sent_body, {next_payload, events}}
    end
  end

  setup do
    {:ok, server} =
      DynamicSupervisor.start_child(
        AttestoMCP.Server.DynamicSupervisor,
        {Server, []}
      )

    on_exit(fn ->
      DynamicSupervisor.terminate_child(AttestoMCP.Server.DynamicSupervisor, server)
    end)

    %{config: AttestoMCP.Test.Factory.config(), server: server}
  end

  test "legacy sessions reject another OAuth client even with the same custom binding", %{
    server: server,
    config: config
  } do
    plug = build_plug(server, config, principal_binding: {Callbacks, :shared_binding})

    token = fn client ->
      {:ok, minted} =
        Attesto.Token.mint(
          config,
          %{
            claims: %{"client_id" => client},
            kind: "user",
            sub: "usr_123",
            scopes: AttestoMCP.Scopes.all()
          },
          audience: @resource
        )

      minted.access_token
    end

    first = token.("client-a")
    other = token.("client-b")
    initialized = legacy_initialize(plug, first)
    assert initialized.status == 200
    [session_id] = get_resp_header(initialized, "mcp-session-id")
    assert :ok = Server.mark_initialized(server, session_id)
    assert legacy_tool_call(plug, other, session_id, "missing").status == 404
  end

  test "a stable binding owns legacy sessions while handlers receive each loaded principal", %{
    config: config,
    server: server
  } do
    parent = self()
    {:ok, loads} = Agent.start_link(fn -> 0 end)

    principal_loader = fn claims, _sender ->
      load = Agent.get_and_update(loads, fn current -> {current + 1, current + 1} end)
      {:ok, %{id: claims["sub"], load: load, role: :admin}}
    end

    assert :ok =
             Server.register_tool(server, "identity", %{
               handler: fn _, context ->
                 send(parent, {:handler_context, context})
                 {:ok, "ok"}
               end
             })

    plug =
      build_plug(server, config,
        auth_principal: principal_loader,
        principal_binding: {Callbacks, :binding}
      )

    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())
    initialized = legacy_initialize(plug, token)

    assert initialized.status == 200
    [session_id] = get_resp_header(initialized, "mcp-session-id")

    {:ok, claims} =
      Attesto.Token.verify(config, token, expected_typ: "access", trusted_audiences: [@resource])

    owner =
      AttestoMCP.Server.InteractionOwner.from_context(%{
        principal_binding: "usr_123",
        attesto_mcp_claims: claims
      })

    assert {:ok, session} = Server.get_session(server, session_id, owner)
    refute is_struct(session.principal)
    assert Session.same_principal?(session, owner)
    assert :ok = Server.mark_initialized(server, session_id)

    called = legacy_tool_call(plug, token, session_id, "identity")
    assert called.status == 200

    assert_receive {:handler_context, context}
    assert context.principal == %{id: "usr_123", load: 2, role: :admin}
    assert context.principal_binding == "usr_123"
    assert context.attesto_mcp_principal == context.principal

    stream = Task.async(fn -> legacy_get(plug, token, session_id) end)
    assert eventually(fn -> Server.stats(server).legacy_streams == 1 end)
    assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
    assert :ok = Server.delete_session(server, session_id)

    streamed = Task.await(stream, 2_000)
    assert streamed.status == 200
    assert streamed.resp_body =~ "notifications/tools/list_changed"
  end

  test "omitting principal_binding retains loaded-principal equality semantics", %{
    config: config,
    server: server
  } do
    parent = self()
    {:ok, loads} = Agent.start_link(fn -> 0 end)

    principal_loader = fn claims, _sender ->
      load = Agent.get_and_update(loads, fn current -> {current + 1, current + 1} end)
      {:ok, %{id: claims["sub"], load: load}}
    end

    assert :ok =
             Server.register_tool(server, "unchanged-default", %{
               handler: fn _, _ ->
                 send(parent, :default_handler_called)
                 {:ok, "unexpected"}
               end
             })

    plug = build_plug(server, config, auth_principal: principal_loader)
    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())
    initialized = legacy_initialize(plug, token)
    [session_id] = get_resp_header(initialized, "mcp-session-id")
    assert :ok = Server.mark_initialized(server, session_id)

    rejected = legacy_tool_call(plug, token, session_id, "unchanged-default")
    assert rejected.status == 404

    assert get_in(Jason.decode!(rejected.resp_body), ["error", "data", "reason"]) ==
             "session_not_found"

    refute_receive :default_handler_called
  end

  test "two loaded principals with one binding share legacy session ownership", %{
    config: config,
    server: server
  } do
    parent = self()
    {:ok, principals} = Agent.start_link(fn -> [%{id: "principal-a"}, %{id: "principal-b"}] end)

    principal_loader = fn _claims, _sender ->
      Agent.get_and_update(principals, fn [principal | rest] -> {principal, rest} end)
      |> then(&{:ok, &1})
    end

    assert :ok =
             Server.register_tool(server, "shared-owner", %{
               handler: fn _, context ->
                 send(parent, {:shared_owner_context, context})
                 {:ok, "ok"}
               end
             })

    plug =
      build_plug(server, config,
        auth_principal: principal_loader,
        principal_binding: {Callbacks, :shared_binding}
      )

    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())
    initialized = legacy_initialize(plug, token)
    assert initialized.status == 200
    [session_id] = get_resp_header(initialized, "mcp-session-id")
    assert :ok = Server.mark_initialized(server, session_id)

    response = legacy_tool_call(plug, token, session_id, "shared-owner")

    assert response.status == 200
    assert_receive {:shared_owner_context, %{principal: %{id: "principal-b"}}}
  end

  test "mount authorization follows authentication and precedes body reading and dispatch", %{
    config: config,
    server: server
  } do
    {:ok, events} = Agent.start_link(fn -> [] end)

    principal_loader = fn claims, _sender ->
      Agent.update(events, &(&1 ++ [:principal_loaded]))
      {:ok, %{id: claims["sub"], role: :viewer}}
    end

    assert :ok =
             Server.register_tool(server, "guarded", %{
               handler: fn _, _ ->
                 Agent.update(events, &(&1 ++ [:handler]))
                 {:ok, "unexpected"}
               end
             })

    plug =
      build_plug(server, config,
        auth_principal: principal_loader,
        authorize: {Callbacks, :authorize, [events]}
      )

    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())

    unauthenticated =
      modern_tool_request("guarded")
      |> probe_body_reads(events)
      |> Server.Plug.call(plug)

    assert unauthenticated.status == 401
    assert Agent.get(events, & &1) == []

    for method <- [:post, :get, :delete] do
      Agent.update(events, fn _ -> [] end)

      request =
        case method do
          :post -> modern_tool_request("guarded") |> probe_body_reads(events)
          :get -> conn(:get, "/mcp") |> put_req_header("accept", "text/event-stream")
          :delete -> conn(:delete, "/mcp")
        end

      response =
        request
        |> put_private(:attesto_mcp_handler_context, %{
          principal: %{id: "forged", role: :admin}
        })
        |> assign(:attesto_mcp_principal_binding, "forged")
        |> put_req_header("authorization", "Bearer " <> token)
        |> Server.Plug.call(plug)

      assert response.status == 403
      assert response.resp_body == "forbidden"
      assert get_resp_header(response, "www-authenticate") == []

      assert [:principal_loaded, {:authorize, context}] = Agent.get(events, & &1)
      assert context.principal == %{id: "usr_123", role: :viewer}
      assert context.principal_binding == context.principal
    end
  end

  test "an allowed mount callback and context builder each run once", %{
    config: config,
    server: server
  } do
    parent = self()
    {:ok, calls} = Agent.start_link(fn -> %{authorize: 0, context_builder: 0} end)

    principal_loader = fn claims, _sender ->
      {:ok, %{id: claims["sub"], role: :admin}}
    end

    context_builder = fn _conn ->
      Agent.update(calls, &Map.update!(&1, :context_builder, fn count -> count + 1 end))
      %{request_marker: "host"}
    end

    authorize = fn context ->
      Agent.update(calls, &Map.update!(&1, :authorize, fn count -> count + 1 end))
      context.principal.role == :admin and context.host_context.request_marker == "host"
    end

    assert :ok =
             Server.register_tool(server, "allowed", %{
               handler: fn _, context ->
                 send(parent, {:allowed_context, context})
                 {:ok, "ok"}
               end
             })

    plug =
      build_plug(server, config,
        auth_principal: principal_loader,
        principal_binding: & &1.id,
        context_builder: context_builder,
        authorize: authorize
      )

    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())

    response =
      modern_tool_request("allowed")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Server.Plug.call(plug)

    assert response.status == 200
    assert Agent.get(calls, & &1) == %{authorize: 1, context_builder: 1}

    assert_receive {:allowed_context, context}
    assert context.principal == %{id: "usr_123", role: :admin}
    assert context.principal_binding == "usr_123"
    assert context.host_context == %{request_marker: "host"}
  end

  test "binding callback validation and runtime failures fail closed before body reading", %{
    config: config,
    server: server
  } do
    assert_raise ArgumentError,
                 ~r/:principal_binding must be a supported one-argument callback/,
                 fn ->
                   build_plug(server, config, principal_binding: :not_a_callback)
                 end

    assert_raise ArgumentError, ~r/:authorize must be a supported one-argument callback/, fn ->
      build_plug(server, config, authorize: fn _, _ -> true end)
    end

    base_options = [server: server, path: "/mcp", auth: [config: config, resource: @resource]]

    assert_raise ArgumentError, ~r/:principal_binding must be configured at most once/, fn ->
      Server.Plug.init(
        base_options ++
          [principal_binding: & &1, principal_binding: & &1]
      )
    end

    assert_raise ArgumentError, ~r/:authorize must be configured at most once/, fn ->
      Server.Plug.init(base_options ++ [authorize: fn _ -> true end, authorize: fn _ -> true end])
    end

    {:ok, events} = Agent.start_link(fn -> [] end)
    plug = build_plug(server, config, principal_binding: fn _principal -> self() end)
    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())

    response =
      modern_tool_request("missing")
      |> probe_body_reads(events)
      |> put_req_header("authorization", "Bearer " <> token)
      |> Server.Plug.call(plug)

    assert response.status == 500

    assert get_in(Jason.decode!(response.resp_body), ["error", "data", "reason"]) ==
             "principal_binding_failure"

    assert Agent.get(events, & &1) == []

    raising_policy = build_plug(server, config, authorize: fn _ -> raise "private detail" end)

    denied =
      modern_tool_request("missing")
      |> probe_body_reads(events)
      |> put_req_header("authorization", "Bearer " <> token)
      |> Server.Plug.call(raising_policy)

    assert denied.status == 403
    assert denied.resp_body == "forbidden"
    refute denied.resp_body =~ "private detail"
    assert Agent.get(events, & &1) == []
  end

  test "existing version-1 durable rows retain their field and decoding contract" do
    encoded_principal = "alice" |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)
    encoded_tenant = "tenant-a" |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)

    existing_record = %{
      "format_version" => 1,
      "id" => "existing-session",
      "principal" => encoded_principal,
      "tenant" => encoded_tenant,
      "protocol_version" => @legacy,
      "initialized" => true,
      "created_at_ms" => 1,
      "last_seen_ms" => 1,
      "absolute_timeout_ms" => 86_400_000,
      "idle_timeout_ms" => 1_800_000,
      "client_capabilities" => %{},
      "resource_subscriptions" => %{},
      "logging_level" => nil
    }

    assert {:ok, session} = Session.from_record(existing_record)
    assert session.principal == "alice"
    assert session.tenant == "tenant-a"
    assert {:ok, rewritten} = Session.to_record(session)
    assert rewritten["format_version"] == 1
    assert rewritten["principal"] == encoded_principal
    refute Map.has_key?(rewritten, "principal_binding")
  end

  test "struct principals without principal_binding work across HTTP initialize, resume, subscriptions, and DELETE",
       %{config: config} do
    parent = self()
    {:ok, store} = start_supervised(AttestoMCP.Server.SessionStore.ETS)
    namespace = "struct-principal-http-#{System.unique_integer([:positive])}"

    {:ok, server} =
      start_supervised(
        {Server,
         session_store: {AttestoMCP.Server.SessionStore.ETS, store}, session_namespace: namespace}
      )

    principal_loader = fn claims, _sender ->
      {:ok, %URI{scheme: "https", host: "users.example.com", path: "/#{claims["sub"]}"}}
    end

    assert :ok =
             Server.register_tool(server, "who", %{
               handler: fn _, context ->
                 send(parent, {:struct_http_context, context})
                 {:ok, "ok"}
               end
             })

    assert :ok =
             Server.register_resource(server, "urn:struct:doc", %{
               name: "doc",
               handler: fn _, _ -> {:ok, "body"} end
             })

    plug = build_plug(server, config, auth_principal: principal_loader)
    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())

    initialized = legacy_initialize(plug, token)
    assert initialized.status == 200
    [session_id] = get_resp_header(initialized, "mcp-session-id")
    assert :ok = Server.mark_initialized(server, session_id)

    # Stored record has no structs in its wire ETF.
    assert {:ok, stored_record} =
             AttestoMCP.Server.SessionStore.ETS.load(store, {namespace, session_id})

    decoded_wire =
      stored_record["principal"]
      |> Base.url_decode64!(padding: false)
      |> :erlang.binary_to_term([:safe])

    refute is_struct(decoded_wire)
    assert Map.has_key?(decoded_wire, "$attesto_binding_v1")

    # Resume legacy session with tools/call.
    called = legacy_tool_call(plug, token, session_id, "who")
    assert called.status == 200
    expected_uri = %URI{scheme: "https", host: "users.example.com", path: "/usr_123"}
    assert_receive {:struct_http_context, context}
    assert context.principal == expected_uri
    assert context.principal_binding == expected_uri

    # Legacy resource subscription + SSE delivery works with the struct principal.
    subscribed =
      conn(
        :post,
        "/mcp",
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 10,
          "method" => "resources/subscribe",
          "params" => %{"uri" => "urn:struct:doc"}
        })
      )
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-session-id", session_id)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> Server.Plug.call(plug)

    assert subscribed.status == 200

    stream = Task.async(fn -> legacy_get(plug, token, session_id) end)
    assert eventually(fn -> Server.stats(server).legacy_streams == 1 end)

    assert :ok =
             Server.publish(server, %{"type" => "resourceUpdated", "uri" => "urn:struct:doc"})

    # HTTP DELETE deletes the session and closes the stream.
    deleted =
      conn(:delete, "/mcp")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-session-id", session_id)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> Server.Plug.call(plug)

    assert deleted.status in [200, 204]
    streamed = Task.await(stream, 2_000)
    assert streamed.status == 200
    assert streamed.resp_body =~ "notifications/resources/updated"

    # After DELETE, resume returns 404.
    after_delete = legacy_tool_call(plug, token, session_id, "who")
    assert after_delete.status == 404

    # Modern HTTP subscription with a struct principal and no principal_binding callback.
    sub_plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        auth: [config: config, resource: @resource, principal: principal_loader],
        subscription_timeout: 500
      )

    listen_body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 20,
        "method" => "subscriptions/listen",
        "params" => %{
          "notifications" => %{"toolsListChanged" => true},
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => @modern,
            "io.modelcontextprotocol/clientCapabilities" => %{}
          }
        }
      })

    listen_task =
      Task.async(fn ->
        conn(:post, "/mcp", listen_body)
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("accept", "application/json, text/event-stream")
        |> put_req_header("mcp-protocol-version", @modern)
        |> put_req_header("mcp-method", "subscriptions/listen")
        |> Server.Plug.call(sub_plug)
      end)

    assert eventually(fn -> Server.stats(server).subscriptions == 1 end)
    assert :ok = Server.publish(server, %{"type" => "toolsListChanged"})
    listened = Task.await(listen_task, 2_000)
    assert listened.status == 200
    assert listened.resp_body =~ "notifications/tools/list_changed"

    # A 3.15.1 struct-bearing record returns 404 on HTTP resume and DELETE without deleting the row.
    fixture_record =
      Path.expand("fixtures/session_records_3_15_1/http_struct_principal.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{
        "id" => Session.new("legacy-id", nil).id,
        "created_at_ms" => System.system_time(:millisecond),
        "last_seen_ms" => System.system_time(:millisecond)
      })

    legacy_key = {namespace, fixture_record["id"]}
    assert :ok = AttestoMCP.Server.SessionStore.ETS.save(store, legacy_key, fixture_record)

    resumed_legacy = legacy_tool_call(plug, token, fixture_record["id"], "who")
    assert resumed_legacy.status == 404
    assert {:ok, ^fixture_record} = AttestoMCP.Server.SessionStore.ETS.load(store, legacy_key)

    deleted_legacy =
      conn(:delete, "/mcp")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-session-id", fixture_record["id"])
      |> put_req_header("mcp-protocol-version", @legacy)
      |> Server.Plug.call(plug)

    assert deleted_legacy.status == 404
    assert {:ok, ^fixture_record} = AttestoMCP.Server.SessionStore.ETS.load(store, legacy_key)
  end

  defp build_plug(server, config, opts) do
    auth = [config: config, resource: @resource]

    auth =
      case Keyword.fetch(opts, :auth_principal) do
        {:ok, callback} -> Keyword.put(auth, :principal, callback)
        :error -> auth
      end

    plug_opts =
      [server: server, path: "/mcp", auth: auth]
      |> Keyword.merge(Keyword.take(opts, [:principal_binding, :context_builder, :authorize]))

    Server.Plug.init(plug_opts)
  end

  defp legacy_initialize(plug, token) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @legacy,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "binding-test", "version" => "1.0"}
      }
    }

    conn(:post, "/mcp", Jason.encode!(request))
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> Server.Plug.call(plug)
  end

  defp legacy_tool_call(plug, token, session_id, name) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 2,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => %{}}
    }

    conn(:post, "/mcp", Jason.encode!(request))
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("mcp-session-id", session_id)
    |> put_req_header("mcp-protocol-version", @legacy)
    |> Server.Plug.call(plug)
  end

  defp legacy_get(plug, token, session_id) do
    conn(:get, "/mcp")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("accept", "text/event-stream")
    |> put_req_header("mcp-session-id", session_id)
    |> put_req_header("mcp-protocol-version", @legacy)
    |> Server.Plug.call(plug)
  end

  defp modern_tool_request(name) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 3,
      "method" => "tools/call",
      "params" => %{
        "name" => name,
        "arguments" => %{},
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => @modern,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    conn(:post, "/mcp", Jason.encode!(request))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("mcp-protocol-version", @modern)
    |> put_req_header("mcp-method", "tools/call")
    |> put_req_header("mcp-name", name)
  end

  defp probe_body_reads(%Plug.Conn{adapter: {Plug.Adapters.Test.Conn, payload}} = conn, events) do
    %{conn | adapter: {BodyReadProbeAdapter, {payload, events}}}
  end
end
