# MCP Apps, Skills, and extension methods

These are optional MCP extensions. Each one is advertised only after the host
registers something that uses it, and a client that does not negotiate an
extension keeps ordinary tool and resource behavior.

## MCP Apps

This integration follows the current
[MCP Apps extension documentation](https://modelcontextprotocol.io/extensions/apps/overview)
and the [MCP Apps specification (`2026-01-26`)](https://github.com/modelcontextprotocol/ext-apps/blob/main/specification/2026-01-26/apps.mdx).
MCP Apps is an optional negotiated extension (`io.modelcontextprotocol/ui`) rather
than a base-protocol requirement, so clients that do not declare it fall back to
ordinary tool behavior.

`register_app/4` atomically registers a tool and its `ui://` HTML resource.
The server advertises `io.modelcontextprotocol/ui` automatically, adds the
tool's `_meta.ui` only when the client declares
`text/html;profile=mcp-app`, and keeps the tool's ordinary text result as the
fallback. A tool with `visibility: ["app"]` is hidden and uncallable when the
client did not negotiate MCP Apps, including generic tools registered with
`_meta.ui.visibility` and no `resourceUri`.

```elixir
alias AttestoMCP.Server.API

:ok = API.register_app(server, "inventory", %{
  description: "Show the current inventory count.",
  handler: fn _arguments, _context ->
    {:ok, "There are three items in stock."}
  end
}, %{
  uri: "ui://inventory/dashboard",
  name: "Inventory dashboard",
  html: "<!doctype html><html lang='en'><title>Inventory</title><h1>Inventory</h1></html>",
  visibility: ["model", "app"],
  csp: %{connect_domains: ["https://api.example.com"]},
  permissions: %{clipboard_write: %{}},
  prefers_border: true
})
```

The resource inherits the tool's required scopes, alternative scope sets,
and authorization callback. The server's `resources/read` cache policy applies
to both inline HTML and callbacks. The resource descriptor and read contents
both carry the configured CSP, permissions, domain, and border preference in
`_meta.ui`. CSP supports connect, resource, frame, and base-URI domain lists.
Permissions support camera, microphone, geolocation, and clipboard writes.

### Loading HTML after startup

When an asset build can finish after the server starts, pass a zero-argument
function as `:html`. For example, build the startup catalog with
`app_registrations!/3` and read the compiled file on demand.

```elixir
path = Application.app_dir(:my_app, "priv/static/inventory.html")

registrations =
  API.app_registrations!("inventory", %{
    handler: fn _, _ -> {:ok, "There are three items in stock."} end
  }, %{
    uri: "ui://inventory/dashboard",
    html: fn -> File.read(path) end,
    csp: %{connect_domains: ["https://api.example.com"]}
  })

{:ok, server} = API.start_link(registrations: registrations)
```

`register_app/4` and both registration builders accept the same `:html` values.
A string is checked at registration. A callback is checked for arity then
invoked on each authorized `resources/read`. It can return a document directly,
`{:ok, document}`, or `{:error, reason}`. Each document must be non-empty UTF-8
with an opening `<html>` tag, which may have attributes. Invalid documents,
errors, and exceptions follow the usual resource handler error path. If the
file is missing, the next read tries again without a restart or a new catalog.

`{MyApp.Inventory, :html}` calls `MyApp.Inventory.html/0`. A three-tuple such as
`{File, :read, [path]}` passes only the configured arguments and follows the
usual [`host_callback_order: :call_args_first`](registration.md#host-callback-forms)
requirement for non-empty argument lists. The callback receives no input or caller context. Hosts may prefetch
and cache the template, so put user-specific data in the tool result.

### Sharing a supporting tool across views

Use `API.app_only!/1` to add a supporting tool to the catalog once. Any view
on the same server connection can call it, subject to the tool's own scopes
and authorization callback. It needs no `resourceUri`.

```elixir
refresh =
  API.app_only!({:tool, "refresh_inventory", %{
    _meta: %{"com.example/category" => "inventory"},
    required_scopes: ["inventory.read"],
    handler: fn _, _ -> {:ok, "There are three items in stock."} end
  }})

:ok = API.register_all(server, [refresh])
```

The helper sets `_meta.ui.visibility` to `["app"]` and keeps other metadata.
It raises `ArgumentError` for invalid or conflicting `_meta` values and existing
`ui` or `ui/resourceUri` entries. An app-capable host receives the tool in
`tools/list` and must omit it from the model's tool list. Clients without
MCP Apps support cannot list or call it.

Inside a handler, `API.apps_supported?(context)` checks for the same extension
and media type the server uses for tool visibility. Use it to decide whether
to supply view data alongside a meaningful text result. The generic `_meta.ui`,
`:capabilities`, `tool_presentation`, and `client_extension/2` APIs remain
available for custom variants.

[Testing MCP Apps](testing.md#mcp-apps) shows how to exercise the same catalog
with and without Apps support.

## MCP Skills

This integration follows the official
[beta Skills extension](https://github.com/modelcontextprotocol/ext-skills/blob/main/specification/beta/skills.mdx)
and the current
[Agent Skills format](https://agentskills.io/specification).

`register_skill/3` atomically registers a standards-conforming skill entry,
its generated `SKILL.md`, and every supporting resource. It computes the
required SHA-256 digests and byte sizes, enforces the Skills extension's
512-file and 16 MiB package ceiling, and advertises
`io.modelcontextprotocol/skills` automatically. Because `register_skill/3`
stores each static skill file inside an inline resource handler in the server
registry, the effective in-memory size is also bounded by the server's registry
limits: `:max_definition_bytes` (default `1_000_000` bytes per resource
definition, including base64 expansion for binary blobs and closure overhead),
`:max_catalog_bytes` (default `8_000_000` bytes for the entire catalog across
all primitives), and the `1_000`-registration catalog cap, as well as
`:max_json_bytes` / `:max_message_bytes` when files are read via
`resources/read`. Raise `:max_definition_bytes` and `:max_catalog_bytes`
(up to `64_000_000` bytes) on `start_link/1` to store larger inline static
skills up to the 16 MiB extension cap, or register `{:skill, uri, definition}`
with named-function resource handlers that load large files on demand.
The server implements `skills/list` and `skills/get` for `2026-07-28`; skill
files use ordinary `resources/read`. Directory reads are not advertised.

```elixir
:ok = API.register_skill(server, "skill://inventory-workflow/SKILL.md", %{
  frontmatter: %{
    name: "inventory-workflow",
    description: "Inspect inventory and explain shortages using the inventory tool",
    metadata: %{owner: "operations"}
  },
  body: """

  # Inventory workflow

  Call `inventory`, then read `references/SHORTAGES.md` when stock is low.
  """,
  files: %{
    "references/SHORTAGES.md" => "# Shortages\n\nReport the affected item and available count.\n"
  }
})
```

Use `skill_registrations!/2` to compose the skill into a startup catalog. The
helper serializes the supplied JSON-compatible frontmatter as Agent
Skills-compatible block-style YAML frontmatter and passes every field through
to the skill entry. Empty maps and lists are rejected: the reference
StrictYAML parser forbids the flow syntax needed to preserve those collection
types, so omitting an optional empty field avoids an ambiguous `null` value.
Frontmatter is checked before serialization: structs and YAML's U+FFFE/U+FFFF
noncharacters are rejected, nesting is limited to 32 containers, and each key
is limited to 1,024 UTF-8 bytes. CI checks the emitted restricted block syntax;
the interoperability lane also round-trips hostile scalars through pinned
PyYAML. The serializer does not claim to implement arbitrary YAML input.
Supporting files may be a
binary or `%{content: binary, mime_type: string}`. Scopes, alternative scope
sets, authorization, and cache policy on the package apply to both the skill
entry and all of its resources.

The lower-level `{:skill, uri, definition}` primitive can publish a dynamic
entry with `resources: "dynamic"`; the host must register every readable
resource separately. Static, integrity-bound packages are preferred because
some clients decline dynamic skills.

## Extension methods

`API.register_method/3` adds a request method that MCP does not define, for an
extension your application publishes:

```elixir
:ok = API.register_method(server, "com.example/reports/export", %{
  extension: "com.example/reports",
  required_scopes: ["reports:read"],
  params_schema: %{
    "type" => "object",
    "properties" => %{"id" => %{"type" => "string"}},
    "required" => ["id"]
  },
  handler: fn %{"id" => id}, context ->
    MyApp.Reports.export(context.principal, id)
  end
})
```

The handler receives the params without `_meta` and returns `{:ok, map}` or
`{:error, reason}`, with the same error handling as other primitives. The method
works on every enabled protocol revision, and the server advertises the
extension under `capabilities.extensions`.

`required_scopes` cannot be empty. A caller without them gets a 403
`insufficient_scope` challenge over HTTP, so clients can step up. Method names
need a `/` and cannot start with a segment MCP uses, such as `tools/` or
`events/`. Extension methods cannot stream or ask the client for input. Prefer a
tool when any MCP client should be able to call the operation.
