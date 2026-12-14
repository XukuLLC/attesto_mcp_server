defmodule AttestoMCP.Server.AppTestHelpersTest do
  use ExUnit.Case, async: true

  import AttestoMCP.Server.TestSupport.ServerCase, only: [start_server: 0, start_server: 1]

  alias AttestoMCP.Server
  alias AttestoMCP.Server.{API, Test}

  @uri "ui://example/board"
  @mime "text/html;profile=mcp-app"
  @html "<!doctype html><html><title>Board</title></html>"

  test "the same catalog supports an app client and a text-only client" do
    tool = %{
      _meta: %{"com.example/category" => "boards"},
      handler: fn _, context ->
        if API.apps_supported?(context), do: {:ok, "Board ready"}, else: {:ok, "Three cards"}
      end
    }

    refresh = API.app_only!({:tool, "refresh", handler: fn _, _ -> {:ok, "Updated"} end})
    linked = API.app_registrations!("show", tool, uri: @uri, html: @html, prefers_border: false)
    server = start_server(registrations: linked ++ [refresh])
    client = Test.app_client()

    assert Test.read_app!(server, "show") == %{
             uri: @uri,
             html: @html,
             _meta: %{"ui" => %{"prefersBorder" => false}}
           }

    assert %{"result" => %{"content" => [%{"text" => "Board ready"}]}} =
             Test.call_tool(server, "show", %{}, client)

    assert %{"result" => %{"content" => [%{"text" => "Updated"}]}} =
             Test.call_tool(server, "refresh", %{}, client)

    assert %{"result" => %{"tools" => [%{"name" => "show"} = fallback]}} = Test.list_tools(server)
    assert fallback["_meta"] == %{"com.example/category" => "boards"}

    assert %{"result" => %{"content" => [%{"text" => "Three cards"}]}} =
             Test.call_tool(server, "show", %{})

    assert %{"error" => %{"code" => -32_602}} = Test.call_tool(server, "refresh", %{})

    assert_raise ArgumentError, ~r/_meta.ui.resourceUri/, fn ->
      Test.read_app!(server, "show", client_capabilities: %{})
    end
  end

  test "read_app! follows paginated links with the same request context and never calls the tool" do
    server = start_server(page_size: 1)
    parent = self()

    tool = %{
      required_scopes: ["board.read"],
      authorize: fn context ->
        context.principal == "owner" and context.tenant == "example" and
          context.host_context == %{account: 7} and
          context.request_meta["com.example/test"] == true and
          Server.apps_supported?(context)
      end,
      handler: fn _, _ -> send(parent, :called_tool) end
    }

    :ok = API.register_tool(server, "alpha", %{})

    :ok =
      API.register_app(server, "beta", %{}, uri: "ui://example/other", html: "<html>Other</html>")

    :ok = API.register_app(server, "show", tool, uri: @uri, html: fn -> @html end)

    opts = [
      principal: "owner",
      tenant: "example",
      host_context: %{account: 7},
      scopes: ["board.read"],
      meta: %{"com.example/test" => true},
      request_id: "read-board"
    ]

    assert Test.read_app!(server, "show", opts) == %{uri: @uri, html: @html, _meta: %{}}
    refute_received :called_tool

    assert_raise ArgumentError, ~r/tools\/list did not include "show"/, fn ->
      Test.read_app!(server, "show", Keyword.delete(opts, :scopes))
    end
  end

  test "read_app! uses presented links and decodes base64 resource content" do
    server =
      start_server(
        tool_presentation: fn _, _ ->
          {:ok, %{"_meta" => %{"ui" => %{"resourceUri" => @uri}}}}
        end
      )

    :ok = API.register_tool(server, "show", %{})

    :ok =
      API.register_resource(server, @uri, %{
        handler: fn _, _ ->
          {:ok, %{"uri" => @uri, "mimeType" => @mime, "blob" => Base.encode64(@html)}}
        end
      })

    assert Test.read_app!(server, "show") == %{uri: @uri, html: @html, _meta: %{}}
  end

  test "read_app! reports setup, discovery, link, and read failures at the failing step" do
    server = start_server()
    :ok = API.register_tool(server, "plain", %{})
    :ok = API.register_app(server, "show", %{}, uri: @uri, html: fn -> {:error, :unavailable} end)

    assert_raise ArgumentError, ~r/tool name/, fn -> Test.read_app!(server, "") end

    assert_raise ArgumentError, ~r/duplicate/, fn ->
      Test.read_app!(server, "show", scopes: [], scopes: [])
    end

    assert_raise ArgumentError, ~r/tools\/list failed.*-32602/, fn ->
      Test.read_app!(server, "show", client_capabilities: %{"extensions" => []})
    end

    assert_raise ArgumentError, ~r/plain.*_meta.ui.resourceUri/, fn ->
      Test.read_app!(server, "plain")
    end

    assert_raise ArgumentError,
                 ~r/resources\/read failed.*board.*-32603.*resource_handler_failure/,
                 fn ->
                   Test.read_app!(server, "show")
                 end
  end

  test "read_app! rejects invalid documents and responses for a different URI or media type" do
    for content <- [
          %{"uri" => @uri, "mimeType" => @mime, "text" => "fragment"},
          %{"uri" => @uri, "mimeType" => "text/html", "text" => @html},
          %{"uri" => "ui://example/other", "mimeType" => @mime, "text" => @html}
        ] do
      server = start_server()
      :ok = API.register_tool(server, "show", %{_meta: %{"ui" => %{"resourceUri" => @uri}}})
      :ok = API.register_resource(server, @uri, %{handler: fn _, _ -> {:ok, content} end})

      assert_raise ArgumentError, ~r/resources\/read.*valid text\/html/, fn ->
        Test.read_app!(server, "show")
      end
    end
  end
end
