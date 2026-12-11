defmodule AttestoMCP.Server.URINormalizationShadowingTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.Output

  @resource "https://mcp.example.com/mcp"
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @documents "documents.read"
  @reports "reports.read"

  setup do
    {:ok, server} = Server.start_link([])
    config = AttestoMCP.Test.Factory.config()
    parent = self()

    assert :ok =
             Server.register_resource(server, "urn:shared/item", %{
               required_scopes: [@reports],
               handler: fn %{uri: uri}, _context ->
                 send(parent, {:resource_handler, :overlap_static, uri})
                 {:ok, %{"contents" => [%{"uri" => uri, "text" => "static"}]}}
               end
             })

    assert :ok =
             Server.register_resource_template(server, "urn:shared/{id}", %{
               required_scopes: [@documents],
               handler: fn %{uri: uri, params: params}, _context ->
                 send(parent, {:resource_handler, :overlap_template, uri, params})
                 {:ok, %{"contents" => [%{"uri" => uri, "text" => "template:" <> params["id"]}]}}
               end
             })

    assert :ok =
             Server.register_resource(server, "vault://a/secret", %{
               authorize: fn _context -> false end,
               handler: fn %{uri: uri}, _context ->
                 send(parent, {:resource_handler, :vault_static, uri})
                 {:ok, %{"contents" => [%{"uri" => uri, "text" => "vault-static"}]}}
               end
             })

    assert :ok =
             Server.register_resource_template(server, "vault://a/{+path}", %{
               handler: fn %{uri: uri, params: params}, _context ->
                 send(parent, {:resource_handler, :vault_template, uri, params})

                 {:ok,
                  %{
                    "contents" => [%{"uri" => uri, "text" => "vault-template:" <> params["path"]}]
                  }}
               end
             })

    on_exit(fn ->
      if Process.alive?(server) do
        try do
          GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    %{server: server, config: config}
  end

  test "Output.normalize_uri/1 applies RFC 3986 section 6.2.2 and refuses malformed percent-encoding" do
    assert {:ok, "urn:shared/item"} = Output.normalize_uri("urn:shared/%69tem")
    assert {:ok, "urn:shared/item"} = Output.normalize_uri("urn:shared/i%74em")
    assert {:ok, "urn:shared/item"} = Output.normalize_uri("URN:shared/%69%74%65%6d")

    assert {:ok, "urn:chars/AZaz09-._~"} =
             Output.normalize_uri("urn:chars/%41%5a%61%7a%30%39%2d%2e%5f%7e")

    assert {:ok, "https://example.test/a%2Fb%3Fc%23d%20e%C3%A9"} =
             Output.normalize_uri("HTTPS://example.test/a%2fb%3fc%23d%20e%c3%a9")

    assert {:ok, "/relative:path/a%2Fb"} = Output.normalize_uri("/relative:path/%61%2fb")

    assert {:ok, "http+s-1.0://example.test/ok"} =
             Output.normalize_uri("HTTP+S-1.0://example.test/ok")

    for malformed <- [
          "urn:shared/%ZZ",
          "urn:shared/%2",
          "urn:shared/%",
          "urn:shared/%2g",
          "urn:shared/a%1"
        ] do
      assert :error = Output.normalize_uri(malformed)
    end
  end

  test "selected_definition mode shadows templates for plain, encoded, and uppercase-scheme spellings",
       %{
         server: server,
         config: config
       } do
    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        auth: [config: config, resource: @resource],
        scope_policy: %{"resources/read" => :selected_definition}
      )

    documents = token(config, [@documents])
    reports = token(config, [@reports])

    for uri <- [
          "urn:shared/item",
          "urn:shared/%69tem",
          "urn:shared/i%74em",
          "urn:shared/%69%74%65%6d",
          "URN:shared/item",
          "URN:shared/%69tem"
        ] do
      conn = http_read(plug, documents, @modern, uri)
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["error"]["code"] == -32602
      refute_receive {:resource_handler, _, _}
      refute_receive {:resource_handler, _, _, _}
    end

    # Authorized caller reaches the static resource through normalized spellings too.
    for uri <- ["urn:shared/item", "urn:shared/%69tem", "URN:shared/i%74em"] do
      conn = http_read(plug, reports, @modern, uri)
      assert conn.status == 200
      assert [%{"text" => "static"}] = Jason.decode!(conn.resp_body)["result"]["contents"]
      assert_receive {:resource_handler, :overlap_static, ^uri}
    end

    # Non-shadowed URIs still dispatch to the template.
    conn = http_read(plug, documents, @modern, "urn:shared/other")
    assert conn.status == 200
    assert [%{"text" => "template:other"}] = Jason.decode!(conn.resp_body)["result"]["contents"]
    assert_receive {:resource_handler, :overlap_template, "urn:shared/other", %{"id" => "other"}}
  end

  test "default mode shadows templates for denied statics across plain and encoded spellings", %{
    server: server,
    config: config
  } do
    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        auth: [config: config, resource: @resource]
      )

    low = token(config, [AttestoMCP.Scopes.resources_read(), @documents])
    high = token(config, [AttestoMCP.Scopes.resources_read(), @reports])

    # Scope-denied static shadows template in modern default mode.
    for uri <- [
          "urn:shared/item",
          "urn:shared/%69tem",
          "urn:shared/i%74em",
          "urn:shared/%69%74%65%6d",
          "URN:shared/item",
          "URN:shared/%69tem"
        ] do
      conn = http_read(plug, low, @modern, uri)
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["error"]["code"] == -32602
      refute_receive {:resource_handler, _, _}
      refute_receive {:resource_handler, _, _, _}
    end

    # Authorize-callback-denied static shadows template in modern default mode.
    for uri <- ["vault://a/secret", "vault://a/%73ecret", "VAULT://a/secr%65t"] do
      conn = http_read(plug, low, @modern, uri)
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["error"]["code"] == -32602
      refute_receive {:resource_handler, _, _}
      refute_receive {:resource_handler, _, _, _}
    end

    # Legacy session default mode also shadows templates and returns -32002.
    session = initialize_legacy_session(plug, low, @legacy)

    for uri <- ["urn:shared/item", "urn:shared/%69tem", "vault://a/%73ecret"] do
      conn = http_read(plug, low, @legacy, uri, session_id: session)
      assert conn.status == 200
      assert %{"error" => %{"code" => -32002}} = Jason.decode!(conn.resp_body)
      refute_receive {:resource_handler, _, _}
      refute_receive {:resource_handler, _, _, _}
    end

    # Authorized caller reaches the static resource; non-shadowed URI still hits template.
    conn = http_read(plug, high, @modern, "urn:shared/%69tem")
    assert conn.status == 200
    assert [%{"text" => "static"}] = Jason.decode!(conn.resp_body)["result"]["contents"]
    assert_receive {:resource_handler, :overlap_static, "urn:shared/%69tem"}

    conn = http_read(plug, low, @modern, "urn:shared/other")
    assert conn.status == 200
    assert [%{"text" => "template:other"}] = Jason.decode!(conn.resp_body)["result"]["contents"]
    assert_receive {:resource_handler, :overlap_template, "urn:shared/other", %{"id" => "other"}}

    conn = http_read(plug, low, @modern, "vault://a/public")
    assert conn.status == 200

    assert [%{"text" => "vault-template:public"}] =
             Jason.decode!(conn.resp_body)["result"]["contents"]

    assert_receive {:resource_handler, :vault_template, "vault://a/public", %{"path" => "public"}}
  end

  test "static URIs are normalized at registration and malformed percent-encoding is refused", %{
    server: server,
    config: config
  } do
    parent = self()

    assert :ok =
             Server.register_resource(server, "norm-alias", %{
               uri: "URN:norm/%61/x%2fy",
               required_scopes: [@reports],
               handler: fn %{uri: uri}, _context ->
                 send(parent, {:resource_handler, :norm_static, uri})
                 {:ok, %{"contents" => [%{"uri" => uri, "text" => "norm"}]}}
               end
             })

    assert :ok =
             Server.register_resource_template(server, "urn:norm/{+rest}", %{
               required_scopes: [@documents],
               handler: fn %{uri: uri, params: params}, _context ->
                 send(parent, {:resource_handler, :norm_template, uri, params})
                 {:ok, %{"contents" => [%{"uri" => uri, "text" => "norm-template"}]}}
               end
             })

    assert {:ok, stored} =
             Server.snapshot(server) |> Map.fetch!(:resource) |> Map.fetch("norm-alias")

    assert stored.uri == "urn:norm/a/x%2Fy"

    for bad_uri <- ["urn:bad/%ZZ", "urn:bad/%2", "urn:bad/%", "urn:bad/%2e%2e/secret"] do
      assert {:error, {:invalid_definition, :uri}} =
               Server.register_resource(server, "bad-" <> bad_uri, %{uri: bad_uri})
    end

    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        auth: [config: config, resource: @resource],
        scope_policy: %{"resources/read" => :selected_definition}
      )

    documents = token(config, [@documents])
    reports = token(config, [@reports])

    # Denied caller cannot bypass normalized registered static via raw or lowercase hex spelling.
    for uri <- ["urn:norm/a/x%2Fy", "urn:norm/a/x%2fy", "URN:norm/%61/x%2fy"] do
      conn = http_read(plug, documents, @modern, uri)
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["error"]["code"] == -32602
      refute_receive {:resource_handler, _, _}
      refute_receive {:resource_handler, _, _, _}
    end

    # Authorized caller matches across equivalent normalized spellings.
    conn = http_read(plug, reports, @modern, "urn:norm/a/x%2fy")
    assert conn.status == 200
    assert [%{"text" => "norm"}] = Jason.decode!(conn.resp_body)["result"]["contents"]
    assert_receive {:resource_handler, :norm_static, "urn:norm/a/x%2fy"}

    # Malformed percent-encoding and encoded dot-dot traversal are refused at read time.
    for bad_uri <- ["urn:shared/%ZZ", "urn:shared/%2", "urn:shared/%", "urn:shared/%2e%2e/item"] do
      conn = http_read(plug, documents, @modern, bad_uri)
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["code"] == -32602
      assert body["error"]["data"]["reason"] == "unsafe_resource_uri"
      refute_receive {:resource_handler, _, _}
      refute_receive {:resource_handler, _, _, _}
    end
  end

  defp token(config, scopes) do
    AttestoMCP.Test.Factory.access_token(config, scopes: scopes)
  end

  defp http_read(plug, access_token, version, uri, opts \\ []) do
    params = %{"uri" => uri}

    params =
      if version == @modern do
        Map.put(params, "_meta", %{
          "io.modelcontextprotocol/protocolVersion" => @modern,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        })
      else
        params
      end

    payload = %{
      "jsonrpc" => "2.0",
      "id" => :erlang.unique_integer([:positive]),
      "method" => "resources/read",
      "params" => params
    }

    conn =
      conn(:post, "/mcp", Jason.encode!(payload))
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> access_token)
      |> put_req_header("mcp-protocol-version", version)

    conn =
      if version == @modern do
        conn
        |> put_req_header("mcp-method", "resources/read")
        |> put_req_header("mcp-name", uri)
      else
        conn
      end

    conn =
      case Keyword.get(opts, :session_id) do
        nil -> conn
        session -> put_req_header(conn, "mcp-session-id", session)
      end

    Server.Plug.call(conn, plug)
  end

  defp initialize_legacy_session(plug, access_token, version) do
    init_payload = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => version,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "d4-test", "version" => "1"}
      }
    }

    init_conn =
      conn(:post, "/mcp", Jason.encode!(init_payload))
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> access_token)
      |> put_req_header("mcp-protocol-version", version)
      |> Server.Plug.call(plug)

    assert init_conn.status == 200
    session = init_conn |> get_resp_header("mcp-session-id") |> List.first()

    notify_payload = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/initialized",
      "params" => %{}
    }

    notify_conn =
      conn(:post, "/mcp", Jason.encode!(notify_payload))
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> access_token)
      |> put_req_header("mcp-protocol-version", version)
      |> put_req_header("mcp-session-id", session)
      |> Server.Plug.call(plug)

    assert notify_conn.status == 202
    session
  end
end
