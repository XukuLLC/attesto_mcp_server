# Testing

`AttestoMCP.Server.Test` dispatches a request through the server's scope,
definition-authorization, schema, handler, cache-hint, and wire-validation
checks without an HTTP token. It stands in for a request that has already
authenticated, so it covers application behavior. Token, DPoP, mTLS, header
mirroring, parser order, mount policy, session negotiation, stdio framing, and
disconnect behavior belong in Plug and stdio tests. The
[Livebook](../examples/attesto_mcp_server.livemd) shows both kinds.

## Tool calls

Use `AttestoMCP.Server.Test.call_tool/4` for a per-tool test that still goes
through protocol dispatch. It checks the server's operation scopes, the
tool's scope clauses and `authorize` callback, its input schema, the handler,
its output schema, and final wire-output validation. The return value is the
complete JSON-RPC response map, so success and neutral denial/error results can
be asserted without constructing an internal request:

```elixir
response =
  AttestoMCP.Server.Test.call_tool(
    MyApp.MCP,
    "get_item",
    %{"id" => "item-7"},
    request_id: "get-item-test",
    principal: %{id: "user-7"},
    scopes: ["items.read"],
    host_context: %{account_id: "acct-1"}
  )

assert %{
         "id" => "get-item-test",
         "result" => %{
           "resultType" => "complete",
           "structuredContent" => %{"id" => "item-7"}
         }
       } = response
```

The helper JSON-encodes and decodes its request before dispatch, matching a
client's nested string keys before any configured tool-argument key policy.
It defaults to protocol revision `2026-07-28`, principal `"test-principal"`,
and no scopes; `:protocol_version`, `:client_capabilities`, and `:timeout` are
available for focused variants.

The principal, tenant, scopes, and host context options stand in for a request
that has already authenticated. This helper does not exercise token, DPoP,
mTLS, HTTP header, parser-order, or mount-policy checks. Keep Plug-level tests
for that boundary.

## Resources, prompts, lists, and retries

The same request builder backs `read_resource/3`, `get_prompt/4`,
`complete/4`, `discover/2`, `list_tools/2`, `list_resources/2`,
`list_resource_templates/2`, `list_prompts/2`, and the generic `request/4`:

```elixir
alias AttestoMCP.Server.Test, as: MCPTest

assert %{"result" => %{"contents" => [_]}} =
         MCPTest.read_resource(MyApp.MCP, "file:///items/item-7", scopes: ["items.read"])

page = MCPTest.list_tools(MyApp.MCP, scopes: ["items.read"])
next = MCPTest.list_tools(MyApp.MCP, scopes: ["items.read"], cursor: page["result"]["nextCursor"])

retry_options = [
  client_capabilities: %{"elicitation" => %{}},
  meta: %{"com.example/request-purpose" => "test"}
]

assert %{
         "result" => %{
           "resultType" => "input_required",
           "requestState" => state,
           "inputRequests" => requests
         }
       } = MCPTest.call_tool(MyApp.MCP, "confirm", %{}, retry_options)

# This example's tool asks for one form containing a boolean "ok" property.
[input_key] = Map.keys(requests)

MCPTest.call_tool(
  MyApp.MCP,
  "confirm",
  %{},
  retry_options ++
    [
      request_id: 2,
      request_state: state,
      input_responses: %{input_key => %{"action" => "accept", "content" => %{"ok" => true}}}
    ]
)
```

`:meta` supplies application metadata; the helper generates the protocol
version and client-capability keys and raises if `:meta` sets them.
`:request_state` and `:input_responses` send modern retry fields, `:cursor`
continues a list, and `:completion_context` sets the completion request's
`context`. Single-request helpers return the complete JSON-RPC response,
including protocol errors. Malformed setup raises `ArgumentError`. For a
combined tool listing and UI resource read, see [MCP Apps](#mcp-apps).

Keep the method, selected definition, original arguments, application metadata,
and authenticated identity unchanged across retry rounds. Use a new JSON-RPC
ID and echo the returned request state. Trace, progress, and client display
metadata may change between rounds. Copy answer keys from `inputRequests`,
rather than assuming they equal a tool name.

These helpers test the dispatcher: scopes, definition authorization, schemas,
handlers, cache hints, and wire validation. They do not establish HTTP
header/body mirroring, session-bound negotiation, stdio framing, or disconnect
behavior; keep Plug and stdio tests for those transport paths.

## MCP Apps

Exercise the same catalog with and without Apps support. Given the inventory
tool and the supporting tool from [Serving an MCP App](extensions.md#mcp-apps), both clients can have the same scopes.

```elixir
alias AttestoMCP.Server.Test

plain = [scopes: ["inventory.read"]]
app = Test.app_client() ++ plain

%{uri: uri, html: html, _meta: meta} = Test.read_app!(server, "inventory", app)
assert String.starts_with?(uri, "ui://")
assert html =~ "Inventory"
assert meta["ui"]["csp"]["connectDomains"] == ["https://api.example.com"]
assert %{"result" => %{"content" => [_]}} =
         Test.call_tool(server, "refresh_inventory", %{}, app)

assert %{"result" => %{"tools" => [%{"name" => "inventory"} = tool]}} =
         Test.list_tools(server, plain)
refute get_in(tool, ["_meta", "ui"])
assert %{"result" => %{"content" => [%{"text" => "There are three items in stock."}]}} =
         Test.call_tool(server, "inventory", %{}, plain)
assert %{"error" => %{"code" => -32_602}} =
         Test.call_tool(server, "refresh_inventory", %{}, plain)
```

`Test.read_app!/3` defaults to an app-capable client. Explicit
`:client_capabilities` replace that default. The helper follows pagination
in `tools/list`, reads the named tool's `_meta.ui.resourceUri`, and checks
the returned URI, media type, and document. It decodes Base64 HTML when a
custom resource uses `blob`. The returned `:_meta` comes from the resource
content and defaults to `%{}`. A missing tool or link, a failed request, or
invalid content raises `ArgumentError`.

For a browser test in your application, load that HTML through the host's
sandbox, simulate the `ui/initialize` handshake, and forward permitted
`tools/call` messages to `Test.call_tool/4` with the same client options.
