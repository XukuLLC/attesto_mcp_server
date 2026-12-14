defmodule AttestoMCP.Server.MCPAppsTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server
  alias AttestoMCP.Server.API

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @older "2025-06-18"
  @malformed_capabilities [
    %{"extensions" => nil},
    %{"extensions" => []},
    %{"extensions" => %{"io.modelcontextprotocol/ui" => true}},
    %{"extensions" => %{"io.modelcontextprotocol/ui" => []}},
    %{"extensions" => %{"unprefixed" => %{}}}
  ]
  @capabilities_key "io.modelcontextprotocol/clientCapabilities"
  @extension "io.modelcontextprotocol/ui"
  @mime "text/html;profile=mcp-app"
  @uri "ui://inventory/dashboard"
  @settings %{"mimeTypes" => [@mime]}
  @declared %{"extensions" => %{@extension => @settings}}
  @tool_ui %{"resourceUri" => @uri, "visibility" => ["model", "app"]}
  @resource_ui %{
    "csp" => %{"resourceDomains" => ["https://static.example.test"]},
    "permissions" => %{"clipboardWrite" => %{}},
    "domain" => "https://inventory.example.test",
    "prefersBorder" => false
  }
  @html "<!doctype html><html lang=\"en\"><title>Inventory</title><p>Inventory</p></html>"
  @spoofed %{"extensions" => %{@extension => %{"mimeTypes" => ["text/plain"]}}}

  for revision <- [@modern, @legacy] do
    @revision revision

    test "#{revision} exposes declared and absent client extension settings to handlers" do
      {server, ref} = marker_tool()

      for {capabilities, expected} <- [
            {@declared, {:ok, @settings}},
            {%{"extensions" => %{@extension => %{}}}, {:ok, %{}}},
            {%{"extensions" => %{"com.example/other" => %{}}}, :error},
            {%{}, :error}
          ] do
        endpoint = endpoint(server, @revision, capabilities)

        assert %{"result" => %{"content" => [_]}} =
                 request(endpoint, "tools/call", %{"name" => "check"})

        assert_receive {^ref, ^expected}
      end
    end

    test "#{revision} round-trips an MCP App capability, tool descriptor, and UI resource" do
      {:ok, server} = API.start_link(capabilities: %{"extensions" => %{@extension => %{}}})

      assert :ok =
               API.register_tool(server, "inventory", %{
                 _meta: %{"ui" => @tool_ui},
                 handler: fn _, _ -> {:ok, "Inventory is available"} end
               })

      resource = %{
        "uri" => @uri,
        "mimeType" => @mime,
        "text" => @html,
        "_meta" => %{"ui" => @resource_ui}
      }

      assert :ok =
               API.register_resource(server, @uri, %{
                 mime_type: @mime,
                 handler: fn _, _ -> {:ok, resource} end
               })

      {endpoint, handshake} = connect(server, @revision, @declared)

      assert %{"result" => %{"capabilities" => %{"extensions" => %{@extension => %{}}}}} =
               handshake

      assert %{
               "result" => %{
                 "tools" => [%{"name" => "inventory", "_meta" => %{"ui" => @tool_ui}}]
               }
             } =
               request(endpoint, "tools/list", %{})

      assert %{"result" => %{"contents" => [^resource]}} =
               request(endpoint, "resources/read", %{"uri" => @uri})
    end

    test "#{revision} can present the UI variant only to clients that declare its media type" do
      {:ok, server} = API.start_link(tool_presentation: &present_inventory/2)

      :ok =
        API.register_tool(server, "inventory", %{
          handler: fn _, _ -> {:ok, "Inventory is available"} end
        })

      with_ui = endpoint(server, @revision, @declared)
      without_ui = endpoint(server, @revision, @spoofed)

      assert %{"result" => %{"tools" => [%{"_meta" => %{"ui" => @tool_ui}}]}} =
               request(with_ui, "tools/list", %{})

      assert %{"result" => %{"tools" => [fallback]}} = request(without_ui, "tools/list", %{})
      refute Map.has_key?(fallback, "_meta")
    end

    test "#{revision} app_only! keeps sibling metadata and needs no linked resource" do
      tool = %{
        "_meta" => %{"com.example/keep" => "preserved"},
        "handler" => fn _, _ -> {:ok, "refreshed"} end
      }

      registration = API.app_only!({:tool, "refresh", tool})
      server = start_supervised!({Server, registrations: [registration]})
      {app, handshake} = connect(server, @revision, @declared)
      plain = endpoint(server, @revision, %{})

      assert %{"result" => %{"capabilities" => %{"extensions" => %{@extension => %{}}}}} =
               handshake

      assert %{"result" => %{"tools" => [%{"name" => "refresh", "_meta" => meta}]}} =
               request(app, "tools/list", %{})

      assert meta == %{
               "ui" => %{"visibility" => ["app"]},
               "com.example/keep" => "preserved"
             }

      assert %{"result" => %{"content" => [%{"text" => "refreshed"}]}} =
               request(app, "tools/call", %{"name" => "refresh"})

      assert %{"result" => %{"tools" => []}} = request(plain, "tools/list", %{})

      assert %{"error" => %{"code" => -32_602}} =
               request(plain, "tools/call", %{"name" => "refresh"})
    end

    test "#{revision} enforces _meta.ui.visibility=[\"app\"] on generic tools without resourceUri" do
      {:ok, server} = API.start_link([])
      owner = self()
      ref = make_ref()

      assert :ok =
               API.register_tool(server, "app_only_helper", %{
                 description: "Called only by an MCP App UI",
                 _meta: %{"ui" => %{"visibility" => ["app"]}},
                 handler: fn _, _ ->
                   send(owner, {ref, :app_only_called})
                   {:ok, "app-only-ok"}
                 end
               })

      assert :ok =
               API.register_tool(server, "app_only_future", %{
                 description: "App-only plus unknown future visibility",
                 _meta: %{"ui" => %{"visibility" => ["app", "future"]}},
                 handler: fn _, _ ->
                   send(owner, {ref, :future_called})
                   {:ok, "future-ok"}
                 end
               })

      assert :ok =
               API.register_tool(server, "model_visible_ui", %{
                 description: "Model-visible UI tool with sibling metadata and no resourceUri",
                 _meta: %{
                   "ui" => %{"visibility" => ["model", "app"]},
                   "com.example/keep" => "preserved"
                 },
                 handler: fn _, _ -> {:ok, "model-visible-ok"} end
               })

      assert :ok =
               API.register_tool(server, "model_visible_with_uri", %{
                 description: "Model-visible UI tool with resourceUri",
                 _meta: %{"ui" => @tool_ui},
                 handler: fn _, _ -> {:ok, "with-uri-ok"} end
               })

      {with_ui, with_ui_handshake} = connect(server, @revision, @declared)
      {without_ui, _} = connect(server, @revision, %{})
      {spoofed_ui, _} = connect(server, @revision, @spoofed)

      assert %{"result" => %{"capabilities" => %{"extensions" => %{@extension => %{}}}}} =
               with_ui_handshake

      # Non-UI and spoofed-UI clients neither list nor call app-only tools,
      # while model-visible UI tools remain visible/callable with _meta.ui stripped.
      for non_ui <- [without_ui, spoofed_ui] do
        assert %{"result" => %{"tools" => listed}} = request(non_ui, "tools/list", %{})
        names = Enum.map(listed, & &1["name"])
        assert Enum.sort(names) == ["model_visible_ui", "model_visible_with_uri"]

        by_name = Map.new(listed, &{&1["name"], &1})
        assert by_name["model_visible_ui"]["_meta"] == %{"com.example/keep" => "preserved"}
        refute Map.has_key?(by_name["model_visible_with_uri"], "_meta")

        assert %{"error" => %{"code" => -32_602}} =
                 request(non_ui, "tools/call", %{"name" => "app_only_helper"})

        assert %{"error" => %{"code" => -32_602}} =
                 request(non_ui, "tools/call", %{"name" => "app_only_future"})

        refute_received {^ref, _}

        assert %{"result" => %{"content" => [%{"text" => "model-visible-ok"}]}} =
                 request(non_ui, "tools/call", %{"name" => "model_visible_ui"})
      end

      # Negotiated UI clients see and can call all tools with _meta.ui intact.
      assert %{"result" => %{"tools" => ui_listed}} = request(with_ui, "tools/list", %{})
      ui_by_name = Map.new(ui_listed, &{&1["name"], &1})

      assert Enum.sort(Map.keys(ui_by_name)) == [
               "app_only_future",
               "app_only_helper",
               "model_visible_ui",
               "model_visible_with_uri"
             ]

      assert ui_by_name["app_only_helper"]["_meta"] == %{"ui" => %{"visibility" => ["app"]}}

      assert ui_by_name["model_visible_ui"]["_meta"] == %{
               "ui" => %{"visibility" => ["model", "app"]},
               "com.example/keep" => "preserved"
             }

      assert ui_by_name["model_visible_with_uri"]["_meta"] == %{"ui" => @tool_ui}

      assert %{"result" => %{"content" => [%{"text" => "app-only-ok"}]}} =
               request(with_ui, "tools/call", %{"name" => "app_only_helper"})

      assert_receive {^ref, :app_only_called}
    end
  end

  test "app_only! keeps the original tool policy and normalizes keyword definitions" do
    definition = [
      _meta: %{"com.example/tag" => "inventory"},
      required_scopes: ["inventory.read"],
      authorize: fn context -> context.principal == "owner" end,
      handler: fn _, _ -> {:ok, "ok"} end
    ]

    assert {:tool, "refresh", tool} = Server.app_only!({:tool, "refresh", definition})
    assert tool._meta["ui"] == %{"visibility" => ["app"]}
    assert update_in(tool._meta, &Map.delete(&1, "ui")) == Map.new(definition)
  end

  test "app_only! rejects conflicting metadata using the linked tool checks" do
    for {definition, reason} <- [
          {%{"_meta" => %{}, _meta: %{}}, :conflicting_tool_meta},
          {%{_meta: nil}, :invalid_tool_meta},
          {%{"_meta" => []}, :invalid_tool_meta},
          {%{_meta: %{ui: %{visibility: ["invalid"]}}}, :duplicate_tool_ui},
          {%{"_meta" => %{"ui" => @tool_ui}}, :duplicate_tool_ui},
          {%{_meta: %{"ui/resourceUri" => @uri}}, :duplicate_tool_ui}
        ] do
      assert {:error, ^reason} =
               API.app_registrations("refresh", definition, uri: @uri, html: @html)

      error = assert_raise ArgumentError, fn -> API.app_only!({:tool, "refresh", definition}) end
      assert error.message =~ inspect(reason)
    end
  end

  test "app_only! refuses repeated keyword fields and the atom form of the legacy link" do
    for duplicate <- [
          [_meta: %{"com.example/keep" => true}, _meta: %{}],
          [required_scopes: ["board.read"], required_scopes: []]
        ] do
      assert_raise ArgumentError, ~r/duplicate_tool_field/, fn ->
        API.app_only!({:tool, "refresh", duplicate})
      end
    end

    assert_raise ArgumentError, ~r/duplicate_tool_ui/, fn ->
      API.app_only!({:tool, "refresh", %{_meta: %{"ui/resourceUri": @uri}}})
    end
  end

  test "app_only! rejects malformed registrations" do
    for invalid <- [
          {:resource, @uri, %{}},
          {:tool, nil, %{}},
          {:tool, "", %{}},
          {:tool, "refresh", :bad},
          %{}
        ] do
      assert_raise ArgumentError, fn -> API.app_only!(invalid) end
    end
  end

  test "2026-07-28 rejects malformed extension declarations before calling a handler" do
    {server, ref} = marker_tool()

    for capabilities <- @malformed_capabilities do
      assert %{"error" => %{"code" => -32_602}} =
               request({server, @modern, capabilities}, "tools/call", %{"name" => "check"})

      refute_received {^ref, _}
    end
  end

  test "legacy revisions initialize and ignore malformed extension declarations in handlers" do
    {server, ref} = marker_tool()

    for revision <- [@legacy, @older],
        capabilities <-
          @malformed_capabilities ++
            [%{"extensions" => Map.put(@declared["extensions"], "unprefixed", %{})}] do
      endpoint = endpoint(server, revision, capabilities)

      assert %{"result" => %{"content" => [_]}} =
               request(endpoint, "tools/call", %{"name" => "check"})

      assert_receive {^ref, :error}
    end
  end

  test "the extension helper does not fall back to raw request metadata" do
    context = %{request_meta: %{@capabilities_key => @declared}}
    assert :error = API.client_extension(context, @extension)
    refute API.apps_supported?(context)

    for capabilities <- [
          @spoofed,
          %{},
          %{"extensions" => %{@extension => %{}}} | @malformed_capabilities
        ] do
      refute API.apps_supported?(%{client_capabilities: capabilities})
    end

    assert :error =
             API.client_extension(
               Map.put(context, :client_capabilities, %{"extensions" => []}),
               @extension
             )

    assert :error =
             API.client_extension(
               Map.put(context, :client_capabilities, %{"extensions" => %{@extension => nil}}),
               @extension
             )
  end

  test "generic tools with malformed visibility fail closed for every client" do
    {:ok, server} = API.start_link([])

    malformed = ["app", [], [42, "app"], ["app", "app"], ["future"]]

    for {visibility, index} <- Enum.with_index(malformed) do
      assert :ok =
               API.register_tool(server, "malformed_visibility_#{index}", %{
                 _meta: %{"ui" => %{"visibility" => visibility}},
                 handler: fn _, _ -> {:ok, "unreachable"} end
               })
    end

    for capabilities <- [%{}, @declared] do
      endpoint = endpoint(server, @modern, capabilities)
      assert %{"result" => %{"tools" => []}} = request(endpoint, "tools/list", %{})

      for index <- 0..(length(malformed) - 1) do
        assert %{"error" => %{"code" => -32_602}} =
                 request(endpoint, "tools/call", %{"name" => "malformed_visibility_#{index}"})
      end
    end
  end

  defp present_inventory(_tool, context) do
    if API.apps_supported?(context) do
      {:ok, %{"_meta" => %{"ui" => @tool_ui}}}
    else
      :default
    end
  end

  defp marker_tool do
    {:ok, server} = API.start_link([])
    owner = self()
    ref = make_ref()

    :ok =
      API.register_tool(server, "check", %{
        handler: fn _, context ->
          send(owner, {ref, API.client_extension(context, @extension)})
          {:ok, "checked"}
        end
      })

    {server, ref}
  end

  defp endpoint(server, revision, capabilities) do
    {endpoint, _handshake} = connect(server, revision, capabilities)
    endpoint
  end

  defp connect(server, @modern, capabilities) do
    endpoint = {server, @modern, capabilities}
    {endpoint, request(endpoint, "server/discover", %{})}
  end

  defp connect(server, revision, capabilities) when revision in [@legacy, @older] do
    {:ok, session} = Server.new_session(server, "owner", nil)
    endpoint = {server, revision, session.id}

    assert %{"result" => %{"protocolVersion" => ^revision}} =
             response =
             request(endpoint, "initialize", %{
               "protocolVersion" => revision,
               "clientInfo" => %{"name" => "test-client", "version" => "1.0"},
               "capabilities" => capabilities
             })

    :ok = Server.mark_initialized(server, session.id)
    {endpoint, response}
  end

  defp request({server, @modern, capabilities}, method, params) do
    params =
      Map.put(params, "_meta", %{
        "io.modelcontextprotocol/protocolVersion" => @modern,
        @capabilities_key => capabilities
      })

    dispatch(server, @modern, method, params, %{client_capabilities: @spoofed})
  end

  defp request({server, revision, session_id}, method, params)
       when revision in [@legacy, @older] do
    params = Map.put(params, "_meta", %{@capabilities_key => @spoofed})

    dispatch(server, revision, method, params, %{
      session_id: session_id,
      client_capabilities: @spoofed
    })
  end

  defp dispatch(server, revision, method, params, context) do
    {1, response} =
      API.dispatch(
        server,
        %{kind: :request, id: 1, method: method, params: params},
        Map.put(context, :principal, "owner"),
        version: revision
      )

    response
  end
end
