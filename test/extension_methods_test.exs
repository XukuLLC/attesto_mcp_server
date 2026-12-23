defmodule AttestoMCP.Server.ExtensionMethodsTest do
  # The token factory installs its signing key globally.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AttestoMCP.Server
  alias AttestoMCP.Server.{API, Result}

  @resource "https://mcp.example.com/mcp"
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @method "com.example/reports/export"
  @extension "com.example/reports"
  @scope "reports.read"

  setup do
    parent = self()
    {:ok, server} = Server.start_link([])

    definition = %{
      extension: @extension,
      required_scopes: [@scope],
      params_schema: %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "string"}},
        "required" => ["id"],
        "additionalProperties" => false
      },
      handler: fn params, context ->
        send(parent, {:handler, params, context})

        case params["id"] do
          "missing" -> {:error, Result.error("No such report", "missing")}
          "crash" -> {:error, "db password wrong"}
          "text" -> {:ok, "not an object"}
          id -> {:ok, %{report: id}}
        end
      end
    }

    %{server: server, definition: definition}
  end

  defp call(server, params, opts \\ []) do
    version = Keyword.get(opts, :version, @modern)

    params =
      if version == @modern do
        Map.put(params, "_meta", %{
          "io.modelcontextprotocol/protocolVersion" => @modern,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        })
      else
        params
      end

    {1, response} =
      Server.dispatch(
        server,
        %{kind: :request, id: 1, method: Keyword.get(opts, :method, @method), params: params},
        %{principal: "user", scopes: Keyword.get(opts, :scopes, [@scope])},
        version: version
      )

    response
  end

  test "a registered method is advertised and called on each revision", context do
    %{server: server, definition: definition} = context
    assert %{"error" => %{"code" => -32_601}} = call(server, %{"id" => "1"})
    assert :ok = API.register_method(server, @method, definition)

    assert %{"result" => %{"report" => "1", "resultType" => "complete"}} =
             call(server, %{"id" => "1"})

    assert_receive {:handler, %{"id" => "1"} = params, %{principal: "user"}}
    refute Map.has_key?(params, "_meta")

    assert %{"result" => result} = call(server, %{"id" => "1"}, version: @legacy)
    assert result == %{"report" => "1"}

    assert %{@extension => %{}} =
             call(server, %{}, method: "server/discover")["result"]["capabilities"]["extensions"]
  end

  test "scopes, authorize and params are checked before the handler", context do
    %{server: server, definition: definition} = context
    :ok = API.register_method(server, @method, definition)

    assert %{"error" => %{"code" => -32_003, "data" => %{"required_scopes" => [@scope]}}} =
             call(server, %{"id" => "1"}, scopes: [])

    assert %{"error" => %{"code" => -32_602}} = call(server, %{"id" => 1})

    :ok =
      API.register_method(
        server,
        "com.example/hidden",
        Map.put(definition, :authorize, fn _context -> false end)
      )

    assert %{"error" => %{"code" => -32_601}} =
             call(server, %{"id" => "1"}, method: "com.example/hidden")

    refute_received {:handler, _, _}
  end

  test "handler failures and invalid results", context do
    %{server: server, definition: definition} = context
    :ok = API.register_method(server, @method, definition)

    assert %{"error" => %{"code" => -32_000, "message" => "No such report"}} =
             call(server, %{"id" => "missing"})

    assert %{"error" => %{"code" => -32_603} = error} = call(server, %{"id" => "crash"})
    refute inspect(error) =~ "password"
    assert %{"error" => %{"code" => -32_603}} = call(server, %{"id" => "text"})
  end

  test "registration refuses reserved names and unscoped methods", context do
    %{server: server, definition: definition} = context

    for name <- ~w(
          tools/export tools/call Tasks/get events/poll notifications/x server/x ping
          com.example com.example/ /x com.example//x
        ) ++ ["com.example/a b", "com.example/x\n"] do
      assert {:error, {:invalid_definition, _}} = API.register_method(server, name, definition),
             name
    end

    for bad <- [
          %{required_scopes: []},
          %{alternative_scope_sets: [["other"]]},
          %{extension: nil},
          %{extension: "no-slash"},
          %{extension: "io.modelcontextprotocol/tasks"},
          %{handler: nil},
          %{name: "tools/call"},
          %{authorise: fn _context -> false end},
          %{params_schema: %{"type" => 1}}
        ] do
      assert {:error, _} = API.register_method(server, @method, Map.merge(definition, bad))
    end
  end

  test "HTTP answers a missing scope with a step-up challenge", context do
    %{server: server, definition: definition} = context
    :ok = API.register_method(server, @method, definition)
    config = AttestoMCP.Test.Factory.config()

    plug =
      Server.Plug.init(server: server, path: "/mcp", auth: [config: config, resource: @resource])

    refused = post(plug, config, ["other"], @method)
    assert refused.status == 403
    assert [challenge] = get_resp_header(refused, "www-authenticate")
    assert challenge =~ "insufficient_scope"
    assert challenge =~ @scope

    allowed = post(plug, config, [@scope], @method)
    assert allowed.status == 200
    assert %{"result" => %{"report" => "1"}} = Jason.decode!(allowed.resp_body)

    assert post(plug, config, [@scope], "com.example/unknown").status == 404
  end

  defp post(plug, config, scopes, method) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => %{
        "id" => "1",
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => @modern,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    conn(:post, "/mcp", Jason.encode!(body))
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", @modern)
    |> put_req_header("mcp-method", method)
    |> put_req_header(
      "authorization",
      "Bearer " <> AttestoMCP.Test.Factory.access_token(config, scopes: scopes)
    )
    |> Server.Plug.call(plug)
  end
end
