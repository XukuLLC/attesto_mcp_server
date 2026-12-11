defmodule AttestoMCP.Server.LegacyStreamExpiryTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server

  @resource "https://mcp.example.com/mcp"
  @legacy "2025-11-25"

  setup do
    {:ok, server} = Server.start_link([])
    config = AttestoMCP.Test.Factory.config()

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

  test "silent legacy GET stream closes at captured token exp and releases its slot", %{
    server: server,
    config: config
  } do
    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        legacy_keepalive_ms: 100,
        auth: [config: config, resource: @resource]
      )

    token = mint_short_lived_token(config, 1)
    session_id = initialize_legacy_session(plug, token)

    parent = self()
    stream_pid = start_legacy_stream(parent, plug, token, session_id)
    assert :ok = await_legacy_streams(server, 1)

    assert_receive {:legacy_stream_done, conn}, 3_000
    assert conn.status == 200
    refute Process.alive?(stream_pid)
    assert :ok = await_legacy_streams(server, 0)
  end

  test "legacy GET stream delivers before exp and closes at exp without holding a slot", %{
    server: server,
    config: config
  } do
    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        legacy_keepalive_ms: 100,
        auth: [config: config, resource: @resource]
      )

    token = mint_short_lived_token(config, 2)
    session_id = initialize_legacy_session(plug, token)

    parent = self()
    _stream_pid = start_legacy_stream(parent, plug, token, session_id)
    assert :ok = await_legacy_streams(server, 1)

    assert :ok =
             Server.register_tool(server, "before_expiry", %{
               input_schema: %{"type" => "object"},
               handler: fn _, _ -> {:ok, "ok"} end
             })

    assert_receive {:legacy_stream_done, conn}, 4_000
    assert conn.status == 200
    assert String.contains?(conn.resp_body, "notifications/tools/list_changed")
    assert :ok = await_legacy_streams(server, 0)
  end

  test "legacy GET stream closes on delivery when captured token fails reauthorization before exp",
       %{
         server: server,
         config: config
       } do
    revoked = :atomics.new(1, [])

    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        legacy_keepalive_ms: 5_000,
        auth: [
          config: config,
          resource: @resource,
          principal: fn claims, _sender ->
            if :atomics.get(revoked, 1) == 1,
              do: {:error, :revoked},
              else: {:ok, claims["sub"]}
          end
        ]
      )

    token = mint_short_lived_token(config, 60)
    session_id = initialize_legacy_session(plug, token)

    parent = self()
    _stream_pid = start_legacy_stream(parent, plug, token, session_id)
    assert :ok = await_legacy_streams(server, 1)

    :atomics.put(revoked, 1, 1)

    assert :ok =
             Server.register_tool(server, "after_revocation", %{
               input_schema: %{"type" => "object"},
               handler: fn _, _ -> {:ok, "ok"} end
             })

    assert_receive {:legacy_stream_done, conn}, 2_000
    assert conn.status == 200
    refute String.contains?(conn.resp_body, "notifications/tools/list_changed")
    assert :ok = await_legacy_streams(server, 0)
  end

  defp mint_short_lived_token(config, lifetime_seconds) do
    principal = %{
      claims: %{"client_id" => "client-d8b"},
      kind: "user",
      scopes: AttestoMCP.Scopes.all(),
      sub: "usr_d8b"
    }

    {:ok, minted} = Attesto.Token.mint(config, principal, lifetime: lifetime_seconds)
    minted.access_token
  end

  defp initialize_legacy_session(plug, token) do
    init_payload = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @legacy,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "d8b-test", "version" => "1"}
      }
    }

    init_conn =
      conn(:post, "/mcp", Jason.encode!(init_payload))
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> Server.Plug.call(plug)

    assert init_conn.status == 200
    [session_id] = get_resp_header(init_conn, "mcp-session-id")

    notify_payload = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/initialized",
      "params" => %{}
    }

    notify_conn =
      conn(:post, "/mcp", Jason.encode!(notify_payload))
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("mcp-protocol-version", @legacy)
      |> put_req_header("mcp-session-id", session_id)
      |> Server.Plug.call(plug)

    assert notify_conn.status == 202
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

      send(parent, {:legacy_stream_done, Server.Plug.call(conn, plug)})
    end)
  end

  defp await_legacy_streams(server, expected, attempts \\ 100) do
    if Server.stats(server).legacy_streams == expected do
      :ok
    else
      if attempts <= 0 do
        {:error, :timeout}
      else
        Process.sleep(10)
        await_legacy_streams(server, expected, attempts - 1)
      end
    end
  end
end
