defmodule AttestoMCP.Server.SessionIdFormatTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.Session

  @resource "https://mcp.example.com/mcp"
  @legacy "2025-11-25"

  defmodule StrictStubStore do
    @behaviour AttestoMCP.Server.SessionStore

    @impl true
    def load(owner, key) do
      send(owner, {:store_called, :load, key})
      :not_found
    end

    @impl true
    def save(owner, key, _record) do
      send(owner, {:store_called, :save, key})
      :ok
    end

    @impl true
    def delete(owner, key) do
      send(owner, {:store_called, :delete, key})
      :ok
    end

    @impl true
    def update(owner, key, _fun) do
      send(owner, {:store_called, :update, key})
      :not_found
    end

    @impl true
    def update_ttl(owner, key, _now) do
      send(owner, {:store_called, :update_ttl, key})
      :not_found
    end

    @impl true
    def list_active(owner) do
      send(owner, {:store_called, :list_active})
      {:ok, []}
    end

    @impl true
    def cleanup_expired(_owner), do: {:ok, []}
  end

  setup do
    {:ok, server} = Server.start_link(session_store: {StrictStubStore, self()})
    config = AttestoMCP.Test.Factory.config()

    plug =
      Server.Plug.init(
        server: server,
        path: "/mcp",
        auth: [config: config, resource: @resource]
      )

    token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())

    on_exit(fn ->
      if Process.alive?(server) do
        try do
          GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    %{server: server, plug: plug, token: token}
  end

  test "Session.valid_id?/1 matches only 32-character unpadded base64url session ids" do
    generated = Session.new("usr_alice", nil).id
    assert byte_size(generated) == 32
    assert Session.valid_id?(generated)

    assert Session.valid_id?("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123-_")
    assert Session.valid_id?("abcdefghijklmnopqrstuvwxyz456789")

    for bad <- [
          nil,
          123,
          "",
          "nope",
          String.duplicate("A", 31),
          String.duplicate("A", 33),
          String.duplicate("A", 31) <> "=",
          String.duplicate("A", 31) <> "+",
          String.duplicate("A", 31) <> "/",
          String.duplicate("A", 31) <> " ",
          String.duplicate("A", 31) <> "\u0000",
          String.duplicate("A", 8_000),
          "../../x",
          "constructor",
          "__proto__"
        ] do
      refute Session.valid_id?(bad)
    end
  end

  test "malformed Mcp-Session-Id is refused with 404 before any store lookup on POST, GET, and DELETE",
       %{plug: plug, token: token} do
    malformed_ids = [
      "",
      "nope",
      String.duplicate("A", 31),
      String.duplicate("A", 33),
      String.duplicate("A", 31) <> "=",
      String.duplicate("A", 31) <> "+",
      String.duplicate("A", 31) <> "/",
      String.duplicate("A", 31) <> " ",
      String.duplicate("A", 31) <> "\u0000",
      "../../x",
      "constructor",
      "__proto__",
      String.duplicate("A", 8_000)
    ]

    for id <- malformed_ids do
      post_conn = post_legacy(plug, token, "tools/list", %{}, id)
      assert post_conn.status == 404
      body = Jason.decode!(post_conn.resp_body)
      assert body["error"]["code"] == -32600
      assert body["error"]["data"] == %{"reason" => "session_not_found"}
      refute_receive {:store_called, _, _}

      ping_conn = post_legacy(plug, token, "ping", %{}, id)
      assert ping_conn.status == 404

      assert Jason.decode!(ping_conn.resp_body)["error"]["data"] == %{
               "reason" => "session_not_found"
             }

      refute_receive {:store_called, _, _}

      get_conn = get_legacy(plug, token, id)
      assert get_conn.status == 404
      assert get_conn.resp_body == "session not found"
      refute_receive {:store_called, _, _}

      delete_conn = delete_legacy(plug, token, id)
      assert delete_conn.status == 404
      assert delete_conn.resp_body == "session not found"
      refute_receive {:store_called, _, _}
    end

    # A valid-format unknown id DOES reach the store and returns the exact same 404.
    valid_unknown = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)

    post_valid = post_legacy(plug, token, "tools/list", %{}, valid_unknown)
    assert post_valid.status == 404

    assert Jason.decode!(post_valid.resp_body)["error"]["data"] == %{
             "reason" => "session_not_found"
           }

    assert_receive {:store_called, :load, {_ns, ^valid_unknown}}

    get_valid = get_legacy(plug, token, valid_unknown)
    assert get_valid.status == 404
    assert get_valid.resp_body == "session not found"
    assert_receive {:store_called, :load, {_ns, ^valid_unknown}}

    delete_valid = delete_legacy(plug, token, valid_unknown)
    assert delete_valid.status == 404
    assert delete_valid.resp_body == "session not found"
    assert_receive {:store_called, :load, {_ns, ^valid_unknown}}
  end

  test "initialize with a malformed Mcp-Session-Id is still refused as initialize_session_forbidden",
       %{plug: plug, token: token} do
    conn =
      post_legacy(
        plug,
        token,
        "initialize",
        %{
          "protocolVersion" => @legacy,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test", "version" => "1"}
        },
        "attacker-chosen-id"
      )

    assert conn.status == 400

    assert Jason.decode!(conn.resp_body)["error"]["data"] == %{
             "reason" => "initialize_session_forbidden"
           }

    refute_receive {:store_called, _, _}
  end

  defp post_legacy(plug, token, method, params, session_id) do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => :erlang.unique_integer([:positive]),
      "method" => method,
      "params" => params
    }

    conn(:post, "/mcp", Jason.encode!(payload))
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @legacy)
    |> put_req_header("mcp-session-id", session_id)
    |> Server.Plug.call(plug)
  end

  defp get_legacy(plug, token, session_id) do
    conn(:get, "/mcp")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("accept", "text/event-stream")
    |> put_req_header("mcp-protocol-version", @legacy)
    |> put_req_header("mcp-session-id", session_id)
    |> Server.Plug.call(plug)
  end

  defp delete_legacy(plug, token, session_id) do
    conn(:delete, "/mcp")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @legacy)
    |> put_req_header("mcp-session-id", session_id)
    |> Server.Plug.call(plug)
  end
end
