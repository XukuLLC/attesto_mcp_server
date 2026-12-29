# Tools, resources, and prompts

This guide covers what application code registers on a server and what its
handlers receive and return: tools, resources, URI templates, prompts, and
completions. For who may see or call a definition, see
[Scopes and authorization](authorization.md). For MCP Apps, Skills, and
extension methods, see [Extensions](extensions.md); for event types, see
[MCP Events](events.md).

## Registering definitions

A registration is a `{type, identity, definition}` tuple. Pass the list as the
server's `:registrations` option so the whole catalog exists before
`start_link/1` returns and a restarted server restores it, or install it later
with `AttestoMCP.Server.API.register_all/2`:

```elixir
alias AttestoMCP.Server.API

API.register_all(server, [
  {:tool, "customer_lookup",
   %{
     description: "Look up a customer by ID",
     input_schema: %{
       "type" => "object",
       "properties" => %{"id" => %{"type" => "string", "minLength" => 1}},
       "required" => ["id"],
       "additionalProperties" => false
     },
     handler: fn %{"id" => id}, context ->
       customer = MyApp.Customers.fetch!(context.principal, id)
       {:ok, %{"id" => customer.id, "name" => customer.name}}
     end
   }}
])
```

Register tools, resources, URI templates, prompts, and completions before
serving traffic. Identity collisions return `{:error, {:duplicate, type,
identity}}`. Registration rejects unsafe names/URIs/templates, malformed
handlers, unsupported JSON Schema dialects/remote references, and schemas
outside the bounded local 2020-12/draft-07 validator. Anchors, local dynamic
references, tuple items, unevaluated items, and content annotations are
validated without network fetches. Registry output is stable
by identity and pagination cursors are opaque, signed, expiring, and bound to
the principal, tenant, scopes, visible catalog content, page size, and
negotiated era.

The complete catalog is limited to 1,000 definitions across all primitive
types. `AttestoMCP.Server.register_all/2` validates at most 1,000 additions and
refuses any batch or repeated registration that would take the catalog above
that total; rejection leaves both the catalog and its revision unchanged. A
successful batch emits one catalog invalidation per affected category, while a
failed batch emits none. Supply the same tuples in the server's
`:registrations` option to make the complete catalog available before
`start_link/1` returns. Registry recovery enforces the same total. Named server
child specs use the registered name as the supervision ID, allowing multiple
independently named servers under one supervisor.

### Replacing a catalog

`AttestoMCP.Server.replace_catalog/2` validates one complete catalog of at most
1,000 tuples and then atomically replaces every primitive category, so
definitions omitted from the batch are removed. A failed replacement leaves
the prior definitions, revision, and notifications untouched. An identical
replacement is a no-op. A changed replacement advances the catalog revision
once and emits one list-changed notification for each affected advertised
catalog category. Resources and templates share one category; completion-only
changes emit none. Keep the host's generated or persisted catalog as the source
of truth; this API does not introduce a second catalog store.

### Definition size

Each stored definition must fit `max_definition_bytes` (default 1,000,000
bytes). The count includes data the definition's `handler`, `authorize` and
`cache` functions hold: every variable an anonymous function captures from the
surrounding code, and the arguments of an MFA tuple. A tool whose `fn` captures
a large value fails with `{:error, :definition_too_large}` even when its name,
description and schemas are small:

```elixir
rates = File.read!("priv/rates.json") |> JSON.decode!()

# Refused when `rates` is large: the closure carries the whole map.
{:tool, "rate", %{handler: fn arguments, _context -> MyApp.Rates.find(rates, arguments) end}}

# Registers: the handler is a named function that reads the data per call.
{:tool, "rate", %{handler: &MyApp.Rates.handle/2}}
```

Load large data at call time from a module attribute, `:persistent_term`, ETS
or a process, or raise `max_definition_bytes`. The registry keeps each
definition, captured data included, and sends it to the request process on
every lookup. See [text and catalog bounds](#text-and-catalog-bounds).

## Handler inputs

Callback inputs are deliberately explicit and primitive-specific:

```elixir
alias AttestoMCP.Server.{Content, Result}

# Tool
handler: fn %{"left" => left, "right" => right}, context ->
  total = left + right

  {:ok,
   Result.tool_from_context(Content.text("total: #{total}"), context,
     structured_content: %{"total" => total}
   )}
end

# Prompt whose definition declares "topic" as required
handler: fn %{name: "review", arguments: %{"topic" => topic}}, _context ->
  {:ok, [Content.prompt_message(:user, Content.text(topic))]}
end

# Resource or resource template
handler: fn %{uri: uri, params: template_params}, _context ->
  {:ok,
   Result.resource(
     Content.resource_text(uri, inspect(template_params), mime_type: "text/plain")
   )}
end

# Completion
handler: fn %{value: value}, _context ->
  {:ok, [value]}
end
```

Declared outer envelope fields use atom keys. A resource MRTR retry also
places its string-keyed input-response entries at the envelope's top level.
Nested MCP arguments, references, and completion context retain their JSON
string keys. For optional prompt arguments, read the nested map with `Map.get/2`
instead of requiring the key in the callback head. An arity-2 callback's second
argument is the authenticated request context; a completion input's `:context`
is the separate client-supplied completion context. Arity-1 and MFA handler
forms are also accepted; see [host callback forms](#host-callback-forms).

The context of an arity-2 handler carries the complete authenticated
`principal`, the stable `principal_binding`, `tenant`, `scopes`, verified
claims, sender-constraint data, the transport, the negotiated
`protocol_version`, the request ID, `trace_context`, `request_meta`, and, when
the HTTP mount configures a `context_builder`, `host_context`. Handlers also
receive `primitive_type` and `primitive_identity`. See
[request metadata](presentation.md#request-metadata) and
[principal binding](http.md#principal-binding).

### Atom-keyed tool arguments

Tool handlers receive string-keyed arguments by default. Applications porting
handlers that already use atom keys may opt in at server startup:

```elixir
server_options = [
  tool_argument_keys: :atoms,
  output_canonicalization: :jason
]
```

`:atoms` is applied only after the original string-keyed input has passed its
registered JSON Schema. It converts literal keys found under `properties` only
when the corresponding atom already exists in the VM; no call creates an atom.
Undeclared keys and declared names without an existing atom remain strings.
The conversion follows nested literal `properties`, array `items`, and
`prefixItems`. Keys available only through references, combinators, or
conditional branches remain strings so ambiguous schema paths never broaden
the conversion. The default `tool_argument_keys: :strings` preserves the wire
map exactly.

## Resource templates and completions

Resource templates use bounded reverse matching for an RFC 6570 subset. A
template may contain up to 16 separated named or reserved path expressions and
32 globally unique variables, including prefix modifiers such as `{id:3}`.
Adjacent path expressions remain rejected because their capture boundary is
ambiguous. A single query expression supports `{?q,limit}` and `{?keys*}`.
Values are strictly percent-decoded and bounded; simple variables reject raw or
encoded path separators, and every variable rejects traversal. Unsupported or
ambiguous operator layouts are rejected at registration rather than accepted
with nonfunctional matching. A matching `resources/read` handler receives both the
requested `uri` and a `params` map of captured variables. Completion handlers
should register an explicit `ref` matching the prompt or resource-template
reference; only that handler is invoked, and returned string values preserve
the handler's relevance order, are de-duplicated, and are capped at 100 with
truthful `total`/`hasMore` metadata.

URI-template resolution also has one finite work allowance for the complete
candidate scan. Exhaustion is not treated as a missing or unscoped resource:
resource reads return a bounded internal `resource_match_limit` error and
resource-notification publication returns
`{:error, :template_match_budget_exhausted}` without delivery. Exact static
resources bypass template matching.

## Schema validation

Schemas are validated with JSV using embedded JSON Schema 2020-12 and draft-07
dialects. Remote references are disabled, schema compilation and validation
have bounded execution time, and validation never casts input data.

Tool input and structured output enforce recognized JSON Schema formats by
default. Set `schema_formats: false` in the server options to treat `format`
as an annotation for these schemas. Elicitation URLs and form responses always
enforce their formats. Direct `Schema.validate/3` callers can select annotation
semantics with `formats: false`; its default remains assertion semantics.

Per JSON Schema, JSON numbers with a zero fractional part (such as `1.0` or
`1e2`) satisfy `"type": "integer"` and integer `enum` entries. Because
validation runs on a normalized copy without coercing the decoded request map,
those values reach tool handlers as Elixir floats (`1.0`, `100.0`) rather than
integers. Handlers with `is_integer/1` guards or calls to integer-only
functions should check or convert float values explicitly.

### Property defaults

`AttestoMCP.Server.Schema.validate/2` treats JSON Schema `default` as an
annotation and never changes the original request. A handler may explicitly
call `AttestoMCP.Server.Schema.apply_property_defaults/2` for optional direct properties:

```elixir
schema = %{
  "type" => "object",
  "properties" => %{
    "format" => %{"type" => "string", "default" => "summary"}
  }
}

handler: fn arguments, context ->
  with {:ok, arguments} <- AttestoMCP.Server.Schema.apply_property_defaults(arguments, schema) do
    {:ok,
     AttestoMCP.Server.Result.tool_from_context(
       AttestoMCP.Server.Content.text(arguments["format"]),
       context
     )}
  end
end
```

The helper applies at most 500 defaults, never replaces a present value, and
validates the completed object. It follows only literal `properties`, recursing
into existing objects or an object supplied by an explicit property default;
it does not infer values through references, combinators, conditionals, array
items, or pattern properties. Dispatch never invokes it automatically, and a
required property must pass the registered input schema before the handler can
run.

### Schema dialects

Tool schemas without `$schema` are validated as JSON Schema 2020-12. Explicit
2020-12 and draft-07 declarations are supported
(`AttestoMCP.Server.Schema.supported_dialects/0`); other dialects are rejected
at registration. `export_schema_dialect: true` inserts
`"$schema" => "https://json-schema.org/draft/2020-12/schema"` at the root of
exported `inputSchema` and `outputSchema` objects that have none. It does not
change validation, nested schemas, data values, boolean schemas, or registered
definitions. The export applies to `2026-07-28` and `2025-11-25`; the
`2025-06-18` Tool type has no `$schema` member. The exported catalog is checked
against `max_json_bytes` and included in pagination fingerprints. MCP defines
no capability for negotiating schema dialects.

### Argument mirror headers

On `2026-07-28` HTTP, a tool property annotated with `x-mcp-header` must also
arrive as an `Mcp-Param-*` header. See
[tool argument mirror declarations](http.md#tool-argument-mirror-declarations).

## Results

Tool output content, prompt messages, and resource contents are checked before
they reach the wire. Supported content includes text, Base64 image/audio,
resource links, embedded resources, and structured tool output. Malformed
handler output is converted to a safe protocol failure or `isError` tool
result; business and upstream failures remain ordinary MCP error results.
`AttestoMCP.Server.Content` constructs individual content and prompt values;
`AttestoMCP.Server.Result.tool/1,2` and `resource/1,2` construct complete
results. Inside an arity-2 tool handler, prefer
`AttestoMCP.Server.Result.tool_from_context/2,3`. It inherits the supervised
server's JSON budget and output canonicalization settings, so shared adapters
do not have to repeat those options. Its inherited settings cannot be
overridden through that constructor; use standalone `Result.tool/2` for a
deliberate per-result override. The constructors emit canonical string-key
maps, apply the same bounded validation as the wire path, and reject unknown or
duplicate options. Image, audio, and blob arguments must already be canonical
padded Base64. Valid handwritten maps remain supported for extensions.

The server rechecks the complete result after adding `resultType`, cache
metadata, and server identity. A constructor value at the standalone ceiling
can therefore be refused when server-owned fields would make the final result
too large. Results for session-bound revisions receive the same final aggregate check.

### Output canonicalization

Structured tool output is strict by default: non-boolean atom values and
structs are rejected, while atom map keys continue to canonicalize to strings.
`output_canonicalization: :json` opts into `JSON.Encoder`; `:jason` opts into
`Jason.Encoder`. In either mode, non-boolean atom values become strings and a
struct is encoded only through the selected protocol, decoded back to ordinary
JSON values, and then checked normally. Encoder input, encoded iodata, decoded
nodes, depth, and final JSON bytes all remain bounded by the server's configured
limits. Derive encoders with an explicit `:only` field list when a struct can
contain private application data.

Raw handler values automatically use the server setting. When constructing a
complete tool result inside the handler, use its context so the constructor
applies the same setting and byte budget:

```elixir
Result.tool_from_context(Content.text("loaded"), context,
  structured_content: record
)
```

`Result.tool/1,2` retain their standalone `:strict` and 2,000,000-byte defaults
for code that has no handler context.

If canonicalization fails, the client still receives only a generic failure. A
configured trusted `exception_reporter` additionally receives a bounded,
value-free diagnostic identifying the first JSON Pointer path and rejection
category, with safe value and encoder categories where applicable. When a
public result constructor detects the failure inside the handler, its
`ArgumentError` message carries the same bounded path and category. The
rejected value is never included in either report or Telemetry metadata.

## Errors

A handler returns `{:error, reason}` for a failure. Arbitrary terms,
callback failures, and exceptions reach the client as a generic error; private
details stay on the server.

### Failures a client may read

For deliberately client-visible business failures, return:

```elixir
{:error, AttestoMCP.Server.Result.error("account is read-only", "account_read_only")}
```

The message and optional code are length-bounded and validated as UTF-8. Tool
calls receive an `isError` result, with a supplied code at
`_meta["io.attesto/errorCode"]` so it cannot violate a declared output
schema. Prompt and resource calls receive a JSON-RPC application error with
HTTP 200. Arbitrary terms, oversized strings, callback failures, and exceptions
remain generic.

### Input schema failures

By default, a `tools/call` that fails the tool's `inputSchema` returns JSON-RPC
`-32602` with `data.reason: "tool_arguments_invalid"`. Set
`tool_schema_errors_as_results: true` in the server startup options to return a
tool result with `isError: true` when the supplied arguments object, or the
empty object used for omitted arguments, fails the schema. The text lists
JSON pointers and schema keywords without argument values. It uses at most
20 lines and 2 KiB, including a count of omitted violations when truncated.
The handler is skipped. Unknown tools, malformed call parameters, and
non-object `arguments` still produce protocol errors.

MCP 2025-11-25 and 2026-07-28 classify input validation failures as tool
execution errors, so their Error Handling sections describe the opt-in
result. [MCP 2025-11-25 Error Handling](https://modelcontextprotocol.io/specification/2025-11-25/server/tools#error-handling),
[MCP 2026-07-28 Error Handling](https://modelcontextprotocol.io/specification/2026-07-28/server/tools#error-handling).

MCP 2025-06-18 lists invalid arguments under protocol errors and invalid
input data under tool execution errors, leaving server-side `inputSchema`
failures ambiguous. The option also applies to this revision.
[MCP 2025-06-18 Error Handling](https://modelcontextprotocol.io/specification/2025-06-18/server/tools#error-handling).

## Notifications, progress, and logging

The handler context contains `notify/1` for bounded server-originated
notifications. It returns `:ok` only when the request's response sink accepted
the notification, or `{:error, reason}` when the sink is unavailable, the event
is unsupported, the event is over the request queue limit, or policy filters it.
The event must be a JSON-safe JSON-RPC notification with no `id`, `result`, or
`error`; request methods such as `sampling/createMessage` are available only
through the capability-gated `client_request/2` callback. `context.progress/3`
is the corresponding progress helper and reports delivery failure rather than
claiming success without a sink.

An HTTP handler has a notification sink only when its request uses an SSE
response. Configure `stream_tools` or `stream_all_tools`, or supply a progress
token for a request that emits progress. A JSON response has no side channel,
so `notify/1` returns `{:error, :unsupported}` there. For modern
`notifications/message`, the server must also be started with
`capabilities: %{"logging" => %{}}` and the request must include a recognized
`_meta["io.modelcontextprotocol/logLevel"]`; otherwise logging is deliberately
suppressed.

Modern requests may include `_meta["io.modelcontextprotocol/logLevel"]` with a
recognized syslog severity. `notifications/message` is suppressed when that
metadata is absent and is delivered only at or above the requested threshold
on the owning response stream. Sessions for earlier revisions start with a conservative
no-log policy and `logging/setLevel` changes that threshold for that session
only. Logging notifications contain a recognized level, optional bounded
logger, and bounded JSON data; arbitrary protocol envelopes, secrets, and
client requests are rejected.

## Host callback forms

Handlers accept a function, `{module, function}`, or
`{module, function, extra_args}`. The same three forms apply to every other
host callback: a definition's `authorize`; the Plug's `:client_ip`,
`:principal_binding`, `:authorize`, and `:context_builder`; the server's
`:instructions_provider`, `:tool_presentation`, `:handler_task_init`, and
`:exception_reporter`; the `:cache_policy` `resolver`; and the
`AttestoMCP.Server.Phoenix` `:principal` builder.

A three-tuple is called with the per-call arguments first and `extra_args`
after them (`apply(module, function, call_args ++ extra_args)`), so
`client_ip: {MyApp.Net, :client_ip, [:trusted]}` calls
`MyApp.Net.client_ip(conn, :trusted)`. A three-tuple with a non-empty
`extra_args` list is refused at startup, and a tool registration returns
`{:error, {:callback_order_unconfirmed, :authorize}}`, until the host confirms
that order:

```elixir
config :attesto_mcp_server, host_callback_order: :call_args_first
```

Functions, `{module, function}` pairs, and `{module, function, []}` need no
confirmation. The [migration runbook](migration.md#30-host-callback-argument-order)
explains the confirmation for hosts upgrading from 2.x.

## Text and catalog bounds

All static catalog text and server identity text use one UTF-8 validator. Limits
are bytes, independent of `max_json_bytes` and the transport frame limits:

| Field | Maximum bytes | Empty/absent value |
| --- | ---: | --- |
| Tool, prompt, completion name | 64 | Required; existing ASCII grammar |
| Resource/template name and prompt argument name | 256 | Required |
| Title, including schema/annotation title | 1,024 | Optional |
| Description, including argument/schema description | 4,096 | Optional |
| Server name and version | 1,024 each | Nonempty when supplied; absent/nil uses default |
| Server instructions | 65,536 | Optional |

Optional catalog descriptions and titles accept absent, nil and empty strings.
Descriptions supplied as nil are stored as empty strings. Schema annotation
values must also satisfy the JSON Schema dialect's rules. URI and MIME syntax
checks still apply. Every complete definition, including extension metadata,
schemas, callbacks, the variables an anonymous callback captures, and MFA
arguments, must fit `max_definition_bytes` (default 1,000,000); see
[definition size](#definition-size) for keeping large captured data out of a
handler. The complete catalog must fit `max_catalog_bytes` (default 8,000,000)
and at most 1,000 definitions. Byte accounting uses uncompressed Erlang
external-term size, including keys and containers; it is a retained-data
budget, not an exact BEAM heap quota. Both settings accept integers from 1
through 64,000,000. Batch registration, replacement and registry recovery
enforce the same limits atomically. A failed operation leaves the prior
catalog/revision.

Use `display_text_policy: :reject` to refuse terminal controls in catalog titles,
descriptions, schema annotations, `enumNames`, server identity/instructions,
dynamic presentation, prompt messages, tool text, resource text (including embedded
resources), completion values, sampling `systemPrompt`, error `data`, logging
notifications (`logger` and `data`), elicitation messages, and public error messages.
It rejects U+0000
through U+001F, U+007F, and U+0080 through U+009F, including ESC, CSI (U+009B), and
OSC (U+009D). Tab and LF are allowed in multiline text, but not names, versions,
titles, URIs, MIME types, logger names, completion values, or `enumNames`.
Static failures are registration errors or startup `ArgumentError`s;
runtime failures return a controlled protocol error or suppress offending notifications
without the offending text.
Binary/base64 media (`"data"` paired with `"mimeType"`), `structuredContent`,
application `_meta`, and schema
const/default/enum/example data remain untouched. Existing JSON validation and
wire budgets still apply. The setting is not a promise that every opaque data
field is safe to print; clients must render untrusted data safely.

The default is `:off`: many resources and tool results are exact application data.
An unconditional rejection default for static catalog display text is safe for
protocol behavior—terminal controls have no required meaning there—but would
reject catalogs containing literal control examples. The package keeps one
explicit opt-in across static and dynamic display text. It never edits byte-exact
data silently. Text validation does not prevent semantic prompt injection,
bidirectional text deception, or malicious instructions in ordinary prose.
