defmodule AttestoMCP.Server.HTTPStatusRulesTest do
  # The HTTP statuses MCP 2026-07-28 gives protocol errors on Streamable HTTP
  # (changelog items 16 and 18 as corrected by modelcontextprotocol PR #3697):
  # 400 for a request without a required `_meta` field, 400 for a client
  # capability the request needs and did not declare, and 404 for an unknown
  # method. The token factory installs its signing key globally.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Scopes
  alias AttestoMCP.Server
  alias AttestoMCP.Test.Factory

  @modern "2026-07-28"
  @resource "https://mcp.example.com/mcp"

  setup do
    {:ok, server} = Server.start_link([])
    test = self()

    :ok =
      Server.register_tool(server, "needs_elicitation", %{
        input_schema: %{"type" => "object"},
        handler: fn _arguments, _context ->
          send(test, :needs_elicitation_called)

          {:input_required,
           %{
             "confirm" => %{
               "method" => "elicitation/create",
               "params" => %{"message" => "confirm", "requestedSchema" => %{"type" => "object"}}
             }
           }}
        end
      })

    :ok =
      Server.register_tool(server, "progress_then_elicitation", %{
        input_schema: %{"type" => "object"},
        handler: fn _arguments, context ->
          :ok = context.progress.("p-2", 1, 2)

          {:input_required,
           %{
             "confirm" => %{
               "method" => "elicitation/create",
               "params" => %{"message" => "confirm", "requestedSchema" => %{"type" => "object"}}
             }
           }}
        end
      })

    :ok =
      Server.register_tool(server, "echo", %{
        input_schema: %{"type" => "object"},
        handler: fn _arguments, _context -> {:ok, "done"} end
      })

    config = Factory.config()
    token = Factory.access_token(config, scopes: Scopes.all())

    plug =
      Server.Plug.init(server: server, path: "/mcp", auth: [config: config, resource: @resource])

    %{plug: plug, token: token}
  end

  defp meta(overrides \\ %{}) do
    Map.merge(
      %{
        "io.modelcontextprotocol/protocolVersion" => @modern,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      },
      overrides
    )
  end

  defp post(context, method, params, name \\ nil) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => method, "params" => params})

    conn =
      conn(:post, "/mcp", body)
      |> put_req_header("authorization", "Bearer " <> context.token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", @modern)
      |> put_req_header("mcp-method", method)

    conn = if name, do: put_req_header(conn, "mcp-name", name), else: conn
    Server.Plug.call(conn, context.plug)
  end

  defp content_type(conn), do: conn |> get_resp_header("content-type") |> List.first()

  defp sse_messages(conn) do
    for "data: " <> data <- String.split(conn.resp_body, "\n"), do: Jason.decode!(data)
  end

  test "a request without a required _meta field is 400 with -32602", context do
    for params <- [
          %{},
          %{"_meta" => Map.delete(meta(), "io.modelcontextprotocol/protocolVersion")},
          %{"_meta" => Map.delete(meta(), "io.modelcontextprotocol/clientCapabilities")}
        ] do
      conn = post(context, "tools/list", params)
      assert conn.status == 400, inspect(params)
      assert %{"error" => %{"code" => -32_602}} = Jason.decode!(conn.resp_body)
    end
  end

  test "an unknown method is 404 with -32601", context do
    conn = post(context, "unknown/method", %{"_meta" => meta()})
    assert conn.status == 404
    assert %{"error" => %{"code" => -32_601}} = Jason.decode!(conn.resp_body)
  end

  test "a capability the client did not declare is 400 with -32021", context do
    params = %{"name" => "needs_elicitation", "arguments" => %{}, "_meta" => meta()}
    conn = post(context, "tools/call", params, "needs_elicitation")
    assert conn.status == 400

    assert %{"error" => %{"code" => -32_021, "data" => %{"requiredCapabilities" => required}}} =
             Jason.decode!(conn.resp_body)

    assert Map.has_key?(required, "elicitation")
  end

  test "it is 400 too when the request asked for progress and nothing was sent yet", context do
    params = %{
      "name" => "needs_elicitation",
      "arguments" => %{},
      "_meta" => meta(%{"progressToken" => "p-1"})
    }

    conn = post(context, "tools/call", params, "needs_elicitation")
    assert_received :needs_elicitation_called
    assert conn.status == 400
    assert content_type(conn) =~ "application/json"
    assert %{"error" => %{"code" => -32_021}} = Jason.decode!(conn.resp_body)
  end

  test "a stream that has sent a message keeps 200 and carries the error", context do
    params = %{
      "name" => "progress_then_elicitation",
      "arguments" => %{},
      "_meta" => meta(%{"progressToken" => "p-2"})
    }

    conn = post(context, "tools/call", params, "progress_then_elicitation")
    assert conn.status == 200
    assert content_type(conn) =~ "text/event-stream"

    assert [%{"method" => "notifications/progress"}, %{"error" => %{"code" => -32_021}}] =
             sse_messages(conn)
  end

  test "a successful request that asked for progress is still a stream", context do
    params = %{"name" => "echo", "arguments" => %{}, "_meta" => meta(%{"progressToken" => "p-3"})}
    conn = post(context, "tools/call", params, "echo")
    assert conn.status == 200
    assert content_type(conn) =~ "text/event-stream"
    assert [%{"result" => %{"content" => [%{"text" => "done"}]}}] = sse_messages(conn)
  end
end
