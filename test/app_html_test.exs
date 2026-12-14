defmodule AttestoMCP.Server.AppHTMLTest do
  use ExUnit.Case, async: true

  import AttestoMCP.Server.TestSupport.ServerCase, only: [start_server: 0, start_server: 1]

  alias AttestoMCP.Server.{API, Result, Test}

  @uri "ui://example/board"
  @html "<!doctype html><html lang='en'><title>Board</title></html>"
  @mime "text/html;profile=mcp-app"

  defp tool, do: %{handler: fn _, _ -> {:ok, "Board data"} end}

  @tag :tmp_dir
  test "a startup registration reads the latest build, even if the first read fails", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "board.html")
    on_exit(fn -> File.rm(path) end)
    parent = self()

    html = fn ->
      send(parent, :read_html)
      File.read(path)
    end

    registrations = API.app_registrations!("board", tool(), uri: @uri, html: html)
    server = start_server(registrations: registrations)
    assert %{"result" => %{"resources" => [%{"uri" => @uri}]}} = Test.list_resources(server)
    refute_received :read_html

    assert %{"error" => %{"code" => -32_603, "data" => %{"reason" => "resource_handler_failure"}}} =
             Test.read_resource(server, @uri)

    assert_received :read_html

    for document <- [@html, "<HTML><title>Rebuilt</title></HTML>"] do
      File.write!(path, document)
      assert %{"result" => %{"contents" => [content]}} = Test.read_resource(server, @uri)
      assert content == %{"uri" => @uri, "mimeType" => @mime, "text" => document}
      assert_received :read_html
      refute_received :read_html
    end
  end

  test "static and deferred HTML have identical metadata, contents and cache hints" do
    app = %{
      uri: @uri,
      csp: %{connect_domains: ["https://api.example.test"]},
      permissions: %{clipboard_write: %{}},
      domain: "https://board.example.test",
      prefers_border: false
    }

    meta = %{
      "ui" => %{
        "csp" => %{"connectDomains" => ["https://api.example.test"]},
        "permissions" => %{"clipboardWrite" => %{}},
        "domain" => "https://board.example.test",
        "prefersBorder" => false
      }
    }

    for source <- [@html, fn -> @html end, {__MODULE__, :html}, {String, :trim, [" " <> @html]}] do
      server = start_server(cache_policy: [methods: %{"resources/read" => [ttl_ms: 500]}])
      assert :ok = API.register_app(server, "board", tool(), Map.put(app, :html, source))

      assert %{"result" => %{"resources" => [%{"_meta" => ^meta}]}} = Test.list_resources(server)

      assert %{"result" => %{"contents" => [content], "ttlMs" => 500, "cacheScope" => "private"}} =
               Test.read_resource(server, @uri)

      assert content == %{"uri" => @uri, "mimeType" => @mime, "text" => @html, "_meta" => meta}
    end
  end

  def html, do: @html

  test "scope and authorization checks run before the HTML callback" do
    server = start_server()
    parent = self()

    tool =
      Map.merge(tool(), %{
        required_scopes: ["board.read"],
        alternative_scope_sets: [["board.admin"]],
        authorize: fn context -> context.principal == "owner" end
      })

    html = fn ->
      send(parent, :read_html)
      @html
    end

    assert :ok = API.register_app(server, "board", tool, uri: @uri, html: html)

    assert %{"error" => %{"code" => -32_602}} =
             Test.read_resource(server, @uri, principal: "owner")

    assert %{"error" => %{"code" => -32_602}} =
             Test.read_resource(server, @uri, scopes: ["board.read"])

    refute_received :read_html

    assert %{"result" => %{"contents" => [%{"text" => @html}]}} =
             Test.read_resource(server, @uri, principal: "owner", scopes: ["board.admin"])

    assert_received :read_html
  end

  test "registration rejects invalid strings, callback arities and malformed tuples" do
    for invalid <- [
          nil,
          "",
          "<p>fragment",
          <<255>>,
          fn _ -> @html end,
          fn _, _ -> @html end,
          {File, :read},
          {File, :read, :bad},
          {File, :read, ["path" | :bad]}
        ] do
      assert {:error, :invalid_app_html} =
               API.app_registrations("board", tool(), uri: @uri, html: invalid)

      assert_raise ArgumentError, ~r/invalid_app_html/, fn ->
        API.app_registrations!("board", tool(), uri: @uri, html: invalid)
      end
    end
  end

  test "every returned document must pass the static HTML check" do
    for invalid <- [
          "",
          "<htmlx>",
          "<html>" <> <<255>>,
          nil,
          {:ok, "<p>fragment"},
          {:ok, &html/0},
          %{"text" => @html}
        ] do
      server = start_server()
      assert :ok = API.register_app(server, "board", tool(), uri: @uri, html: fn -> invalid end)

      assert %{
               "error" => %{
                 "code" => -32_603,
                 "data" => %{"reason" => "resource_handler_failure"}
               }
             } =
               Test.read_resource(server, @uri)
    end
  end

  test "raised exceptions stay private and explicit client errors reach the caller" do
    server = start_server()

    assert :ok =
             API.register_app(server, "board", tool(),
               uri: @uri,
               html: fn -> raise "private path" end
             )

    assert %{"error" => %{"code" => -32_603, "data" => %{"reason" => "handler_failure"}}} =
             response = Test.read_resource(server, @uri)

    refute inspect(response) =~ "private path"

    error = Result.error("Try again later", "building")

    assert :ok =
             API.register_app(server, "other", tool(),
               uri: "ui://example/other",
               html: fn -> {:error, error} end
             )

    assert %{
             "error" => %{
               "code" => -32_000,
               "message" => "Try again later",
               "data" => %{"code" => "building"}
             }
           } =
             Test.read_resource(server, "ui://example/other")
  end
end
