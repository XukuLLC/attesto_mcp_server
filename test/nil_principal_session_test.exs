defmodule AttestoMCP.Server.NilPrincipalSessionTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.InteractionOwner
  alias AttestoMCP.Server.Session

  @resource "https://mcp.example.com/mcp"
  @legacy "2025-11-25"

  setup do
    {:ok, server} = Server.start_link([])

    on_exit(fn ->
      if Process.alive?(server) do
        try do
          GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    %{server: server}
  end

  test "refuses legacy session creation when resolved principal binding is nil", %{server: server} do
    plug = nil_principal_plug(server)

    conn =
      post_legacy(plug, "token-one", "initialize", %{
        "protocolVersion" => @legacy,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "nil-client", "version" => "1"}
      })

    assert conn.status == 403
    assert conn.resp_body == "forbidden"
    assert get_resp_header(conn, "mcp-session-id") == []
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "vary") == ["authorization"]
    assert Server.stats(server).sessions == 0
  end

  test "refuses legacy session resumption on POST, GET, and DELETE when resolved principal binding is nil",
       %{server: server} do
    {:ok, session} =
      Server.new_session(
        server,
        %InteractionOwner{
          principal_binding: "usr_alice",
          issuer: "https://auth.example.com",
          subject: "usr_alice",
          client_id: "client-1",
          tenant: nil
        },
        nil
      )

    :ok = Server.set_session_version(server, session.id, @legacy)
    :ok = Server.mark_initialized(server, session.id)

    plug = nil_principal_plug(server)

    post_conn =
      post_legacy(plug, "token-two", "tools/list", %{}, session_id: session.id)

    assert post_conn.status == 403
    assert post_conn.resp_body == "forbidden"
    assert get_resp_header(post_conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(post_conn, "vary") == ["authorization"]

    get_conn =
      conn(:get, "/mcp")
      |> put_req_header("authorization", "Bearer token-two")
      |> put_req_header("accept", "text/event-stream")
      |> put_req_header("mcp-session-id", session.id)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> Server.Plug.call(plug)

    assert get_conn.status == 403
    assert get_conn.resp_body == "forbidden"

    delete_conn =
      conn(:delete, "/mcp")
      |> put_req_header("authorization", "Bearer token-two")
      |> put_req_header("mcp-session-id", session.id)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> Server.Plug.call(plug)

    assert delete_conn.status == 403
    assert delete_conn.resp_body == "forbidden"

    # Alice's session was not deleted or disturbed.
    assert Server.stats(server).sessions == 1
  end

  test "Server.new_session and Session.same_principal? reject nil principal bindings", %{
    server: server
  } do
    nil_owner = %InteractionOwner{
      principal_binding: nil,
      issuer: "https://auth.example.com",
      subject: nil,
      client_id: nil,
      tenant: nil
    }

    assert {:error, :nil_principal} = Server.new_session(server, nil, nil)
    assert {:error, :nil_principal} = Server.new_session(server, nil_owner, nil)

    bare_nil_session = Session.new(nil, nil)
    owner_nil_session = Session.new(nil_owner, nil)
    refute Session.same_principal?(bare_nil_session, nil)
    refute Session.same_principal?(owner_nil_session, nil_owner)

    {:ok, canonical_record} = Session.to_record(owner_nil_session)
    {:ok, restored_nil_session} = Session.from_record(canonical_record)
    assert is_map(restored_nil_session.principal)
    assert Map.has_key?(restored_nil_session.principal, "$attesto_binding_v1")
    refute Session.same_principal?(restored_nil_session, nil_owner)
    refute Session.same_principal?(restored_nil_session, restored_nil_session.principal)
  end

  defp nil_principal_plug(server) do
    config = AttestoMCP.Test.Factory.config()

    Server.Plug.init(
      server: server,
      path: "/mcp",
      auth: [
        config: config,
        resource: @resource,
        verify: fn _config, token, _opts ->
          {:ok,
           %{
             "iss" => "https://auth.example.com",
             "aud" => @resource,
             "jti" => token,
             "scope" => Enum.join(AttestoMCP.Scopes.all(), " "),
             "exp" => System.os_time(:second) + 600
           }}
        end,
        principal: fn _claims, _sender -> {:ok, nil} end
      ]
    )
  end

  defp post_legacy(plug, token, method, params, opts \\ []) do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => :erlang.unique_integer([:positive]),
      "method" => method,
      "params" => params
    }

    conn =
      conn(:post, "/mcp", Jason.encode!(payload))
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-protocol-version", @legacy)

    conn =
      case Keyword.get(opts, :session_id) do
        nil -> conn
        session_id -> put_req_header(conn, "mcp-session-id", session_id)
      end

    Server.Plug.call(conn, plug)
  end
end
