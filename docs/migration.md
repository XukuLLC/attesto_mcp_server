# Migration runbook

## 3.22 dependency floors and scope hierarchy keys

Version 3.22 requires `attesto >= 2.44.0 and < 3.0.0` and
`attesto_mcp >= 2.17.1 and < 3.0.0`. The installer's attesto_phoenix range is
unchanged.

Since attesto 2.43.0, a `:scope_hierarchy` key in a wildcard grant form
(`*` or `<resource>.*`) is refused. 3.22 raises `ArgumentError` for such a key
when `AttestoMCP.Server.Plug` initializes; replace the key with the concrete
scope that grants the implied scopes. Earlier versions accepted the key, and on
attesto 2.43 every scope check that used the hierarchy then refused the request.

The webhook `:authorize` callback gets two new context fields, `:jti` and
`:grant_id`; set the `:event_webhooks` option `grant_id_claim` to the claim your
authorization server uses for the grant ID. Subscriptions stored by 3.21 keep
delivering with both fields `nil` until the client refreshes them. No migration
is needed.

## 3.21 dependency floors and webhook delivery for MCP Events

Version 3.21 requires `attesto >= 2.41.0 and < 3.0.0` and
`attesto_mcp >= 2.17.0 and < 3.0.0`. The installer requires
`attesto_phoenix >= 5.6.1 and < 7.0.0` and does not move a host pinned to 5.x to
6.x. Before you upgrade attesto_phoenix to 6.0, read its
[upgrade guide](https://hexdocs.pm/attesto_phoenix/upgrade_6_0.html).

Webhook delivery is off until you pass `:event_webhooks` to the server and offer
`:webhook` on an event type. Without them no migration is needed and existing
event types work as before. To turn it on:

1. Generate and run the table's migration. It only adds a table, so nodes on
   the previous version keep working:

   ```bash
   mix attesto_mcp_server.gen.migration --repo MyApp.Repo --event-subscriptions
   mix ecto.migrate
   ```

2. Add `{:mint, ">= 1.12.2 and < 2.0.0"}` and a 32-byte encryption key.
3. Deploy `:event_webhooks` and add `:webhook` to the `:delivery` of your event
   types. During the deploy a client may reach a node that does not offer it yet
   and get `Unsupported`. Such nodes leave existing subscriptions alone.

To turn it off, remove `:webhook` from the event types and restart. Remaining
subscriptions are not delivered; drop the table when no node uses it. See
[webhook delivery](events.md#webhook-delivery).

## 3.20 Plug 1.21 and opt-in extensions

Version 3.20 requires `plug >= 1.21.0 and < 2.0.0`. Plug 1.21.0 lowers defaults
that affect the rest of your application:

- `Plug.Parsers` accepts JSON bodies up to 1 MB (was 8 MB).
- For multipart bodies, `:length` now limits only the parts kept in memory and
  defaults to 1 MB (was 8 MB). Uploaded files have their own `:file_length`,
  8 MB by default. If you set only `:length`, Plug uses it for both and logs a
  warning.

If you accept larger requests, set the limits per parser:

```elixir
plug Plug.Parsers,
  parsers: [
    :urlencoded,
    {:multipart, length: 1_000_000, file_length: 20_000_000},
    {:json, length: 8_000_000}
  ],
  json_decoder: Phoenix.json_library()
```

A `:length` beside `:parsers` applies to every parser, so it also raises the
limit for urlencoded bodies, which was 1 MB before and still is. MCP requests are not affected; they use `max_body_bytes`.

A static resource now also answers for other spellings of its URI that used to
reach a matching template. Callers who may read the static resource get its
handler instead of the template's, and other callers get the unknown-resource
error. See the CHANGELOG.

MCP Events and extension methods are off until you register an event type or a
method. No storage migration is required. During a rolling deploy, a client may
reach a node that does not offer them yet and get `-32601`.

## 3.19 dependency floors and authorization behavior

Version 3.19 requires `attesto >= 2.40.0 and < 3.0.0` and
`attesto_mcp >= 2.16.0 and < 3.0.0`. Upgrade those packages before deploying
the server. The installer requires `attesto_phoenix >= 5.5.0 and < 6.0.0`.

- Method checks, definition checks, legacy streams, and modern subscriptions
  honor broader scopes configured in `auth: [scope_hierarchy: ...]`.
  Insufficient-scope challenges still list the operation's required scopes.
- Elicitation requires the client to declare the requested mode. An
  undeclared mode returns the missing-capability error. An omitted mode
  defaults to form, and an empty elicitation capability authorizes form only.
- Initial HTTP authentication and stream reauthorization split verified
  access token scope claims on ASCII spaces. A claim containing any invalid
  scope token grants no scopes (RFC 6749 §3.3).

Set `tool_schema_errors_as_results: true` to return an `isError` tool result
with bounded correction feedback for schema-invalid object or omitted
arguments. The default returns JSON-RPC `-32602` for these failures.

## 3.18 MCP Apps and dependency requirements

Version 3.18 requires `plug >= 1.20.6 and < 2.0.0`. If your application
includes Mint, use `mint >= 1.12.0 and < 2.0.0`. No storage migration is
required.

Existing static MCP App registrations keep working. If you registered
placeholder HTML and replaced the resource handler to read a compiled asset,
pass `html: fn -> File.read(path) end` directly to the registration helper
and remove the handler replacement. The server validates each document and
keeps the configured UI metadata. An unavailable file fails that read, and
the next read tries again. See the [MCP App examples](extensions.md#mcp-apps).

## Rolling deploy from 3.15.1 (struct-free session bindings)

The database schema is unchanged; no migration applies. Durable session records
remain `format_version` `1`.

The session decoder now scans external-term bytes before calling
`:erlang.binary_to_term/2` and refuses every map with an atom `:__struct__`
key. Struct-bearing bindings (including every HTTP session's
`AttestoMCP.Server.InteractionOwner` and any host principal struct used without
a `principal_binding` callback) are converted at the `Session` boundary into a
struct-free canonical plain-data envelope (`%{"$attesto_binding_v1" => ...}`) on
write and on comparison. Plain-data bindings without structs keep the exact
wire bytes written by 3.15.1.

What operators see during a mixed 3.15.1 / new-version rolling deploy:

- Plain-data sessions (for example direct core or stdio sessions whose
  principal and tenant contain no structs) work across both 3.15.1 and new
  nodes without interruption.
- A legacy HTTP session (or any session with a struct binding) created on a
  3.15.1 node cannot be decoded by a new node. If a request for that session
  lands on a new node, the new node responds with `404` (`session_not_found`)
  so the client re-initializes as described by the MCP Streamable HTTP
  transport specification (`2025-11-25` and `2025-06-18`). The new node neither
  deletes nor rewrites the stored row, so 3.15.1 peers can continue serving it
  and the row expires on its own TTL.
- A legacy HTTP session (or any session with a struct binding) created on a new
  node stores struct-free plain data that 3.15.1 decodes cleanly without error.
  If a request for that session lands on a 3.15.1 node, the binding comparison
  returns not-found (`404`) and the 3.15.1 node leaves the row intact without
  deleting or corrupting it.
- During the mixed-version window, `max_sessions_per_principal` counts 3.15.1
  struct-bearing sessions and new-version struct-bearing sessions separately
  because their encoded `"principal"` strings differ. Once every node runs the
  new release and old sessions expire, counting converges.
- Callers that inspect `session.principal` or `session.tenant` on a
  `%AttestoMCP.Server.Session{}` returned by `Session.from_record/1` or
  `Server.get_session/4` now observe the struct-free canonical map for
  struct-bearing bindings instead of the original struct. Use
  `Session.same_principal?/2` and `Session.same_tenant?/2` for ownership
  checks. Handler `context.principal` and `context.principal_binding` values
  are unchanged.
- Hosts using Ecto SQL adapters with PostgreSQL pull `db_connection >= 2.10.3`
  through the new optional dependency floor.

## 3.17 installer requirement

The installer requires `attesto_phoenix >= 5.4.0 and < 6.0.0` (was
`>= 4.24.0 and < 6.0.0`). It narrows an overlapping requirement such as
`~> 5.0` to that range and refuses a requirement that allows only earlier
versions, such as `~> 4.0`, before editing any file. A host on attesto_phoenix
4.x upgrades to 5.4 or later first; see the attesto_phoenix
[5.0 upgrade guide](https://hexdocs.pm/attesto_phoenix/upgrade_5_0.html).

Applications that already ran the installer keep their `mix.exs` unchanged.
The server package has no `attesto_phoenix` dependency and no storage change,
so 3.16 and 3.17 nodes can serve side by side during a rolling deploy.

## 3.16 dependency floors

Version 3.16 requires `attesto >= 2.39.0 and < 3.0.0` and
`attesto_mcp >= 2.15.0 and < 3.0.0`, which carry the December 2026
key-admission, X.509 and DPoP fixes. Upgrade those packages before deploying
the server.

## 3.15 dependency floors and DPoP-only mounts

Version 3.15 requires `attesto >= 2.37.0 and < 3.0.0` and
`attesto_mcp >= 2.14.0 and < 3.0.0`. Upgrade those packages before deploying
the server. In a coordinated source build, compile Attesto first, then
AttestoMCP, and finally this server so AttestoMCP sees the candidate core API.

A mount configured with `dpop_bound_access_tokens_required: true` now
advertises that requirement in protected-resource metadata and consistently
uses algorithm-bearing DPoP challenges for anonymous, invalid-token, and
route-scope refusals. Definition-scoped denials retain the existing neutral
unknown-definition response and omit authentication details so they do not
disclose hidden definitions. Clients must send a DPoP-bound access token under
the `DPoP` authorization scheme together with its proof.

Skill frontmatter now rejects empty maps and lists because the reference
StrictYAML parser cannot preserve their types without forbidden flow tokens.
Before upgrading, omit optional empty collections or populate them; otherwise
`skill_registrations!/2` will reject that Skill during startup.

No storage migration is required.

## 3.12 challenge scope

3.12.0 omits `scope` from built-in 401 challenges by default. An anonymous
challenge with `mcp:tools` configured for `initialize` appeared as the first
line in 3.11.0 and appears as the second line in 3.12.0.

```http
WWW-Authenticate: Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:tools"
WWW-Authenticate: Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp"
```

Clients that used the 3.11.0 hint requested only the method's minimum. When
a server filters listings by scope, clients cannot see tools outside their
grant and receive no `403 insufficient_scope` for them to trigger step-up
authorization. Clients following the MCP scope selection strategy now request
all `scopes_supported` from Protected Resource Metadata.
[MCP 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-selection-strategy)
and [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#scope-selection-strategy).

Set `auth: [challenge_scopes: &AttestoMCP.Server.Plug.method_challenge_scopes/1]`
to restore the 3.11.0 hint. Set `challenge_scopes: []` in `:auth` to omit the
hint explicitly. A `403 insufficient_scope` challenge still names the required
scopes.

Version 3.12 requires `attesto_mcp >= 2.12.1 and < 3.0.0`, `jsv ~> 0.28.0`,
and `idna ~> 8.0`. The installer requires `attesto_phoenix >= 4.24.0 and < 5.0.0`.

No storage migration is needed, and 3.11 and 3.12 nodes can serve side by side
during a rolling deploy; clients that connect to a 3.11 node during the deploy
still see the scope hint.

## 3.11 dependency floors and sampling

Version 3.11 requires `attesto_mcp >= 2.12.0 and < 3.0.0`, which requires
`attesto >= 2.29.0 and < 3.0.0`. The installer's `attesto_phoenix` range is
unchanged. No storage migration is needed.

- Browser pages on another origin are refused with 403 unless listed under
  `:allowed_origins` in `:auth`.
- Sampling requests follow each protocol revision's schema: `maxTokens` is
  required, tool definitions and histories are validated, and a request with
  `tools` or `toolChoice` goes only to a client that declared
  `sampling.tools`. Check handlers that return `sampling/createMessage`
  requests against the [sampling guide](interactive.md#sampling-and-tool-use).
- Upgrade every node that can receive a retry before a host starts a
  tool-enabled sampling flow: 3.10 rejects `tool_use` results.

## 3.10 dependency floors

Version 3.10 requires `attesto_mcp >= 2.11.0 and < 3.0.0`, which requires
`attesto >= 2.28.0 and < 3.0.0`. The installer now requires a direct Hex
`attesto_phoenix` requirement overlapping `>= 4.23.0 and < 5.0.0` (was
`>= 4.22.0`). Upgrade a Phoenix host to that range before running the
installer, then run `mix deps.get`.

These releases preserve transient principal and verifier outages as 503
`temporarily_unavailable`. No migration is needed. Update telemetry consumers
for the principal-unavailable event, exception field, and authentication outcome
as described in [HTTP transport and authentication](http.md). Deploy the required Attesto and
AttestoMCP releases before this server; older nodes continue to deny access
with 401 during a rolling upgrade.

## 3.9 dependency floors

Version 3.9 requires `attesto_mcp >= 2.10.0 and < 3.0.0`, which requires
`attesto >= 2.26.0 and < 3.0.0`. The installer now requires a direct Hex
`attesto_phoenix` requirement overlapping `>= 4.22.0 and < 5.0.0` (was
`>= 4.18.0`). Upgrade a Phoenix host to that range before running the
installer, then run `mix deps.get`. Rerun `mix attesto_mcp_server.install`
to add `body_reader: {AttestoPhoenix.DuplicateParameterGuard, :read_body, []}`
to a standard `AttestoMCP.Server.PhoenixParser` plug; protocol form/JSON
requests without that reader are refused. Integrate custom body readers
manually as described in the [setup guide](setup.md). A host using the local
DPoP replay cache must supervise `{Attesto.DPoP.ReplayCache, single_node?: true}`;
deployments with more than one node must configure a shared `:replay_check`.
The installer starts no replay cache.

## 3.8 dependency floors

Version 3.8 requires `attesto_mcp >= 2.9.0 and < 3.0.0`, which requires
`attesto >= 2.22.0 and < 3.0.0`. The installer now requires a direct Hex
`attesto_phoenix` requirement overlapping `>= 4.18.0 and < 5.0.0` (was
`>= 4.17.0`). Upgrade a Phoenix host to that range before running the
installer, then run `mix deps.get`. A mount whose resource audience comes from
an `http` origin on a host that is not loopback is now refused, including one
admitted through `:allow_dynamic_origin` and `:allowed_hosts`; serve that host
over HTTPS.

## 3.7 dependency floors

Version 3.7 requires `attesto_mcp >= 2.8.0 and < 3.0.0`, which requires
`attesto >= 2.21.0 and < 3.0.0`. The installer now requires a direct Hex
`attesto_phoenix` requirement overlapping `>= 4.17.0 and < 5.0.0` (was
`>= 4.16.0`). Upgrade a Phoenix host to that range before running the
installer, then run `mix deps.get`. attesto_mcp 2.8.0 raises at boot when
`offline_access` is a required scope or is listed in `scopes_supported`.
attesto_phoenix 4.17.0 turns CORS on by default and enforces credential status
in its verifier. See their changelogs.

## 3.6 dependency floors

Version 3.6 requires `attesto_mcp >= 2.7.0 and < 3.0.0`, which requires
`attesto >= 2.20.0 and < 3.0.0`. The installer now requires a direct Hex
`attesto_phoenix` requirement overlapping `>= 4.16.0 and < 5.0.0` (was
`>= 4.15.1`); earlier 4.x releases derive the DPoP target URI from the request
`Host` at protected resources. Upgrade a Phoenix host to that range before
running the installer, then run `mix deps.get`. See the 3.6 changelog entry for stricter legacy
GET stream reauthorization on server-initiated requests, expanded
`display_text_policy: :reject` coverage, strict `requestedSchema` and
undeclared elicitation response key rejection, and lowercase URI host checking.

## 3.5 dependency floors

Version 3.5 requires `attesto_mcp >= 2.6.0 and < 3.0.0`, which requires
`attesto >= 2.19.0 and < 3.0.0`. The installer now requires a direct Hex
`attesto_phoenix` requirement overlapping `>= 4.15.1 and < 5.0.0`. Upgrade
older Phoenix hosts to that range before running the installer, then run
`mix deps.get`.

## 3.4 hardening

Registration now checks all catalog display text and server identity text.
Descriptions may be absent, nil, or empty across primitive types; nil descriptions
are stored as empty strings. Titles may be absent, nil, or empty (nil titles are
omitted on the wire). See [text and catalog bounds](registration.md#text-and-catalog-bounds)
for the field limits. Invalid UTF-8 and excessive static text fail at registration
or startup instead of at the first response. `max_definition_bytes` and
`max_catalog_bytes` bound retained data independently from `max_json_bytes`.
Large captured handler environments and MFA extra arguments count too; build
large responses inside a handler or explicitly raise the registration budget.
The existing response limits still apply after assembly.

`display_text_policy: :reject` is an opt-in policy. Its default is `:off` because
resource and tool text can represent exact application data. Use it for servers
whose display text does not need terminal controls. It rejects CR as well as ESC,
C0/C1 and DEL; tab and LF are allowed in multiline fields. Normalize CRLF content
in the host if LF is the intended representation. Nothing is silently rewritten.

Both legacy elicitation revisions now require a valid outbound form schema and
validate accepted content against it. Existing calls that omitted the schema must
supply `requestedSchema`, such as `%{"type" => "object"}` for an unconstrained
object. Decline and cancel need no content. HTTPS is now required for URL mode;
`elicitation_allow_loopback_http: true` permits only literal loopback development
hosts. This setting is independent of the HTTP mount's authentication `allow_http`
option and never enables HTTP to an arbitrary host.

Continuation tokens and URL approvals now include issuer, subject, client and
tenant independently of `principal_binding`. HTTP legacy sessions store that
same complete owner in their existing principal field. Drain existing sessions
and restart pending interactions when upgrading: old records/tokens fail closed,
without a database migration. Upgrade replicas together; do not redeem old
approvals by falling back to the old hash. Custom stores keep the same callbacks
and columns; the `subject_hash` value now hashes a versioned complete owner.

Custom `principal_binding` callbacks keep their existing argument and return
contract. Their result is preserved inside the owner; it does not replace the
verified issuer/subject/client/tenant fields. If a callback already includes those
fields in a tuple, it can remain unchanged. Keep that tuple stable across request
and browser authentication. Reconstruct browser completion owners using
`AttestoMCP.Server.InteractionOwner.from_context/1` from verified identity and pass
the result to `resolve_url_elicitation/3` and `consume_url_elicitation/3`. A bare
binding still works for approvals originally staged without any additional
identity fields; it cannot redeem an HTTP-owned approval. Direct core/stdio
integrations must supply trusted `issuer`, `subject`, `client_id`, and `tenant`
when available. Never obtain these values from request parameters or the approval
URL. Possession of an ID authenticates nobody.

Modern subscriptions now end when the stored authorization callback refuses a
matching delivery, including when principal loading returns nil or the binding
callback fails. Mapping a fresh principal to the same stable owner remains valid.
The separate per-publication authorizer still permits event-only suppression.


This guide maps an existing MCP catalog and deployment onto
`AttestoMCP.Server`. It focuses on choices that affect compatibility,
authorization, and rollout safety. The guides listed in the [README](../README.md#documentation) contain the
complete option reference.

## 3.0 host callback argument order

3.0 changes the argument order of `{module, function, extra_args}` host
callbacks: the per-call arguments come first and `extra_args` last, as in
every other Attesto package. Before 3.0, `extra_args` came first. The arity
does not change, so a callback left in the old order would still start and
then receive its arguments swapped; one with a catch-all clause would quietly
stop doing its job.

1. Find every three-tuple with a non-empty `extra_args` list among the plug's
   `:client_ip`, `:principal_binding`, `:authorize`, and `:context_builder`; a
   tool's `authorize`; the server's `:instructions_provider`,
   `:tool_presentation`, `:handler_task_init`, and `:exception_reporter`; the
   `:cache_policy` `resolver`; and the `AttestoMCP.Server.Phoenix`
   `:principal` builder. Functions, `{module, function}` pairs, and
   `{module, function, []}` are unaffected.
2. Move the extra parameters of each such function to the end:
   `client_ip: {MyApp.Net, :client_ip, [:trusted]}` calls
   `MyApp.Net.client_ip(conn, :trusted)`, not
   `MyApp.Net.client_ip(:trusted, conn)`.
3. Confirm the new order in `config/config.exs`. From 3.1, a three-tuple with
   extra arguments is refused at startup (and a tool registration returns
   `{:error, {:callback_order_unconfirmed, :authorize}}`) until this is set:

   ```elixir
   config :attesto_mcp_server, host_callback_order: :call_args_first
   ```

4. Add a test for each such callback that asserts on its output (the client
   IP it extracts, the context it builds, the decision it returns), not only
   that the server starts.

The [CHANGELOG](../CHANGELOG.md) has the full 3.0 entry.

## 2.4 request metadata, presentation, and cache hints

The new options are additive: `max_request_meta_bytes`,
`instructions_provider`, `tool_presentation`, `cache_policy`, `server_icons`,
and `export_schema_dialect`. Without them, catalogs, instructions, and the
private 30-second cache hint behave as in 2.3. No migration, database column,
or Phoenix change is required.

These corrections apply to every deployment:

- A request whose `_meta` object encodes above 65,536 bytes now returns invalid
  params (`"request_meta_too_large"`). Raise `max_request_meta_bytes`, up to
  `max_json_bytes`, if clients legitimately send larger metadata.
- A multi-round retry must repeat operation parameters and metadata other than
  `traceparent`, `tracestate`, `baggage`, `progressToken`, and
  `io.modelcontextprotocol/clientInfo`. These tracing/progress/display fields
  may differ, so a fresh trace context does not cause `invalid_request_state`.
  Application metadata, unknown extension metadata, protocol version, and
  client capabilities remain bound to the original request. Put operation
  targets and confirmation-bound values in operation parameters, and never
  derive them from tracing/progress/display fields. A retry exposes its current
  metadata snapshot. In-flight state issued by 2.3 can be rejected once when
  these fields are present; the client starts the request again.
- Otherwise cacheable complete results from a multi-round retry now carry
  `ttlMs: 0` and `cacheScope: "private"`. Completed `tools/call` retries discard
  authored cache-hint extras; ordinary tool calls retain permitted extra fields
  and do not become standard cacheable operations.
- Direct tool dispatch checks definition visibility before consuming retry
  state. A denied attempt does not prevent a later authorized retry.
- `cacheScope: "public"` now also requires a caller-independent response. With
  `cache_scope: :public`, `allow_public_cache: true`, and a trusted
  `public_catalog` context, a list containing a definition with scope clauses
  or an `authorize` callback, a list served under an HTTP definition policy,
  or a read of such a resource is now private. Paginated lists are private on
  every page, including the final page, because continuation cursors bind the
  caller. Unpaginated invariant lists remain eligible for public scope.
- Resource result metadata is considered potentially personalized when it
  contains an authored identity different from the configured constant, other
  result metadata, or metadata on resource contents. Such results are private
  and use zero TTL unless an explicit policy supplies freshness. A valid
  authored identity equal to the configured constant remains eligible for
  public scope.
- A definition's `cache:` policy applies even without a server-level
  `cache_policy`; leaving both absent retains the previous option precedence.
- A list page with `nextCursor` is capped at the cursor lifetime, and a private
  hint is capped at the remaining lifetime of the verified access token.
- `cache_ttl_ms` must be at most 9,007,199,254,740,991 (the largest JSON-safe
  integer); larger values fail at startup.
- Session-bound `resources/read` and `prompts/get` results no longer pass
  through handler-supplied `ttlMs` or `cacheScope` fields, which those revisions
  do not define.
- Handler-authored `io.modelcontextprotocol/serverInfo` metadata uses bounded
  wire validation. Empty optional text and icon arrays and HTTP/HTTPS icon URLs
  are preserved. Unsupported fields, malformed values, or exceeded budgets
  cause the configured identity to be stamped instead. Configured/presentation
  icons additionally enforce image MIME types and size syntax.
- The `cache/choice` telemetry event adds bounded `method` and `source`
  metadata.

Handlers that read client metadata should use `context.request_meta` rather
than re-reading transport input, and must treat it as untrusted. Hosts that
need caller-specific tool text should use `tool_presentation` rather than
replacing the catalog per connection; availability still comes from scope
clauses and `authorize`.

## JSON Schema evaluation and format policy

The JSV evaluator accepts standard reference scope and unevaluated annotations
that the previous bounded validator rejected or evaluated incorrectly. Remote
references and custom network dialects remain unavailable. Data is never cast
and schema defaults remain annotations during dispatch.

Tool input and structured output retain format assertions in 2.x. A server can
select `schema_formats: false` to treat formats as annotations; protocol
elicitation URLs and form responses continue to assert formats in either mode.
Direct callers of `Schema.validate/3` and `apply_property_defaults/3` also retain
format assertions by default. Pass `formats: false` to use annotation semantics.

JSV adds `abnf_parsec`, `nimble_parsec`, `texture`, `idna`, and Decimal to the
base runtime dependency graph. Successfully compiled schemas are reused across
request workers by an application-owned cache, capped at 64 entries and 8 MiB
of estimated BEAM term and binary storage, with a 256 KiB per-entry limit.
Native compiled-regex allocations on OTP 28 and later are outside that byte
estimate; existing schema-node and pattern limits also apply. The cache
distinguishes schemas, format policies, and byte budgets. Instances and validation results
are never cached; all size checks and validation timeouts still apply. Cache
unavailability falls back to compilation. Binary slices are detached from
larger source buffers before entering the cache.

On the development machine, warm validation of small schemas took 26–49
microseconds after caching, compared with 189–447 microseconds before caching.
A comparison using alternating engines in one BEAM measured real tool dispatch
at 121 microseconds for a small schema and 622 microseconds for a 20-item input;
the previous limited validator took 128 and 491 microseconds respectively.
Large input/output dispatch remained 12–27% slower than that older validator,
and an output-heavy mixed workload had 7–18% lower throughput. New schemas
still pay compilation costs of roughly 0.24–1 millisecond in these workloads,
and embedded meta-schema initialization took about 43 milliseconds.
These measurements depend on the workload and machine;
benchmark representative schemas before planning throughput. Initialization
uses a node-local lock, and embedded meta-schemas are reused on the node.
In 2.4, the fixed embedded meta-schemas initialize at application startup,
before request handling. The three fixed roots share a ten-second startup
deadline, and startup fails if initialization fails. User-supplied schema
compilation and evaluation retain their one-second deadlines.
Existing public validation reasons are preserved where a corresponding legacy
reason exists; newly supported constraints return `{:schema_validation, ...}`.

The rate-limit error code changes from the undefined reserved `-32029` to the
application code `-33029`; HTTP status remains 429. Clients matching the numeric
code must update. Existing legacy `-32000` and `-32003` errors are retained for
wire compatibility; they are not examples for new application errors.

## 2.0 deployment hardening

Version 2.0 makes the Phoenix parser bypass match each configured decoded path
as a segment prefix, including its trailing or repeated-slash equivalents and
every deeper child path. This is a body-parsing boundary, not proof of router
ownership: ordinary routes below that prefix also bypass host parsing. Do not
place unrelated routes below a configured MCP parser prefix. Unsupported child
requests remain unread until the authenticated MCP Plug rejects them. Hosts
with a manual parser bypass should make the same segment-aware change.

Rate-limit buckets still use `conn.remote_ip` verbatim by default, including a
non-IP local-peer term. A deployment behind a proxy can set the MCP Plug's
`client_ip` callback to return a canonical IPv4 or IPv6 tuple from the host's
trusted, proxy-normalized connection state. Explicit callback failures and
non-IP returns fail closed and emit neutral `client_ip/exception` telemetry.
Use the same source for authenticated and failed-authentication traffic; never
select a raw client-supplied `X-Forwarded-For` entry.

Existing deployments with `session_clustered: true` must now configure the same
explicit shared `cursor_secret` on every node. The secret must be at least 16
bytes; 32 bytes is recommended. An omitted or short secret refuses startup
rather than generating incompatible per-process cursor keys. Load-balanced
multi-node deployments serving stateless `2026-07-28` requests must also
configure the same explicit secret on every node, even when
`session_clustered` is false, if cursors may cross nodes. Cursors bind to final
visible catalog content rather than node-local mutation history, so peers may
reach identical content through different registration histories when their
catalog and pagination context agree. Deterministic continuation also assumes
every node uses the same OTP major. A mixed-major rolling upgrade may
invalidate in-flight cursors, so clients should restart pagination across that
boundary. During a rolling deployment from 1.1.x to 2.0.0, the cursor payloads
from those releases are mutually invalid; clients carrying an in-flight cursor
must restart pagination from the first page.

Every periodic session cleanup also emits `session_store/cleanup/start` and
`session_store/cleanup/stop`; the stop event reports a bounded reaped count and
a neutral success or unavailable outcome. Its duration covers the store cleanup
call and the bounded return normalization, failure reporting, and namespace
filtering around that call, but excludes start telemetry, local stream closing,
and clustered close broadcast. An adapter response over 1,000 keys (or an
otherwise malformed response) is rejected as unavailable rather than
truncated; adapters must return bounded batches across later passes.

## 1.0 host integration controls

Version 1.0 keeps the 0.14 transport, authentication, strict-output, and
string-key argument defaults. Upgrading the dependency alone does not require
new OAuth consent, token issuance, a database migration, or changes to existing
registrations.

The new host ergonomics are explicit choices:

- set the HTTP Plug's `principal_binding` callback when a loaded principal is a
  struct or otherwise changes between requests;
- set its `authorize` callback for one post-auth policy gate covering the
  complete mount;
- choose `tool_argument_keys: :atoms` for existing atom-key handlers and
  `output_canonicalization: :json` or `:jason` for protocol-encoded structs and
  atom values;
- use `AttestoMCP.Server.Test.call_tool/4` to port focused tool tests through
  normal dispatch; and
- pass a bounded path list to `PhoenixParser` when one endpoint serves several
  named MCP servers.

Enabling `principal_binding` changes the value compared with stored
session-bound ownership records. Existing version-1 rows remain readable, but
an old row fails closed when its stored principal does not equal the new
binding. Drain those clients or let their sessions expire and reconnect when
turning the option on. The session-free `2026-07-28` transport is unaffected.

Custom session stores need no change unless operator ID pagination is wanted;
implement the optional `list_active_keys/4` callback to enable
`active_session_ids/2`.

## 0.14 durable session storage

Version 0.14 adds an optional PostgreSQL-backed store for clients that use the
session-bound `2025-11-25` or `2025-06-18` revisions. Merely upgrading the
dependency does not create a table, run a migration, or move existing ETS
sessions. The current in-memory default remains available, and the
session-free `2026-07-28` revision does not need this store.

For the batteries-included Phoenix path, rerun the installer. When it finds
exactly one statically confirmed PostgreSQL Repo that is supervised as a
literal application child, it configures that Repo and prints the explicit
migration command. Ambiguous, dynamic, unsupervised, and non-PostgreSQL setups
are never guessed. You can also make the choice explicit:

```console
mix attesto_mcp_server.install \
  --base-url https://api.example.com \
  --session-store ecto \
  --repo MyApp.Repo

mix attesto_mcp_server.gen.migration --repo MyApp.Repo
mix ecto.migrate
```

Run the generated migration before deploying the configuration. Every node
serving one named MCP server must use the same Repo, table, namespace, and
optional PostgreSQL schema prefix. Ensure the Repo starts before the MCP server
child. Existing ETS session IDs cannot be copied into the database, so clients
with an active session-bound connection may initialize once after the cutover;
OAuth grants and tokens are unaffected. Keeping ETS requires no migration and
may be selected explicitly with `--session-store ets`.

During a rolling upgrade, an older node treats a persisted record with a future
`format_version` as unavailable and leaves it untouched. Reads, ownership
checks, touches, and session updates therefore cannot erase state written by a
newer node; deploy the reader that understands the new version before relying
on that state. An explicit `Server.delete_session/2` remains an intentional
deletion request. Malformed records with a version understood by the running
package continue to be discarded according to the normal corruption policy.

Before cutover, confirm custom-store records are JSON-native maps with UTF-8
string keys; the Ecto adapter rejects BEAM-specific values instead of coercing
them. Use a database role limited to the intended table/schema because rows
contain authenticated principal and tenant bindings. Allow pool capacity for
application traffic plus concurrent MCP requests. Runtime database waits are
bounded (one-second row locks, 1.5-second query calls, three-second
transactions). Record-bearing listings return a bounded snapshot of the first
eight active rows; concurrent row locks may cause `list_active` to omit
otherwise active rows. Cleanup trusts indexed expiry, selects only keys, and
claims at most 1,000 rows. Session expiry uses wall-clock timestamps while
refreshes preserve monotonic activity, so clock skew can extend a session's
effective TTL; synchronize clocks across every node using the durable store.
Monitor
`[:attesto_mcp_server, :session_store, :failure]` for neutral `:unavailable` and
`:corrupt_discarded` outcomes during rollout.

## 0.13 dependency boundary

Version 0.13 requires `attesto_mcp >= 1.3.0 and < 2.0.0`. Run `mix deps.get`
after upgrading; direct Phoenix hosts may keep a compatible
`attesto_phoenix` requirement from the supported `>= 2.14.1 and < 4.0.0`
range.

## Arriving from anubis_mcp

Port one public Anubis component at a time into an
`AttestoMCP.Server` registration. The mapping in this section uses the
documented component callbacks, response builders, frame/context fields, and
generated JSON Schema APIs from
[`anubis_mcp`](https://hexdocs.pm/anubis_mcp/); it does not depend on
implementation details.

### Convert tool responses and callback returns

Anubis tool components return a response together with a frame. An AttestoMCP
tool handler returns `{:ok, result}` or `{:error, reason}` and does not return a
mutable frame. Move durable mutations into application-owned storage and build
the MCP result with `AttestoMCP.Server.Content` and
`AttestoMCP.Server.Result`. In the table, `context` is the AttestoMCP handler's
second callback argument:

| Anubis tool response | AttestoMCP handler return |
| --- | --- |
| `Response.text(Response.tool(), text)` | `{:ok, Result.tool_from_context(Content.text(text), context)}` |
| `Response.structured(Response.tool(), value)` | `{:ok, Result.tool_from_context(Content.text("structured response"), context, structured_content: value)}` |
| `Response.json(Response.tool(), value)` | `{:ok, Result.tool_from_context(Content.text(Jason.encode!(value)), context)}` |
| `Response.error(Response.tool(), message)` | `{:error, Result.error(message, "domain_code")}` |

Set the server's `output_canonicalization: :jason` option when the migrated
structured values include the atom values or Jason-encoded structs common in
existing components. `tool_from_context/2,3` inherits that setting and the
server's JSON budget. If `value` is already JSON-native, retain the strict
default. Review every derived encoder's field list before relying on it so
private struct fields cannot become MCP output.

`Result.error/2` is for bounded business text and an optional stable code that
are deliberately safe to disclose. Unexpected failures should remain ordinary
private errors. For structured output, choose useful fallback text rather than
assuming every client renders `structuredContent`.

For example, a tool registration can retain its domain function while changing
only the MCP adapter:

```elixir
alias AttestoMCP.Server.{Content, Result}

{:tool, "get_item",
 %{
   input_schema: input_schema,
   output_schema: output_schema,
   required_scopes: ["items.read"],
   handler: fn arguments, context ->
     case MyApp.Items.fetch(context.principal, arguments["id"]) do
       {:ok, item} ->
         value = %{"id" => item.id, "name" => item.name}

         {:ok,
          Result.tool_from_context(Content.text(item.name), context,
            structured_content: value
          )}

       :not_found ->
         {:error, Result.error("item not found", "item_not_found")}
     end
   end
 }}
```

### Replace frame access with handler context

Map authenticated and application-owned values explicitly:

| Anubis callback value | AttestoMCP handler value |
| --- | --- |
| `Frame.subject(frame)` | `context.principal` |
| `Frame.scopes(frame)` | `context.scopes` |
| Verified details read through `Frame.authorization(frame)` | the specific verified `context.attesto_mcp_claims` or `context.attesto_mcp_sender` field needed by the handler |
| Mutable values in `frame.assigns` | no direct equivalent; keep state in application-owned storage and expose request-time host data through `context.host_context` |

Treat the handler context as read-only. `context.host_context` is rebuilt for
the authenticated request; it is not session state and is not a mutable-frame
replacement. Do not merge untrusted request values into package-owned
principal, scope, claims, or sender keys. Data that previously changed by
returning a new frame needs an application-owned process or datastore with its
own lifecycle.

### Carry scopes and schemas into registrations

Move a component's `scopes:` list to the registration's `required_scopes`.
Both are all-of declarations. If the new definition also accepts a different
complete grant, add it under `alternative_scope_sets`; do not flatten
alternatives into the primary list.

Replace Peri `schema do` and `output_schema do` blocks with JSON Schema maps.
An existing Anubis component exposes the JSON Schema produced by those public
DSLs through `input_schema/0` and, when declared, `output_schema/0`. A one-time
pretty-printed dump is a useful starting point:

```elixir
schemas = %{
  "input" => MyApp.Tools.GetItem.input_schema(),
  "output" => MyApp.Tools.GetItem.output_schema()
}

IO.puts(Jason.encode!(schemas, pretty: true))
```

Review the resulting maps and validate each against this package's bounded
local subset before registration:

```elixir
:ok = AttestoMCP.Server.Schema.validate_schema(input_schema)
:ok = AttestoMCP.Server.Schema.validate_schema(output_schema)
```

There is no component conversion pass during AttestoMCP registration. Express
a nullable property directly in JSON Schema, for example
`%{"type" => ["string", "null"]}`, rather than carrying forward a generated
`oneOf`-with-null union solely for nullability.

### Choose argument-key and output conversion policy

JSON requests arrive with string keys. The default
`tool_argument_keys: :strings` preserves them, so Anubis callbacks that matched
atom-keyed validated parameters must change `arguments[:id]` to
`arguments["id"]`. A server may opt into `tool_argument_keys: :atoms`; only
literal keys declared by input-schema `properties` are eligible, only already
existing atoms are used, and undeclared client keys remain strings. The bounded
conversion never creates atoms from request data.

The default `output_canonicalization: :strict` accepts JSON-native values. It
does not implicitly encode non-boolean atom values or structs. Convert enums,
dates, times, decimals, and application structs to explicit JSON values before
passing them to `Result.tool/1,2`, or deliberately select
`output_canonicalization: :json` for the standard `JSON.Encoder` protocol or
`:jason` for `Jason.Encoder`. Both opt-in modes stringify non-boolean atoms and
still apply the server's output budgets, output schema, and final wire
validation. Raw handler returns inherit the server mode. A handler constructing
a complete tool result should use `Result.tool_from_context/2,3`; it carries
the server mode and JSON budget into the constructor before validation. Keep
`Result.tool/1,2` for standalone construction when no handler context exists.

After porting each component, use `AttestoMCP.Server.Test.call_tool/4` with a
representative principal and scopes. It exercises the registered input schema,
scope clauses, definition `authorize`, handler, output schema, and complete
wire result without requiring an HTTP token. Keep separate Plug tests for the
authentication and sender-constraint boundary.

## 1. Inventory the catalog

Represent each primitive as one registration tuple:

```elixir
registrations = [
  {:tool, "sum", tool_definition},
  {:resource, "urn:guide:index", static_resource_definition},
  {:template, "urn:guide:item/{id}", resource_template_definition},
  {:prompt, "review", prompt_definition},
  {:completion, "review", completion_definition}
]
```

The supported tuple types are `:tool`, `:resource`, `:template`, `:prompt`, and
`:completion`. Identities, definitions, handlers, schemas, URI templates, and
scope declarations are validated before registration. The complete catalog and
each atomic startup, addition, replacement, or recovery batch contain at most
1,000 entries across all primitive types. Repeated additions cannot bypass the
total.

Prefer startup registration when the entire catalog is known during boot:

```elixir
children = [
  {AttestoMCP.Server,
   name: MyApp.MCP,
   registrations: registrations}
]
```

`start_link/1` returns only after the whole batch has been validated and
installed. `AttestoMCP.Server.API.register_all/2` provides the same atomic
validation for additions after startup. A duplicate or invalid entry rejects
the whole batch, leaves the previous catalog revision unchanged, and emits no
invalidation. An addition that would exceed the 1,000-definition total behaves
the same way.

For a generated catalog, `AttestoMCP.Server.API.replace_catalog/2` atomically
makes one validated batch the complete catalog. Omitted definitions are
removed. An identical batch is a no-op; a changed batch advances the revision
once and emits one list-changed notification for each affected advertised
catalog category. Resources and templates share one category; completion-only
changes emit none. Keep the application's generated or persisted catalog as
the source of truth.

## 2. Adapt handler inputs and results

Handler input depends on the primitive:

| Primitive | Handler input |
| --- | --- |
| Tool | JSON arguments map |
| Prompt | `%{name: name, arguments: arguments}` |
| Resource or template | `%{uri: uri, params: template_params}` |
| Completion | `%{ref: ref, argument: argument, value: value, context: context}` |

The declared envelope fields use atom keys. Nested client-supplied MCP values
retain JSON string keys. Resource multi-round retries also add their
string-keyed response entries at the top level of the resource envelope.

Handlers may be arity-one functions, arity-two functions, or supported MFA
callbacks. The second function argument is the authenticated request context.
Use `{:ok, value}` for success and
`{:error, AttestoMCP.Server.Result.error(message, code)}` only for an error
deliberately approved for client disclosure. Modern tool, prompt, and resource
handlers may return `{:input_required, requests}` when multi-round input is
needed.

Use the public constructors for standard output:

```elixir
alias AttestoMCP.Server.{Content, Result}

tool_result =
  Result.tool(Content.text("saved"),
    structured_content: %{"id" => "item-7"}
  )

resource_result =
  Result.resource(
    Content.resource_text("urn:item:7", "contents", mime_type: "text/plain")
  )

prompt_messages = [
  Content.prompt_message(:user, Content.text("Review item 7"))
]
```

The standalone values above use the secure constructor defaults. Inside an
arity-2 tool handler or shared adapter, prefer `Result.tool_from_context/2,3`
so the complete tool result inherits the supervised server's selected output
setting and JSON budget. Use standalone `Result.tool/2` when a deliberate
per-result override is required.

`Content` also constructs image, audio, resource-link, embedded-resource, and
blob content. Constructors emit canonical string-key maps and reject invalid,
unknown, or duplicate options. Image, audio, and blob arguments are already
encoded wire values and must be canonical padded Base64. Valid raw maps remain
supported when an extension member is needed.

## 3. Separate static resources from templates

Register a static resource when the client URI must equal one fixed URI.
Register a `:template` when the server needs to extract bounded variables from
the requested URI. The supported RFC 6570 subset includes named and reserved
path variables across bounded separated expressions, prefix modifiers, and one
query expression. An unsupported or ambiguous template is rejected during
registration.

A static and a matching template may coexist. Registered static URIs and
incoming `resources/read` URIs are normalized per RFC 3986 section 6.2.2
(decoding percent-encoded unreserved characters, uppercasing remaining
percent-encoding hex digits, lowercasing the scheme, and refusing malformed
percent-encoding) before static lookup and template matching. Exact static
lookup wins in both default mode and `:selected_definition` mode: when a
registered static resource matches the normalized URI and the caller is denied
access to it, that static resource still shadows any matching template instead
of falling through. The same holds when a template would resolve the request to
the same variables as the static resource's own URI, for example `a%40b` for
`a@b`, `x%2Fy` for `x/y` under `{+path}`, or reordered query parameters. The
first matching template in deterministic identity order
handles URIs with no static match. A template handler receives the original URI
and its decoded `params`.
Keep completion registrations tied to an explicit prompt or resource-template
reference so only the intended completion handler can run.

## 4. Migrate schemas without implicit coercion

Tool input schemas and optional output schemas use the package's bounded local
JSON Schema 2020-12/draft-07 validation. Remote references are never fetched.
Validate representative schemas during the migration rather than waiting for
the first client request:

```elixir
:ok = AttestoMCP.Server.Schema.validate_schema(tool_schema)
```

JSON Schema `default` is an annotation. `Schema.validate/2` and normal server
dispatch validate the original value and never insert defaults. If a handler
explicitly wants defaults on optional direct properties, it may call:

```elixir
{:ok, arguments} =
  AttestoMCP.Server.Schema.apply_property_defaults(arguments, tool_schema)
```

The helper applies at most 500 defaults, preserves every present value, and
validates the completed object. It follows only literal `properties`, recursing
into existing objects or an object supplied by an explicit property default.
It does not infer values through references, combinators, conditionals, array
items, or pattern properties. Because the registered input schema is validated
before the handler runs, a missing required property still fails before the
handler can apply a default.

## 5. Translate authorization explicitly

Keep the layers distinct:

1. The HTTP boundary authenticates the token and sender constraint before
   reading the request body.
2. The effective transport `scope_map` or secure method default authorizes the
   MCP operation.
3. An opt-in HTTP `scope_policy` filters visible definitions or authorizes the
   selected tool/resource through the prepared Attesto boundary.
4. The definition's local scope clauses are checked.
5. Its `authorize` callback runs once after a scope clause succeeds.
6. Only then may the handler run or multi-round retry state be consumed.

Use `required_scopes` for the primary all-of clause. When a broader grant or a
different combination should also permit the definition, use bounded
alternatives:

```elixir
required_scopes: ["documents.read"],
alternative_scope_sets: [
  ["documents.admin"],
  ["workspace.read", "documents.execute"]
]
```

Any one complete clause permits access; partial clauses do not. Alternatives
require a non-empty primary clause. At most seven alternatives, 128 total
scope memberships, 8,192 aggregate scope bytes, and 256 bytes per scope are
accepted. The catalog, direct lookups, templates, subscriptions, and both
protocol eras agree on these clauses. Keep RFC 9728 `scopes_supported`
explicitly aligned with grants the authorization server issues; alternatives
do not rewrite the metadata document.

Use `authorize` for a host business rule that needs the authenticated context,
not to reproduce token verification or scope algebra. A literal `true` permits
the definition. Any other return, raise, throw, or exit denies it. Denied
definitions are omitted from catalogs and direct lookups return the same
neutral result as an unknown identity.

## 6. Preserve authenticate-before-body ordering

Mount the protected MCP Plug outside browser-session and CSRF pipelines. If a
Phoenix endpoint runs `Plug.Parsers` before routing, that parser would otherwise
consume the request body before MCP authentication. The installer can add a
decoded path-prefix `AttestoMCP.Server.PhoenixParser` bypass only when it can
prove a direct standard parser declaration. It refuses custom or ambiguous
parser setups without editing them.

For a manual integration, bypass the configured decoded MCP path prefix, its
route-equivalent trailing or repeated slashes, and every deeper child path
before any host parser, or enforce an equally strict authenticated body reader
yourself. This prefix-based bypass also covers ordinary routes below the
prefix, so do not overlap it with unrelated routes. The MCP Plug can then
reject unsupported child paths without first parsing their bodies. Keep every
upstream body limit at least as strict as the MCP Plug's `max_body_bytes`.

`max_json_bytes` is the server-wide JSON value, schema-instance, and output
budget. It defaults to 2,000,000 bytes and may be explicitly raised to at most
64,000,000 bytes; the minimum configurable value is 512 bytes so a bounded
protocol error still fits. `max_body_bytes` limits the HTTP body;
`max_message_bytes` limits JSON-RPC decoding and the complete stdio frame.
HTTP transport limits must be positive, the stdio frame limit must be at least
512 bytes, and none may exceed its supervised server's selected budget.
The nominal HTTP defaults remain 2,000,000 body bytes and 1,000,000 message
bytes; omitted values are automatically capped by a smaller selected JSON
budget. Explicit limits above that budget fail during initialization. When
opting into a larger payload, configure the server budget and the relevant
transport limits together. `Result.tool_from_context/2,3` inherits the budget
for the complete tool-result envelope. Individual `Content` constructors and
`Result.resource/1,2` still validate before or independently of that helper;
pass `max_json_bytes: selected_budget` when one of those values exceeds the
standalone default.

## 7. Choose one metadata owner

The protected-resource metadata endpoint is public; the MCP endpoint remains
protected. Normally the installer adds distinct metadata and MCP forwards. If
an existing AttestoPhoenix router already publishes exactly one matching
protected-resource metadata route, install with `--reuse-metadata-route`. The
installer preserves that route and adds only the MCP forward. Ambiguous,
dynamic, or mismatched routes are refused.

Configure `scopes_supported` on whichever component owns the metadata route.
For resolver-backed `:auth`, the callback may supply an absolute canonical
`:resource`/`:resource_audience` or `:base_url`/`:origin` after runtime
configuration loads. Its path and origin must agree exactly with the mount and
any static pin. The same resolved identifier is used for metadata and audience
verification. Resolver failures fail closed. Static pins remain supported;
`allow_dynamic_origin` is for explicitly local development only.

`base_url` and `origin` must be bare HTTP origins, such as
`https://mcp.example.com`, with no application path. Move the MCP path into the
Plug `:path` option. Version 0.12 rejects static path-bearing origin values
during Plug initialization and fails closed on resolver-returned values when a
request evaluates the resolver. Such values can make the advertised metadata
URL disagree with the route the host actually serves.

## 8. Plan session continuity separately from token continuity

OAuth tokens and MCP transport sessions have different lifecycles. This package
does not issue access or refresh tokens. A package upgrade does not inherently
require reauthentication: compatible existing tokens remain usable while the
issuer, client registration, canonical resource/audience, accepted scopes,
signing configuration, and revocation state remain compatible.

Modern `2026-07-28` requests are session-free. The earlier `2025-11-25` and
`2025-06-18` clients negotiate a server session. The default session store is
in-memory, so a server restart or deploy removes those sessions and clients
must initialize again. It does not invalidate their OAuth credentials.

When sessions for earlier revisions must survive a rolling deploy, use the
bundled PostgreSQL `AttestoMCP.Server.SessionStore.Ecto` adapter or implement
`AttestoMCP.Server.SessionStore`. Configure a stable `session_namespace` and
use the same durable backend on every eligible node. Enable
`session_clustered: true` only with that shared store, the same explicit
`session_namespace`, and the same explicit `cursor_secret` on every node. The
cursor secret must be at least 16 bytes; 32 bytes is recommended. The same
explicit secret is also required for a load-balanced multi-node deployment of
the session-free `2026-07-28` transport when cursors may cross nodes, even if
`session_clustered` is false. Cursors bind to final visible catalog content
rather than node-local mutation history, so different registration histories are
compatible when the visible content and pagination context agree. Deterministic
continuation assumes all nodes use the same OTP major. Mixed-major rolling
upgrades may invalidate in-flight cursors, so clients should restart pagination
across that boundary.
Streams are still node-local and reconnect after node loss; cross-node delivery
is asynchronous and does not promise replay or exactly-once delivery during a
partition.

## 9. Preserve neutral failures and canonical resource content

Do not expose arbitrary exception terms or upstream error bodies. Unexpected
handler failures become generic protocol errors. Use `Result.error/2` only for
bounded business text and a code that is safe for an untrusted client. A tool
receives an `isError` result; prompt and resource failures use a JSON-RPC
application error. Authentication and definition denials retain their neutral
responses so clients cannot distinguish a hidden definition from an unknown
one.

Each resource-content entry has a safe `uri` and exactly one of `text` or
canonical padded-Base64 `blob`; `mimeType` is optional. Prefer
`Content.resource_text/3` and `Content.resource_blob/3`, then wrap the entry in
`Result.resource/1,2` or `Content.embedded_resource/1,2` as appropriate. Keep
credentials, proofs, private diagnostics, and secrets out of content,
annotations, `_meta`, logs, and Telemetry.

Version 0.12 applies these content contracts strictly to handwritten handler
results. An embedded resource's `resource` member is one resource-content entry,
not a map containing a nested `contents` array. Do not include an explicit
`"blob" => nil` beside text or `"text" => nil` beside a blob. Omit optional
members instead of encoding them as null: when present, titles, descriptions,
and MIME types must be strings; `_meta` and `annotations` must be maps; `icons`
must be a valid list; and resource-link `size` must be a non-negative integer.
Replace affected handwritten values with `Content.embedded_resource/2`,
`Content.resource_text/3`, `Content.resource_blob/3`, or
`Content.resource_link/3` so invalid output is rejected at construction time.

## Rollout checklist

- Validate the complete registration batch before deployment.
- Exercise every handler with its primitive-specific input envelope.
- Test the primary and every alternative scope clause, plus partial-clause
  denial.
- Confirm `scopes_supported`, token audience, Plug path, and public origin use
  the same canonical resource.
- Verify authentication runs before every component that can read the MCP body.
- Decide whether sessions for earlier revisions may reset or require a durable store.
- Test one modern client flow and every earlier protocol revision kept enabled.
- Replace the catalog atomically, and verify removals, resource/template
  coalescing, and no list-changed notification for completion-only changes.
- Confirm client-visible failures and binary resource content use the public
  constructors.
