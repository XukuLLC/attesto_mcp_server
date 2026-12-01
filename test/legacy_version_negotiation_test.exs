defmodule AttestoMCP.Server.LegacyVersionNegotiationTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.Stdio

  @resource "https://mcp.example.com/mcp"
  @latest "2025-11-25"
  @oldest "2025-06-18"
  @modern "2026-07-28"

  describe "legacy initialize negotiation" do
    test "answers the latest enabled revision for an unsupported request" do
      {:ok, server} = Server.start_link([])

      for requested <- ["2024-11-05", "2025-03-26", "2025-09-01", "2099-12-31", "draft"] do
        assert {1, %{"result" => %{"protocolVersion" => @latest}}} =
                 initialize(server, requested),
               "#{requested} should negotiate #{@latest}"
      end
    end

    test "keeps answering a supported request with the same revision" do
      {:ok, server} = Server.start_link([])

      for version <- [@latest, @oldest] do
        assert {1, %{"result" => %{"protocolVersion" => ^version}}} =
                 initialize(server, version)
      end
    end

    test "negotiates only among the configured protocol versions" do
      {:ok, oldest_only} = Server.start_link(protocol_versions: [@oldest])

      for requested <- ["2024-11-05", @latest, "2099-12-31"] do
        assert {1, %{"result" => %{"protocolVersion" => @oldest}}} =
                 initialize(oldest_only, requested)
      end

      {:ok, modern_only} = Server.start_link(protocol_versions: [@modern])

      assert {1, %{"error" => %{"code" => -32022, "data" => data}}} =
               initialize(modern_only, "2024-11-05")

      assert data == %{"requested" => "2024-11-05", "supported" => [@modern]}
    end

    test "a session-bound initialize naming the modern revision is still rejected" do
      {:ok, server} = Server.start_link([])

      assert {1, %{"error" => %{"code" => -32022, "data" => %{"requested" => @modern}}}} =
               initialize(server, @modern)
    end

    test "client capabilities are validated against the negotiated revision" do
      {:ok, server} = Server.start_link([])

      # 2025-11-25 requires sampling.tools to be an object; 2025-06-18 does not
      # define it.
      capabilities = %{"sampling" => %{"tools" => true}}

      assert {1, %{"result" => %{"protocolVersion" => @oldest}}} =
               initialize(server, @oldest, capabilities)

      assert {1, %{"error" => %{"code" => -32602, "data" => data}}} =
               initialize(server, "2024-11-05", capabilities)

      assert data["reason"] == "invalid_initialize_params"

      {:ok, oldest_only} = Server.start_link(protocol_versions: [@oldest])

      assert {1, %{"result" => %{"protocolVersion" => @oldest}}} =
               initialize(oldest_only, "2024-11-05", capabilities)
    end

    test "the initialize callback sees the requested revision before negotiation commits" do
      parent = self()

      {:ok, server} =
        Server.start_link(
          initialize_callback: fn _context, params ->
            send(parent, {:requested, params["protocolVersion"]})
            :ok
          end
        )

      assert {1, %{"result" => %{"protocolVersion" => @latest}}} =
               initialize(server, "2024-11-05")

      assert_received {:requested, "2024-11-05"}
    end
  end

  describe "Streamable HTTP" do
    setup do
      {:ok, server} = Server.start_link([])

      assert :ok =
               Server.register_tool(server, "negotiated_tool", %{
                 handler: fn _, _ -> {:ok, "ok"} end
               })

      config = AttestoMCP.Test.Factory.config()
      token = AttestoMCP.Test.Factory.access_token(config, scopes: AttestoMCP.Scopes.all())

      plug =
        AttestoMCP.Server.Plug.init(
          server: server,
          path: "/mcp",
          auth: [config: config, resource: @resource]
        )

      %{server: server, plug: plug, token: token, config: config}
    end

    test "a Copilot Studio initialize for 2024-11-05 negotiates 2025-11-25 and keeps working",
         %{plug: plug, token: token} do
      # The initialize body and headers Microsoft Copilot Studio sends: an old
      # revision, no MCP-Protocol-Version header and no session.
      initialize =
        post(plug, token, %{
          "jsonrpc" => "2.0",
          "id" => 0,
          "method" => "initialize",
          "params" => %{
            "protocolVersion" => "2024-11-05",
            "capabilities" => %{
              "extensions" => %{
                "io.modelcontextprotocol/ui" => %{"mimeTypes" => ["text/html;profile=mcp-app"]}
              }
            },
            "clientInfo" => %{"name" => "McpToolsListClient", "version" => "1.0.0"}
          }
        })

      assert initialize.status == 200
      assert Jason.decode!(initialize.resp_body)["result"]["protocolVersion"] == @latest
      assert [session_id] = get_resp_header(initialize, "mcp-session-id")

      initialized =
        post(
          plug,
          token,
          %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
          session_id: session_id
        )

      assert initialized.status == 202

      listed =
        post(
          plug,
          token,
          %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}},
          session_id: session_id
        )

      assert listed.status == 200
      assert [%{"name" => "negotiated_tool"}] = Jason.decode!(listed.resp_body)["result"]["tools"]

      # The session is bound to the negotiated revision, not the requested one.
      mismatched =
        post(
          plug,
          token,
          %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list", "params" => %{}},
          session_id: session_id,
          protocol_version: @oldest
        )

      assert mismatched.status == 400

      matched =
        post(
          plug,
          token,
          %{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list", "params" => %{}},
          session_id: session_id,
          protocol_version: @latest
        )

      assert matched.status == 200
    end

    test "2025-03-26 negotiates 2025-11-25", %{plug: plug, token: token} do
      {session_id, version} = initialize_http(plug, token, "2025-03-26")
      assert version == @latest
      assert is_binary(session_id)
    end

    test "a newer unknown revision negotiates 2025-11-25 and binds the session to it",
         %{plug: plug, token: token} do
      {session_id, version} = initialize_http(plug, token, "2099-12-31")
      assert version == @latest

      assert post(
               plug,
               token,
               %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
               session_id: session_id
             ).status == 202

      listed =
        post(
          plug,
          token,
          %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}},
          session_id: session_id,
          protocol_version: @latest
        )

      assert listed.status == 200
    end

    test "supported revisions are answered unchanged", %{plug: plug, token: token} do
      for version <- [@latest, @oldest] do
        assert {_session_id, ^version} = initialize_http(plug, token, version)
      end
    end

    test "an unsupported MCP-Protocol-Version header is still rejected without a session",
         %{server: server, plug: plug, token: token} do
      sessions_before = Server.stats(server).sessions

      rejected =
        post(plug, token, initialize_body("2024-11-05"), protocol_version: "2024-11-05")

      assert rejected.status == 400
      assert get_resp_header(rejected, "mcp-session-id") == []
      assert Server.stats(server).sessions == sessions_before
    end
  end

  describe "stdio" do
    test "an older revision negotiates 2025-11-25 and the session keeps working" do
      {:ok, server} = Server.start_link([])

      assert :ok =
               Server.register_tool(server, "negotiated_tool", %{
                 handler: fn _, _ -> {:ok, "ok"} end
               })

      lines = [
        initialize_body("2025-03-26"),
        %{"jsonrpc" => "2.0", "method" => "notifications/initialized", "params" => %{}},
        %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list", "params" => %{}}
      ]

      source = start_supervised!({Agent, fn -> lines end})

      input = fn ->
        Agent.get_and_update(source, fn
          [line | rest] ->
            Process.sleep(100)
            {Jason.encode!(line) <> "\n", rest}

          [] ->
            {:eof, []}
        end)
      end

      output =
        capture_io(fn -> Stdio.run(server, principal: "stdio-negotiation", input: input) end)

      messages = output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      assert Enum.find(messages, &(&1["id"] == 1))["result"]["protocolVersion"] == @latest

      assert [%{"name" => "negotiated_tool"}] =
               Enum.find(messages, &(&1["id"] == 2))["result"]["tools"]
    end
  end

  defp initialize(server, version, capabilities \\ %{}) do
    Server.dispatch(
      server,
      %{
        kind: :request,
        id: 1,
        method: "initialize",
        params: %{
          "protocolVersion" => version,
          "capabilities" => capabilities,
          "clientInfo" => %{"name" => "negotiation-test", "version" => "1.0"}
        }
      },
      %{principal: "negotiation"},
      version: @latest
    )
  end

  defp initialize_body(version) do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => version,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "negotiation-test", "version" => "1.0"}
      }
    }
  end

  defp initialize_http(plug, token, version) do
    conn = post(plug, token, initialize_body(version))
    assert conn.status == 200
    assert [session_id] = get_resp_header(conn, "mcp-session-id")
    {session_id, Jason.decode!(conn.resp_body)["result"]["protocolVersion"]}
  end

  defp post(plug, token, body, opts \\ []) do
    conn =
      conn(:post, "/mcp", Jason.encode!(body))
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("accept", "application/json,text/event-stream")
      |> put_req_header("content-type", "application/json")

    conn =
      case Keyword.get(opts, :session_id) do
        nil -> conn
        id -> put_req_header(conn, "mcp-session-id", id)
      end

    conn =
      case Keyword.get(opts, :protocol_version) do
        nil -> conn
        version -> put_req_header(conn, "mcp-protocol-version", version)
      end

    AttestoMCP.Server.Plug.call(conn, plug)
  end
end
