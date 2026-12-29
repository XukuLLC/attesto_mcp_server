# Changelog

## [3.22.0] - 2026-12-28

### Security

- The webhook `:authorize` callback gets `:jti`, the `jti` of the access token
  that created or last refreshed the subscription, and `:grant_id`, the value
  of the access-token claim named by the new `:event_webhooks` option
  `grant_id_claim`. Before, it got no token or grant identifier, so a host could
  not tell that the token or grant behind a subscription had been revoked and
  kept delivering until the subscription expired. Subscriptions that 3.21.x
  stored have neither field and still deliver; `:authorize` gets `nil` for both
  until the client refreshes them. See
  [Webhook delivery](docs/events.md#webhook-delivery).
- A delivery worker discards a handler run that started before a refresh
  replaced the subscription's identity, and asks `:authorize` again at once.
  Before, an answer about the previous identity (token, grant or scopes) held
  until the next `authorize_interval_ms`, and a refusal of it ended a
  subscription the client had just refreshed.

### Behavior change

- On 2026-07-28 HTTP requests that stream their response (a `progressToken`,
  `stream_tools` or `stream_all_tools`), an error that comes before the first
  progress message or keepalive gets the HTTP status it has without streaming.
  MCP 2026-07-28 requires `400 Bad Request` for a client capability that the
  request needs and did not declare (`-32021`, basic "Per-request protocol
  fields"), and a tool can raise that after it starts.
  - Before: the stream opened with `200` before the handler ran, so such an
    error arrived as an SSE message in a `200` response.
  - After: the response headers wait for the first message or keepalive
    (`stream_keepalive_ms`, 15 seconds by default). An error before either is
    a JSON response with the status a non-streamed request gets, for example
    `400` for `-32021` and `500` for `-32603`. A successful result, and
    anything after the first message, is unchanged.
    2025 revisions keep opening the stream at once.
- A `:scope_hierarchy` key in a wildcard grant form (`*` or `<resource>.*`)
  raises `ArgumentError` when `AttestoMCP.Server.Plug` initializes, or when an
  auth resolver returns it. Attesto 2.43.0 and later refuse such a key.
  - Before: the plug accepted it. On attesto 2.43 every scope check that used
    the hierarchy refused the request, with no error at startup; on earlier
    attesto releases the key granted its implied scopes in some checks and
    not in others.
  - After: the plug refuses the configuration. Replace the key with the
    concrete scope that grants the implied scopes.

### Changed

- Requires attesto `>= 2.44.0` (was `>= 2.41.0`) and attesto_mcp `>= 2.17.1`
  (was `>= 2.17.0`). See the [migration runbook](docs/migration.md).

## [3.21.1] - 2026-12-28

### Security

- The optional Mint dependency for webhook delivery now requires `>= 1.12.2`
  (was `>= 1.12.1`), and the lock moves to 1.12.2. Mint 1.12.1 and earlier
  spent CPU on every HTTP/1 body fragment and HTTP/2 response when a server
  sent an unbounded `content-length` value (EEF-CVE-2026-155482). Webhook
  endpoints are registered by clients.

### Fixed

- A tool with an `outputSchema` keeps the error result its handler returns.
  The server validated every result against `outputSchema`, so a tool error
  (`isError: true`) was replaced with "tool output failed outputSchema" and the
  tool's own message was lost. Only successful results are validated now (MCP
  2026-07-28 tools, clarified in the draft specification).
- On 2026-07-28 requests, `structuredContent` may be any JSON value its
  `outputSchema` accepts, such as an array. The server accepted only an object,
  so a tool whose `outputSchema` was not an object schema always failed.
  Results for 2025 revisions keep wrapping a non-object value in
  `{"value": ...}`.

## [3.21.0] - 2026-12-23

### Added

- Webhook delivery for [MCP Events](https://github.com/modelcontextprotocol/ext-events)
  (`events/subscribe` and `events/unsubscribe`). It is off until you set the
  `:event_webhooks` server option and add `:webhook` to an event type's
  `:delivery`. The event type's existing handler supplies the events. Deliveries
  are signed as described by Standard Webhooks, endpoints are verified before
  the first delivery, and callback URLs may only reach public addresses. It
  requires the optional `mint` dependency. See
  [Webhook delivery](docs/events.md#webhook-delivery).
- `AttestoMCP.Server.EventSubscriptionStore`, a behaviour with a PostgreSQL store
  that encrypts signing secrets and an in-memory store for one node.
- `mix attesto_mcp_server.gen.migration --event-subscriptions` generates the
  table for the PostgreSQL store. Without the option the task writes the same
  files as before.
- `scope_map` and `scope_policy` accept `events/subscribe` and
  `events/unsubscribe`, and `rate_limits` accepts `webhook_verifications`.
- `event_webhook/subscription`, `event_webhook/verification` and
  `event_webhook/delivery` telemetry events.
- Event handler requests have `:opening`, which is `true` on the run that opens a
  subscription. A host can use it to record subscriptions rather than runs.
- `[:attesto_mcp_server, :event, :invalid_result]` telemetry names the event that
  made the server refuse a handler's batch and why. Such an event holds its
  subscription at the same cursor until the handler stops returning it, and the
  client's `invalid_event_result` error did not say which event it was.
- `AttestoMCP.Server.Test.list_events/2` and `poll_event/4`.

### Changed

- Requires `attesto >= 2.41.0 and < 3.0.0` (was `>= 2.40.0`) and
  `attesto_mcp >= 2.17.0 and < 3.0.0` (was `>= 2.16.0`). Both halt a refusal
  rendered through a host `:send_error` hook that does not halt it itself.
- The installer accepts attesto_phoenix 6.x and requires
  `attesto_phoenix >= 5.6.1 and < 7.0.0` (was `>= 5.5.0 and < 6.0.0`). It keeps
  the upper bound of an existing requirement, so a host on `~> 5.0` stays on
  5.x. New installs resolve 6.x.

### Documentation

- The Events guide suggested an increasing table key as a cursor. With
  concurrent writers that loses events: a row can commit after one with a higher
  key that a reader has already passed. If you followed it, see
  [cursors from a database table](docs/events.md#cursors-from-a-database-table)
  for two safe patterns.
- `register_event/3` states the 256-byte limit on `:event_id`.
- How a handler answers a cursor it cannot use and returns an error the client
  can read, and how to raise Plug 1.21's body limits per parser.

## [3.20.0] - 2026-12-23

### Added

- Serve [MCP Events](https://github.com/modelcontextprotocol/ext-events) (beta
  extension `io.modelcontextprotocol/events`, revision `2026-07-28`) with poll
  and push delivery. Register an event type with
  `AttestoMCP.Server.API.register_event/3`; its one handler returns the events
  after a cursor and serves both modes. Nothing is advertised until an event type
  is registered. Webhook delivery is not supported.
- `AttestoMCP.Server.API.notify_event/2` wakes this node's open event streams.
  The `event_poll_ms` (default `5_000`) and `event_heartbeat_ms` (default
  `30_000`) options set the intervals.
- `AttestoMCP.Server.API.register_method/3` adds a request method for an MCP
  extension of your own. Each method declares its extension and at least one
  required scope, and HTTP callers without it get a step-up challenge.
- Event and extension-method registrations reject unknown definition keys, so a
  misspelled `required_scopes` cannot register an open definition.
- `scope_map` accepts `events/list`, `events/poll` and `events/stream`, and
  `scope_policy` accepts them too.

### Security

- A static resource the caller may not read now shadows a matching URI template
  for every spelling the template treats as the same resource. Before, only
  percent-encoded unreserved characters were covered. With a restricted static
  `app://files/a@b` and a looser template `app://files/{name}`, reading
  `app://files/a%40b` ran the template's handler with `name` set to `a@b`.
  `x%2Fy` for `x/y` under `{+path}`, a raw space for `%20`, and reordered query
  parameters did the same. Hosts were exposed when the template's handler did
  not check access to the object itself. Resource-updated notifications resolve
  their required scopes the same way.
- Requires `plug >= 1.21.0 and < 2.0.0` (was `>= 1.20.6`). Plug 1.21.0 fixes
  uploaded files being readable by other local users (CVE-2026-155471). It also
  lowers the default `Plug.Parsers` limits for the whole application; see the
  [migration notes](docs/migration.md).

### Behavior change

- Before, a request that spelled a static resource's URI differently could be
  answered by a matching URI template. After, the static resource answers: a
  caller who may read it gets its handler, and any other caller gets the
  unknown-resource error.

## [3.19.0] - 2026-12-16

### Added

- Add `tool_schema_errors_as_results: true` as an opt-in for tool input schema
  errors, with bounded feedback to help the caller correct the arguments.
  The default is unchanged.

### Security

- The test-only Postgrex requirement, the consumer example and the installer
  fixture now require `>= 0.23.1 and < 1.0.0` (was `>= 0.22.4`), and the lock
  moves to 0.23.1. Postgrex 0.23.0, which added
  SCRAM-SHA-256-PLUS, accepted `AuthenticationOk` from a server that had started
  that exchange and never sent its final message, so `channel_binding: :require`
  did not hold the server to proving it knew the password (CVE-2026-151446).
  Hex has retired 0.23.0. The published package does not depend on Postgrex; an
  application that uses the Ecto session store picks its own driver version
  and should leave 0.23.0.

### Behavior change

- Before, tool input schema failures always returned JSON-RPC `-32602`.
  After, a server with `tool_schema_errors_as_results: true` returns an
  `isError` tool result for schema-invalid object or omitted arguments, as
  described in the Tools Error Handling sections for
  [MCP 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/server/tools#error-handling)
  and [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/server/tools#error-handling).
  Omit the option or set it to `false` to keep the previous behavior.

- Before, the server could reject an operation or suppress a notification when
  a token granted a broader scope configured in `auth: [scope_hierarchy: ...]`.
  After, method checks, definition checks, legacy streams, and modern
  subscriptions honor those scope implications, as required by MCP 2026-07-28
  Authorization, [Step-Up Authorization Flow](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#step-up-authorization-flow).
  Omit `:scope_hierarchy` to use the default scope matching. Insufficient-scope
  challenges continue to list the operation's required scopes.

- Before, a handler could send form or URL elicitation whenever the client
  advertised the broad elicitation capability on MCP 2025-11-25 or 2026-07-28.
  After, requesting a mode the client did not declare returns the existing
  missing-capability error without sending that elicitation. A request with no
  mode defaults to form, and an empty elicitation capability authorizes form
  only.

- Before, initial HTTP authentication and stream reauthorization split verified
  access token scope claims on any ASCII whitespace. After, both use a single
  ASCII space as the delimiter, and a claim with any invalid scope token grants
  no scopes (RFC 6749 §3.3).

### Changed

- Requires `attesto >= 2.40.0 and < 3.0.0` (was `>= 2.39.0`).
- Requires `attesto_mcp >= 2.16.0 and < 3.0.0` (was `>= 2.15.0`).
- The installer requires `attesto_phoenix >= 5.5.0 and < 6.0.0` (was `>= 5.4.0`).
- Stream reauthorization reads the verified access token scope claim through
  `Attesto.ResourceContext.scopes/1` (RFC 9068 §2.2.3), so it uses the core
  library's strict scope parsing.

- Requires optional `mint >= 1.12.1 and < 2.0.0` (was `>= 1.12.0`). Mint 1.12.0
  raised a `MatchError` on every HTTPS connection that used the default trust
  store when the operating system's store held a certificate OTP cannot decode
  as a plain certificate, as the macOS System keychain can; 1.12.1 leaves such
  certificates out of the trust anchors.

### Fixed

- Enforce the client's negotiated elicitation modes on legacy streams and
  modern multi-round-trip requests. See Elicitation Capabilities in
  [MCP 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation#capabilities)
  and [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation#capabilities).

## [3.18.0] - 2026-12-14

MCP Apps can now load HTML after startup. This release also raises the
minimum versions of Plug and optional Mint. See the
[upgrade notes](docs/migration.md).

### Added

- MCP App `html:` accepts a callback as well as a static document in
  `register_app/4`, `app_registrations/3`, and `app_registrations!/3`. The
  server loads and validates the document on each authorized `resources/read`
  and supplies the same URI, media type, and `_meta.ui` as for static HTML.
  A missing asset can become available without restarting the server.
- `AttestoMCP.Server.API.app_only!/1` marks a tool registration for use by
  views on the same server connection. It preserves unrelated metadata and
  rejects conflicting UI entries without attaching a resource.
- `AttestoMCP.Server.API.apps_supported?/1` checks the current client's MCP
  Apps media type. `AttestoMCP.Server.Test.app_client/0` supplies test request
  options, and `read_app!/3` follows a tool's advertised link to its HTML and
  resource metadata.

### Security

- Requires `plug >= 1.20.6 and < 2.0.0` (was `>= 1.20.4`) for the Plug 1.20.5
  query, JSON and multipart parser limits (CVE-2026-130409, CVE-2026-135639).
- Requires optional `mint >= 1.12.0 and < 2.0.0` (was `>= 1.10.2`). Mint 1.12.0
  fixes EEF-CVE-2026-144982, where a trust store holding a server's own
  end-entity certificate let the holder of that certificate's key pass for any
  hostname, and five client resource-exhaustion advisories (EEF-CVE-2026-134902,
  -140329, -142018, -143856, -144881).

### Documentation

- `SECURITY.md` and the Bandit examples recommend Bandit `>= 1.16.0` and
  hpax `>= 1.1.1` (was Bandit `>= 1.14.1`). Bandit 1.16.0 accepts HTTP/1 headers up to
  32,768 bytes by default, which RFC 9449 DPoP proofs signed with ML-DSA keys
  need, and hpax 1.1.1 fixes EEF-CVE-2026-139970 and EEF-CVE-2026-144493 in
  HTTP/2 header compression.

## [3.17.0] - 2026-12-11

The installer requires `attesto_phoenix >= 5.4.0 and < 6.0.0`.

### Changed

- `mix attesto_mcp_server.install` requires `attesto_phoenix >= 5.4.0 and
  < 6.0.0` (before: `>= 4.24.0 and < 6.0.0`). attesto_phoenix 5.4.0 is built on
  attesto 2.39.0, the floor this server already declares, and carries the
  December 2026 PKCE, device-code and CIBA revocation, OpenID4VCI scope-filter,
  and Phoenix EEF-CVE-2026-121807 fixes. The installer narrows an overlapping
  host requirement such as `~> 5.0` to `>= 5.4.0 and < 6.0.0` and refuses one
  that allows only earlier versions, such as `~> 4.0`, before editing any file.
  The package itself still has no `attesto_phoenix` dependency.

### Documentation

- Updated version references left at 3.15.0 after the 3.16.0 release, and
  listed the current declared floors, including `jason`, `plug`, and
  `db_connection`, in the dependency inventory.

## [3.16.0] - 2026-12-10

Requires `attesto >= 2.39.0 and < 3.0.0` and `attesto_mcp >= 2.15.0 and < 3.0.0`.

### Security

- `AttestoMCP.Server.Session.from_record/1` scans persisted session-binding
  external-term bytes before calling `:erlang.binary_to_term/2` and rejects
  every fun, pid, port, reference, compressed term, and map with an atom
  `:__struct__` key. No struct is ever materialised from session-store bytes on
  any decode path, and no atoms are created from persisted data.
- Added an optional `:db_connection` dependency floor of `>= 2.10.3` so hosts
  using SQL session stores pull the CVE-2026-133555 hardening release.
- Jason requirement in `mix.exs` raised to `>= 1.4.1 and < 2.0.0` so the
  1,024-digit integer literal limit is part of the package dependency floor.
- Static resource URIs (at registration) and `resources/read` and resource
  notification URIs (before static lookup and URI template matching) are now
  normalized per RFC 3986 §6.2.2: percent-encoded unreserved characters are
  decoded, remaining percent-encoding hex digits are uppercased, the scheme is
  lowercased, and malformed percent-encoding is refused. Exact static matches
  now shadow matching URI templates in both default mode and
  `:selected_definition` mode even when the caller cannot access the static
  resource, preventing percent-encoded spellings or default-mode visibility
  filtering from falling through to a looser template handler.
- Bandit requirement in `mix.exs`, documentation, examples, and `SECURITY.md`
  raised to `>= 1.14.1 and < 2.0.0` so HTTP/2 hosts include the Bandit 1.14.1
  fix for per-frame HTTP/2 request body accumulation (GHSA-pxjf-g536-7r93).
- Recommended Erlang/OTP runtime floor and CI pins raised to OTP 27.3.4.21,
  28.5.0.10, and 29.2 for the December 2026 `public_key`, `ssl`, and `inet_drv`
  security releases (CVE-2026-129343, CVE-2026-130425, CVE-2026-123639,
  CVE-2026-128875, and CVE-2026-133565).

### Behavior change

- Struct-bearing session bindings are converted at the `Session` boundary into
  a struct-free canonical plain-data representation (`%{"$attesto_binding_v1" => ...}`)
  before persistence and on ownership comparison:
  - Before: `Session.to_record/1` encoded raw structs (including
    `AttestoMCP.Server.InteractionOwner` and custom principal structs) directly
    as Erlang external terms, and `Session.from_record/1` decoded those structs
    back into `session.principal` and `session.tenant`.
  - After: plain-data bindings (no atom `:__struct__` keys and not matching the
    canonical envelope) keep the exact wire bytes of 3.15.1. Any binding
    containing a struct (including HTTP `InteractionOwner` records and hosts
    whose loaded principal is a struct without a `principal_binding` callback)
    is encoded as struct-free plain data and compared through
    `Session.same_principal?/2` and `Session.same_tenant?/2`. Restored
    `%AttestoMCP.Server.Session{}` structs returned by `Session.from_record/1`
    and `Server.get_session/4` hold that struct-free canonical form in
    `session.principal` (and `session.tenant`) rather than the original struct;
    handlers continue to receive the original loaded struct in
    `context.principal` and `context.principal_binding`.
- Rolling deploys between 3.15.1 and this release preserve durable records in
  both directions without data loss:
  - Before: a node unable to decode a record's binding as valid ETF treated the
    record as structurally invalid and deleted it on lookup or update.
  - After: when a new node reads a 3.15.1 session record whose binding contains
    a raw struct (such as a 3.15.1 HTTP `InteractionOwner` record or a stdio
    struct principal), it returns neutral not-found (HTTP `404` so the client
    re-initializes per the MCP Streamable HTTP transport specification) and
    neither deletes nor rewrites the stored row; the row remains intact for
    3.15.1 peers and expires on its own TTL. Plain-data 3.15.1 records remain
    byte-compatible and continue working across nodes. When a 3.15.1 node reads
    a struct-bearing record written by a new node, it decodes the plain-data
    canonical map without error, returns not-found on the binding mismatch, and
    leaves the row intact without deleting or corrupting it.
- Registered Agent Skill URIs are now restricted to the `skill://` scheme with
  non-empty, non-dot root path segments, and supporting skill file paths (both
  in `register_skill/3` / `skill_registrations/2` and direct `:skill` manifest
  registrations) now refuse percent-encoded `.` or `/` (`%2e`, `%2f` in any
  case), backslashes, Windows drive letters, and Windows reserved device names
  (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`, with or without
  extensions). Before: skill URIs using other schemes (such as `file:///` or
  `https://`) and supporting paths containing `%2e`, `%2f`, drive letters, or
  Windows device names registered. After: non-`skill://` URIs return
  `{:error, :invalid_skill_uri}` and disallowed supporting paths return
  `{:error, :invalid_skill_file_path}` (or `{:error, {:invalid_definition, :resources}}`
  for direct manifest entries).
- MCP App CSP domain entries (`connectDomains`, `resourceDomains`,
  `frameDomains`, and `baseUriDomains`) are now validated as origins with scheme
  `https` or `wss`, a valid host (with an optional leading `*.` wildcard label
  only), and an optional port, per the MCP Apps extension CSP metadata
  specification. Before: any non-empty single-line string (such as `"*"`,
  `"data:"`, `"'unsafe-inline'"`, or semicolon-bearing directives) registered.
  After: invalid entries are refused at registration with
  `{:error, {:invalid_app_csp, field}}` from `register_app/4` and
  `app_registrations/3`, and with an `ArgumentError` naming the field from
  `app_registrations!/3`.
- Session-bound legacy `GET` SSE streams now close at the captured access
  token's `exp` claim (via `DeadlineLoop`) and on failed per-delivery token
  reauthorization, releasing their session stream slot. Before: a legacy `GET`
  stream stayed open, silent, and occupying a session stream slot after its
  captured token expired or was revoked. After: the stream terminates when the
  captured token expires or fails delivery reauthorization, matching the
  modern `subscriptions/listen` stream closing behavior.
- Session creation and resumption now refuse requests whose resolved principal
  binding is `nil` (for example, when a host `:verify` callback returns claims
  without `sub` and `client_id` alongside a host `:principal` callback
  returning `{:ok, nil}`). Before: `initialize` created a session bound to a
  `nil` principal and a second token through the same callbacks resumed that
  session; `AttestoMCP.Server.new_session/4` accepted `nil` principals and
  `AttestoMCP.Server.Session.same_principal?/2` matched `nil == nil`. After:
  HTTP session creation (`initialize`) and resumption (POST, GET, DELETE)
  return HTTP `403` `"forbidden"` matching other mount authorization failures,
  `Server.new_session/4` returns `{:error, :nil_principal}`, and
  `Session.same_principal?/2` returns `false` for `nil` principal bindings.
- `AttestoMCP.Server.JSONRPC.decode/2` and `recover_id/2` now refuse JSON-RPC
  messages containing duplicate object member names at any depth of the
  envelope or `params` (RFC 8259 §4). Before: the decoder kept the first value
  for a repeated member name. After: duplicate member names return the standard
  JSON-RPC `-32700` parse error (`Error.parse/0`), and `recover_id/2` returns
  `nil`.
- `AttestoMCP.Server.Schema` now bounds `$ref` and `$dynamicRef` expansion at
  both compile time and validation time. Before: an acyclic `$defs` doubling
  chain that stayed within the 500-node cap compiled, passed tool registration,
  and spent up to the 5-second validation timeout on every `tools/call`. After:
  schema compilation rejects schemas whose worst-case reference expansion
  exceeds 500 hops with `{:error, :schema_too_complex}` (refusing them at
  registration before caching), and each instance validation stops with
  `{:error, :ref_resolution_limit}` after 2,000 runtime `$ref`/`$dynamicRef`
  resolutions.

### Fixed

- The opt-in `:exception_reporter` callback is now invoked once per handler
  exception (with `source: :handler`) instead of reporting the same exception a
  second time with `source: :request` when the outer request worker catches the
  re-raised failure.
- `AttestoMCP.Server.Plug` now validates `Mcp-Session-Id` against the server's
  32-character unpadded base64url session ID format (24 random bytes, RFC 4648
  §5) before performing any session-store lookup on POST, GET, and DELETE.
  Malformed session IDs return the same `404` response as an unknown session
  without touching the configured `SessionStore`.
- `AttestoMCP.Server.Stdio` now compacts buffered one-byte reads into 1 KiB
  binary chunks while assembling a frame, keeping retained reader memory
  proportional to the input instead of holding one list cell and one heap
  binary per byte. Byte-cap enforcement and live-pipe newline delivery are
  unchanged.
- Anonymous 401 responses on mounts configured with
  `dpop_bound_access_tokens_required: true` and `:challenge_scopes` now retain
  the `scope` auth-param in the `WWW-Authenticate` header alongside
  `resource_metadata` and `algs`. Previously, `AttestoMCP.Server.Plug` matched
  `scope` only at the end of the upstream challenge string, so the trailing
  `algs` parameter caused `scope` to be dropped. Challenge parameter extraction
  now parses RFC 9110 §11.2 auth-params (including quoted strings and
  RFC 9110 §5.6.4 quoted-pair escapes) regardless of parameter order.

### Documentation

- Updated post-quantum runtime wording in `README.md`, `SECURITY.md`, and
  post-quantum test skip messages from OTP 29 to OTP 28.5 or later linked to
  OpenSSL 3.5 or later, and switched `test/plug_post_quantum_reauth_test.exs`
  to check `Attesto.MLDSA.supported_algorithms/0` instead of the OTP major
  version.

## [3.15.1] - 2026-12-05

### Fixed

- Track the development dependency lockfile so trusted publishing can verify
  the exact dependency graph from a clean tag checkout before compiling and
  staging the package. The 3.15.0 tag stopped at this check and was not
  published.

## [3.15.0] - 2026-12-05

Requires `attesto >= 2.37.0 and < 3.0.0` and
`attesto_mcp >= 2.14.0 and < 3.0.0`.

### Added

- Server `:auth` options pass through
  `dpop_bound_access_tokens_required: true`, allowing an entire MCP mount to
  refuse Bearer presentation, publish the requirement in protected-resource
  metadata, and return algorithm-bearing DPoP challenges for missing, invalid,
  and insufficient-scope credentials.
- CI verifies that the post-quantum test lane actually exercises ML-DSA on a
  capable OTP/OpenSSL runtime instead of silently reporting skipped coverage.

### Changed

- Agent Skill `SKILL.md` frontmatter is emitted as strict, deterministic YAML
  with hostile scalar, delimiter, Unicode, nesting, and key tests. The public
  registry limits remain 512 resources and 16 MiB per skill. Empty nested maps
  and lists are rejected because the reference StrictYAML parser forbids the
  flow tokens needed to preserve their types; they are never emitted as null.
  Structs, more than 32 nested containers, keys over 1,024 bytes, and YAML
  noncharacters are rejected before serialization. A pinned PyYAML CI check
  independently parses generated hostile-scalar frontmatter.
- MCP App visibility is enforced even when generic `_meta.ui.visibility`
  metadata has no `resourceUri`; app-only tools are neither listed nor callable
  for clients that do not negotiate MCP Apps. Malformed generic visibility
  values, including nil, empty, or non-list values, fail closed for every
  client even when a `resourceUri` is also present. Modern HTTP mirror-header
  selection now validates and applies the request capability map before
  resolving an app-only tool.
- Subscription and legacy-stream reauthorization use the effective prepared
  Attesto configuration and re-run dynamic `:auth` resolvers for each delivery,
  preserving per-mount post-quantum overrides and runtime rotation across
  long-lived delivery paths.
- Direct invalid Skill primitive registrations return a bounded validation
  error instead of terminating the server when frontmatter is a struct.
- Installer compatibility now covers the AttestoPhoenix 4.24 floor and 5.2
  line, while test certificates use P-256/SHA-256 instead of legacy
  SHA-1/secp160k1 fixtures.

## [3.14.2] - 2026-12-04

### Fixed

- Principal-policy events emitted by the automatic AttestoPhoenix adapter now
  inherit the authentication span's trusted `telemetry_metadata`. Both
  `auth/policy_failure` and `auth/principal_unavailable` can therefore be
  attributed to the correct mount without duplicating labels in router auth
  configuration. The scoped metadata is restored after authentication and
  cannot leak into later events handled by the same process.

## [3.14.1] - 2026-12-04

### Fixed

- `auth/refusal` and `auth/policy_failure` now retain the mount's trusted
  `telemetry_metadata`, allowing multi-mount hosts to attribute failures.
- Auth refusal client IDs use the shared Attesto sanitizer, rejecting C1 and
  Unicode bidirectional controls and documenting that structured metadata is
  not pre-escaped for textual log formats. This release requires
  `attesto >= 2.36.0 and < 3.0.0` directly.

## [3.14.0] - 2026-12-04

### Added

- `[:attesto_mcp_server, :auth, :refusal]` now includes bounded refusal
  diagnostics while preserving existing `category`, `transport`, HTTP `status`,
  and RFC 6750 challenge/response behavior. Mapped refusals attach `reason`
  from `:missing`, `:malformed`, `:expired`, `:audience_mismatch`,
  `:issuer_mismatch`, `:revoked`, `:signature_invalid`, or
  `:insufficient_scope`. Sanitized `client_id` and `token_age_seconds` are
  attached only when cryptographic signature verification succeeded and a later
  claim, revocation, or scope check failed. Token contents, secrets, arbitrary
  claims, raw exceptions, and stack traces are never emitted, and `client_id`
  and `token_age_seconds` are reserved against host `:telemetry_metadata`.

## [3.13.0] - 2026-12-04

### Added

- `AttestoMCP.Server.API.register_app/4`, `app_registrations/3`, and
  `app_registrations!/3` atomically register an MCP App tool and its static
  `ui://` HTML resource. The server advertises `io.modelcontextprotocol/ui`
  automatically, presents UI metadata only to clients that declare the MCP App
  media type, retains text fallback, and enforces app-only visibility for
  incapable clients. UI resources inherit the tool's authorization policy.
- `AttestoMCP.Server.API.register_skill/3`, `skill_registrations/2`, and
  `skill_registrations!/2` publish static Agent Skills with complete SHA-256
  manifests. MCP `2026-07-28` servers advertise
  `io.modelcontextprotocol/skills` and implement `skills/list` and
  `skills/get`; files remain standard resources. The fixed 512-resource and
  16 MiB per-skill limits are enforced. The optional directory-read method is
  not advertised.
- `AttestoMCP.Server.Test.list_skills/2` and `get_skill/3` exercise the Skills
  methods through the normal dispatch path.

### Behavior change

- Registered `_meta.ui` tool metadata now participates in automatic MCP Apps
  negotiation even when it was added through the generic registration API.
  Clients that do not declare `text/html;profile=mcp-app` receive the ordinary
  tool descriptor without UI metadata; app-only tools are omitted and cannot
  be called by those clients.

## [3.12.1] - 2026-12-01

### Behavior change

A session-bound `initialize` that requests a protocol revision the server does
not enable is answered with the newest enabled session-bound revision, instead
of HTTP 400 with JSON-RPC `-32022 Unsupported protocol version`. The
[MCP lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#version-negotiation)
requires a supported counteroffer and recommends the latest. Microsoft Copilot
Studio, which requests `2024-11-05` over Streamable HTTP, could not connect
before. The session is bound to the negotiated revision over HTTP and stdio, so
later requests without `Mcp-Protocol-Version` keep working.

An `initialize` naming `2026-07-28`, a modern metadata envelope, and an
unsupported `Mcp-Protocol-Version` header are still rejected.

Thanks to [@oliver-kriska](https://github.com/oliver-kriska) for the
contribution in [#7](https://github.com/XukuLLC/attesto_mcp_server/pull/7).

### Fixed

- JSV 0.28.2 retains each schema pattern beside a compiled regular expression
  whose source includes engine-only ASCII-class prefixes. Pattern budgeting
  now measures the original schema expression, preserving the 256-byte limit
  without rejecting a valid expression at the boundary. The bare compiled
  representation from JSV 0.28.0 and 0.28.1 remains supported.

## [3.12.0] - 2026-11-19

Requires `attesto_mcp >= 2.12.1 and < 3.0.0` (was `>= 2.12.0 and < 3.0.0`).
AttestoMCP 2.12.1 makes the same change to `AttestoMCP.Plug.ProtectResource`.
Version 3.12.0 also requires `jsv ~> 0.28.0` (was `~> 0.26.2`) and
`idna ~> 8.0` (EEF-CVE-2026-117678). The installer requires
`attesto_phoenix >= 4.24.0 and < 5.0.0`.

### Behavior change

Built-in 401 challenges omit `scope` by default. The first line shows the
3.11.0 anonymous challenge, and the second shows the 3.12.0 challenge.

```http
WWW-Authenticate: Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:tools"
WWW-Authenticate: Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp"
```

Clients that requested exactly the challenge's scope got narrower grants in
3.11.0. When a server filters listings by scope, those clients cannot see
hidden tools and receive no `403 insufficient_scope` for them to trigger
step-up authorization. Clients now fall back to `scopes_supported` from
Protected Resource Metadata under the MCP scope selection strategy.
[MCP 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-selection-strategy)
and [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#scope-selection-strategy).

Set `auth: [challenge_scopes: &AttestoMCP.Server.Plug.method_challenge_scopes/1]`
to restore the 3.11.0 scope hint.

`AttestoMCP.Server.Schema.validate/3` reports the specific `false` subschema
message at the rejected property or item in normalized errors. The enclosing
keyword reports that its subschema failed. Draft-07 tuple item errors include
the item index in `schemaLocation`. Multiple failures inside `allOf` can now
return the instance validation reason, including `{:additional_properties, keys}`
and `{:unevaluated_properties, keys}`.

### Security

idna 8 checks the 63-octet DNS label limit before decoding Punycode, avoiding
super-linear CPU use reachable through the `hostname` tool argument format.
[EEF-CVE-2026-117678](https://osv.dev/vulnerability/EEF-CVE-2026-117678).

### Fixed

- 3.11.0 replaced a host's `auth: [challenge_scopes: …]` with the server's
  method callback. 3.12.0 honors the host's setting, including `[]`.

### Added

- `AttestoMCP.Server.Plug.method_challenge_scopes/1`.

## [3.11.0] - 2026-11-17

Requires `attesto_mcp >= 2.12.0 and < 3.0.0` (was `>= 2.11.0 and < 3.0.0`),
which requires `attesto >= 2.29.0 and < 3.0.0`.

### Added

- Sampling supports tool calls and parallel tool results in MCP `2025-11-25`
  and `2026-07-28`.
- `AttestoMCP.Server.API.client_extension/2` reads a client's declared
  extension settings from the handler context, including MCP Apps media
  types. `docs/usage.md` shows the server side of an MCP App.
- `AttestoMCP.Server.Plug` advertises configured operation scopes in built-in
  401 challenges (MCP 2025-11-25 and 2026-07-28 authorization, scope
  selection). Methods under `:scope_policy` carry no `scope`, so an
  unauthenticated request cannot learn which tools or resources exist.
  Not flagged at release: this changed what clients request at
  authorization. 3.12.0 turns it off by default.
- `AttestoMCP.Server.Plug` accepts additional browser origins under
  `:allowed_origins` in `:auth`, checked with the same rule as
  `AttestoMCP.Plug.Authenticate`. A configured `:www_authenticate` hook
  also controls the anonymous 401 challenge.

### Breaking

- Sampling requests require `messages` and integer `maxTokens`. Invalid
  sampling fields and unbalanced tool-use histories are rejected. Clients
  must declare `sampling.tools` to receive requests with `tools` or `toolChoice`.
- Sampling messages and results reject top-level `resource` and
  `resource_link` blocks. MCP `2025-06-18` accepts only one text, image, or audio
  block. Explicit nulls in typed optional sampling fields are rejected. Each
  sampling result must fit the configured JSON budget as a whole.
- MCP `2026-07-28` dispatch rejects malformed client extension, sampling,
  elicitation, roots, and experimental capability declarations. MCP
  `2025-11-25` requires objects for declared `sampling.tools` and
  `sampling.context`. Legacy sessions ignore malformed `extensions` for
  `AttestoMCP.Server.API.client_extension/2`.
- Deploy the companion Attesto and AttestoMCP updates before building an
  updated server node. The server uses the shared
  `AttestoMCP.Plug.Authenticate.origin_allowed?/2` check.

## [3.10.1] - 2026-11-17

### Security

- Requires `plug >= 1.20.4 and < 2.0.0`. Plug 1.13.0 through 1.20.3 do
  not count multipart part delimiters, header separators or line endings
  against `Plug.Parsers`' `:length` limit, and hold parts without a
  `content-disposition` header in memory until the body has been read, so a
  request under the limit can take far more memory (CVE-2026-120287,
  GHSA-qj4r-jh2r-rw3f). No earlier Plug line has a fixed release. A host's
  endpoint runs that parser for any request with a multipart body, before a
  route is chosen.

## [3.10.0] - 2026-11-16

Requires `attesto_mcp >= 2.11.0 and < 3.0.0` (was `>= 2.10.0 and < 3.0.0`),
which requires `attesto >= 2.28.0 and < 3.0.0`.

- The installer now adds attesto_phoenix >= 4.23.0 (was >= 4.22.0).

### Breaking

- `AttestoMCP.Server.Phoenix.protected_resource_options/1` and `/2`: a
  `DBConnection.ConnectionError`, or a `Postgrex.Error` with a connection or
  shutdown SQLSTATE (`08…`, `57P01`, `57P02`, `57P03`), raised by the
  revocation check or by the host's `load_principal`, is answered 503
  `temporarily_unavailable` instead of 401 `invalid_token`, so a client keeps
  a valid token through a database outage. A host's `load_principal` can
  return `{:error, {:temporarily_unavailable, reason}}` for the same answer.
  Every other exception still gets 401.
- `[:attesto_mcp_server, :auth, :policy_failure]` metadata gains `:exception`,
  the exception's module, for a rescued exception; never its message. The
  outage cases emit `[:attesto_mcp_server, :auth, :principal_unavailable]`
  instead, and `[:attesto_mcp_server, :auth, :authenticate, :stop]` carries the
  outcome `:principal_unavailable`.
- `AttestoMCP.Server.Plug` passes a 503 from the authentication plug through
  as 503 `temporarily_unavailable`, with no challenge. It turned that answer
  into 401, for verifier outages as well.

No migration is needed. During a rolling deploy a node on 3.9 answers these
cases 401 and a node on 3.10 answers 503; both deny access.

## [3.9.0] - 2026-11-15

Requires `attesto_mcp >= 2.10.0 and < 3.0.0` (was `>= 2.9.0 and < 3.0.0`),
which requires `attesto >= 2.26.0 and < 3.0.0`.

- The installer now adds attesto_phoenix >= 4.22.0 (was >= 4.18.0).
- The optional `ecto` dependency requires `>= 3.14.3 and < 4.0.0` (was
  `~> 3.10`). Ecto 3.4.0 through 3.14.2 grow the query cache without bound
  from interpolated JSON paths and splice lists (CVE-2026-118391).

### Breaking

- With AttestoPhoenix 4.22, which this release requires, a protocol request
  with a form or JSON body is refused unless
  `AttestoPhoenix.DuplicateParameterGuard.read_body/2` read it. A host
  installed by an earlier release has no body reader on its
  `AttestoMCP.Server.PhoenixParser` plug. Rerun `mix attesto_mcp_server.install`,
  which adds it, or add
  `body_reader: {AttestoPhoenix.DuplicateParameterGuard, :read_body, []}` to
  that plug by hand. The installer does not change an endpoint that has a
  body reader of its own.

### Changed

- The installer sets the body reader on the endpoint parser it writes, and on
  an existing `AttestoMCP.Server.PhoenixParser` plug when it is rerun. MCP
  request bodies are still left unread until the request is authenticated.
  The setup guide shows the parser.
- With Attesto 2.26, a host that supervises `Attesto.DPoP.ReplayCache` starts
  it as `{Attesto.DPoP.ReplayCache, single_node?: true}`, and a deployment
  with more than one node sets a shared `:replay_check` on every node. The
  installer starts no replay cache.

## [3.8.0] - 2026-11-15

Requires `attesto_mcp >= 2.9.0 and < 3.0.0` (was `>= 2.8.0 and < 3.0.0`),
which requires `attesto >= 2.22.0 and < 3.0.0`.

- The installer now adds attesto_phoenix >= 4.18.0 (was >= 4.17.0).

### Breaking

- A mount whose resource audience comes from an `http` origin on a host that
  is not loopback is refused, including one admitted through
  `:allow_dynamic_origin` and `:allowed_hosts`. Before, an allowed host over
  plain HTTP was served. Use HTTPS for a host that is not loopback. The rule
  comes from attesto 2.22.0 through attesto_mcp 2.9.0.

## [3.7.0] - 2026-11-15

Requires `attesto_mcp >= 2.8.0 and < 3.0.0` (was `>= 2.7.0 and < 3.0.0`),
which requires `attesto >= 2.21.0 and < 3.0.0`.

- The installer now adds attesto_phoenix >= 4.17.0 (was >= 4.16.0). 4.17.0 is
  the first attesto_phoenix release on attesto 2.21.0, which attesto_mcp 2.8.0
  requires.

### Changed

- attesto_mcp 2.8.0 raises at boot when `offline_access` is a required scope
  or is listed in `scopes_supported` (MCP 2026-07-28). A server configured
  that way has to drop it.
- The listen deadline loop, the binding digest, the Ecto store checks and the
  text limits each have one definition. Protocol behaviour is unchanged.

### Documentation

- `CONFORMANCE.md`, `docs/conformance.md` and the README record this release's
  results from the official MCP conformance runner: 37 of 37 scored scenarios
  on `2026-07-28` and 30 of 30 on `2025-11-25`.

## [3.6.0] - 2026-11-14

Requires `attesto_mcp >= 2.7.0 and < 3.0.0` (was `>= 2.6.0 and < 3.0.0`),
which requires `attesto >= 2.20.0 and < 3.0.0`.

- The installer now adds attesto_phoenix >= 4.16.0 (was >= 4.15.1). Earlier
  4.x releases derive the DPoP target URI from the request `Host` at protected
  resources and lack the revocation and pairwise fixes in 4.16.0.

### Security

- Re-run each legacy GET SSE stream's stored authorizer when selecting a legacy
  GET SSE stream before sending server-initiated requests (elicitation,
  sampling, roots), skipping streams whose token was revoked or expired instead
  of routing server requests to them.
- Expand `display_text_policy: :reject` to cover `completion.values`, `enumNames`,
  sampling `systemPrompt`, `uri`/`uriTemplate`/`mimeType`, error `data`, and
  logging notifications (`logger` and `data`, including runtime `notify/1` checks)
  while preserving opaque binary media `"data"` alongside `"mimeType"`.
- Reject undeclared keys on `"form"` `"accept"` elicitation responses (outside
  `requestedSchema.properties`), and reject disallowed schema combinators/keys
  (`$ref`, `$defs`, `definitions`, `patternProperties`, `allOf`, non-enum `anyOf`,
  non-string/untitled `oneOf`, object-valued `additionalProperties`) on
  elicitation `requestedSchema`.

### Fixed

- Pass `context.session_binding` instead of a bare principal identifier when
  looking up or attaching legacy stdio sessions.
- Parse HTTP `Authorization` headers with `Attesto.Plug.Authenticate.parse_authorization/1`
  so empty/non-space scheme tokens or whitespace are handled consistently.
- Delegate `Registry` URI safety validation to `Output.safe_uri?/1`, rejecting
  mixed-case loopback hosts such as `LOCALHOST` and terminal controls across
  definition and subscription URIs.
- Delegate refusal classification, URI origin/issuer checks, IPv6-mapped IPv4
  unmapping, URL control checks, and `WWW-Authenticate` formatting to `Attesto`
  and `AttestoMCP`.

## [3.5.0] - 2026-11-13

Requires attesto_mcp >= 2.6.0 (was >= 2.5.0).

- The installer now adds attesto_phoenix >= 4.15.1 (was >= 3.0.0), retaining
  the < 5.0.0 ceiling.

## [3.4.1] - 2026-11-12

### Documentation

- State that the 3.4.0 `max_definition_bytes` (1,000,000) and
  `max_catalog_bytes` (8,000,000) limits count data a definition's `handler`,
  `authorize` and `cache` functions hold: every variable an anonymous function
  captures, and MFA arguments. A tool whose `fn` captures a large value, such
  as a loaded file or lookup table, fails to register with
  `{:error, :definition_too_large}` even when its name, description and
  schemas are small. Use a named function (`&MyApp.Tools.handle/2`) and load
  the data at call time from a module attribute, `:persistent_term`, ETS or a
  process, or raise `max_definition_bytes`. The registry keeps each definition,
  captured data included, and sends it to the request process on every
  lookup. Documented in `register_tool/3` and the usage guide's Registration
  section.

## [3.4.0] - 2026-11-12

Requires attesto_mcp >= 2.5.0 (was >= 2.4.0), whose authentication plugs refuse
to start without an explicit token audience policy.

### Breaking changes

- Validate catalog descriptions, titles, prompt argument text, schema annotations,
  and server name, version, and instructions at registration or startup. Reject
  invalid UTF-8 and text over its field limit. Optional descriptions and titles
  accept absent, nil, and empty values. Each complete stored definition,
  including variables its anonymous callbacks capture and MFA arguments,
  defaults to at most 1,000,000 bytes and the catalog to 8,000,000 bytes; the existing
  1,000-definition and wire limits still apply. The new `max_definition_bytes`
  and `max_catalog_bytes` options can set explicit finite budgets. This supports
  MCP 2026-07-28 Tools, Security Considerations item 1, and Prompts,
  Implementation Considerations item 1 and Security; those sections do not
  prescribe these byte limits.
- Validate accepted form answers against the requested schema on both legacy
  protocol revisions, using the same validator as modern retries. Invalid
  outbound forms are refused before sending them. Decline and cancel retain
  their meaning (MCP 2026-07-28 Elicitation, Response Actions items 1–3 and Form
  Mode Security item 3).
- Require HTTPS elicitation URLs without userinfo, fragments, or control
  characters. `elicitation_allow_loopback_http: true` permits HTTP only for
  literal `localhost`, `127.0.0.1`, and `::1` development hosts. URLs must not
  contain secrets or grant pre-authenticated access (MCP 2026-07-28 Elicitation,
  Safe URL Handling items 1, 2, and 4).
- Bind continuation tokens, URL approvals, and HTTP legacy session interactions
  to issuer, subject, OAuth client, tenant, and the custom principal binding.
  Browser completions must supply a matching `InteractionOwner` reconstructed
  from verified identity. Bare bindings match only approvals created without
  additional identity fields. Existing continuation tokens, approval records,
  and HTTP legacy sessions fail closed after upgrading; start fresh interactions.
  No database column changes are needed (MCP 2026-07-28 Elicitation, Security
  Considerations item 1 and Identifying the User).
- End a modern subscription when its stored authorization callback refuses a
  delivery or its recomputed principal binding differs from the owner. A
  refreshed principal that maps to the same binding may continue. Per-event
  publication policy can still suppress an event without ending the subscription
  (MCP 2026-07-28 Tools, Security Considerations item 1).

### Changed

- Add `display_text_policy: :reject` to refuse terminal controls in static and
  dynamic display text, including text results, resources, prompts, instructions,
  and explicit public errors. It rejects C0, DEL, and C1, including ESC and the
  OSC/CSI introducers; tab and LF remain permitted in multiline text. The default
  is `:off`. Binary/base64 media and structured application data are untouched
  (MCP 2026-07-28 Tools, Security Considerations item 1).
- Give the stdio reader one frame of credit, including oversized-frame notices.
  It waits until dispatch admission or rejection and any immediate write finish
  before reading again. Pending dispatcher workers are bounded by `max_queue`;
  excess requests receive `concurrency_limit` and excess ordinary notifications
  are dropped. Responses and cancellation notifications still pass through.
  Newline framing is unchanged (MCP 2026-07-28 stdio, Receiving Messages items
  1–3; the credit window is a library policy).
- Validate resource registration keys as bounded UTF-8 text. Host aliases may
  still differ from the separately validated wire URI.

### Added

- `AttestoMCP.Server.Plug.verify_auth!/1` checks a Plug configuration once at
  application start, including an `auth:` resolver, which is otherwise only
  called per request. Called from `start/2` with the router's options, it
  refuses to boot when the resolver returns no pinned resource or no token
  audience policy, instead of the MCP route failing on its first request.

## [3.3.0] - 2026-11-11

Requires attesto_mcp >= 2.4.0 (was >= 1.3.0), which requires attesto >=
2.13.0.

### Removed

- Support for `attesto_phoenix` 2.x. `attesto_phoenix` 2.x requires attesto
  1.x, which the new attesto_mcp floor excludes, so the two can no longer be
  installed together. `mix attesto_mcp_server.install` now accepts a direct
  `attesto_phoenix` requirement that overlaps `>= 3.0.0 and < 5.0.0` (was
  `>= 2.14.1 and < 5.0.0`) and refuses one that does not. A host on
  `attesto_phoenix` 2.x upgrades `attesto_phoenix` first, or stays on
  attesto_mcp_server 3.2.1.

### Changed

- Protected-resource metadata publishes `dpop_signing_alg_values_supported`
  only when the mount's `auth:` options can accept a DPoP request: a
  `:replay_check`, or `dpop_replay_unprotected_acknowledged?: true`. A mount
  with neither refuses every DPoP request, and until now its metadata
  advertised DPoP anyway (RFC 9728 §2).

  **Behaviour change.** A mount without a replay check stops publishing the
  member. A client that chose DPoP from that metadata was already refused at
  the resource with `replay_check_unconfigured`.

## [3.2.1] - 2026-11-09

### Documentation

- The usage guide's new "DPoP target URI" section states how the DPoP `htu`
  a proof must sign is derived on each `auth:` path and how to pin it. This
  matters only when DPoP is enabled and the server answers more than one
  `Host`; an `htu` that follows the request `Host` then lets the server accept
  a proof made for another server (RFC 9449 §4.3). On the static `auth: [config: ...]`
  path, `attesto_mcp` 2.3.0 and later pin the `htu` to the mount's
  `base_url`/`origin` with no configuration change here. On the AttestoPhoenix
  path, `AttestoMCP.Server.Phoenix.protected_resource_options/1,2` returns
  AttestoPhoenix's `:htu` callback, which takes precedence over the mount's
  `base_url`; set `resource_origin:` to the mount's public origin in the
  AttestoPhoenix configuration (`attesto_phoenix` 4.6.0 and later), or
  its `htu:` callback with earlier releases. No code in this package changed,
  and the dependency ranges are unchanged.

## [3.2.0] - 2026-11-09

### Security

- A legacy SSE connection that acknowledged an event after its stream had
  closed (the session was deleted, or the stream was closed for backpressure
  while the client was not reading) left a `nil` entry in the server's stream
  table. The next stream open, stream close or monitored process exit on the
  same server raised `BadMapError` and stopped the `AttestoMCP.Server`
  process, ending every session and stream it served. A late acknowledgement
  is now ignored. The `subscriptions/listen` registry ignores late
  acknowledgements in the same way.
- For `resources/read`, the `Mcp-Name` header was compared against
  `params.name` when the body carried one and against `params.uri` only
  otherwise, while the read itself uses `params.uri`. A request with
  `Mcp-Name: urn:public`, `params.name: "urn:public"` and
  `params.uri: "urn:secret"` was accepted and returned `urn:secret`, so an
  intermediary that routes or authorizes on the header saw a different
  resource from the one read. `Mcp-Name` is now compared against
  `params.uri` for `resources/read` and against `params.name` for
  `tools/call` and `prompts/get`, as the usage guide documents; a mismatch
  returns HTTP 400 with `body_header_mismatch`.
- The `traceparent` pattern used `^...$`, which also matches a value ending
  in a newline, and `tracestate` and `baggage` were checked only for type
  and length. A request could pass `"tracestate": "a=b\r\nX-Injected: 1"`
  and a `traceparent` with a trailing `\n` through to
  `context.trace_context`, which hosts forward as outbound header values.
  `traceparent` is now matched against the whole value, and `tracestate`
  and `baggage` must consist of visible ASCII, space and tab. Other values
  return `-32602` with reason `invalid_traceparent` or
  `invalid_trace_context`.
- The per-principal `calls`, `completion` and `subscriptions` buckets were
  keyed on the full client address, so one token sent from `2001:db8::1`,
  `2001:db8::2` and so on got a fresh bucket per address. A client holding an
  IPv6 prefix could exceed its limit by any factor and fill the shared
  10,000-bucket table, evicting other callers' buckets. Every address-keyed
  bucket now groups IPv6 addresses by the new `rate_limit_ipv6_prefix`
  server option (1 to 128, default `64`), as the authentication-failure
  buckets already did at a fixed `/64`. IPv4 keying is unchanged.
  IPv4-mapped IPv6 addresses (`::ffff:a.b.c.d`), which dual-stack listeners
  report for IPv4 peers, are now keyed on the IPv4 address; before, the
  fixed `/64` grouping put every such peer into one shared
  authentication-failure bucket.
- A request with no credential at all counted against the per-address
  `auth_failures` bucket, which is checked before any token is verified.
  MCP clients send such a request to discover the authorization server, so
  about two of them per second from a shared NAT, IPv6 `/64` or proxy
  address (with the default 120 per 60 seconds) kept every valid token from
  that address at HTTP 429. A request without an `Authorization` or `DPoP`
  header, body token or host `credential_from_conn` extractor now receives
  the `401` challenge without consuming `auth_failures`. Presented
  credentials that fail are still counted, and an exhausted bucket still
  refuses every request from that address.
- The `capabilities` object in a session-bound `initialize` was bounded only
  by `max_json_bytes` (2,000,000 bytes by default) and by the 1,000,000-byte
  session record limit. It is stored in the session record, which the shared
  server and session-store processes decode, validate and re-encode on every
  request for that session, so one session with about 0.9 MB of
  capabilities cost about two million reductions per `ping` in the server
  process and delayed every other session. Negotiated capabilities are now
  limited to 16,384 bytes of encoded JSON (or `max_json_bytes`, when lower);
  a larger object returns `-32602` with reason `invalid_initialize_params`
  and leaves the session unnegotiated.
- Session-bound `resources/subscribe` allowed 128 URIs of up to 4,096 bytes
  each, all stored in the session record. A session holding 128 maximal
  URIs cost the server process the same two million reductions per request
  as the oversized capabilities above. The URIs a session subscribes to are
  now also limited to 32,768 bytes in total; a subscription beyond that
  returns `-32602` with reason `resource_subscription_limit`, as the count
  limit already did. Existing session records are loaded unchanged.

## [3.1.2] - 2026-11-05

- Hosts should update to Attesto 2.11.0 or later. Earlier Attesto releases
  could accept a `"cnf": null` access token as an unbound bearer token under the
  Jason or Poison JOSE backend. The supported dependency ranges are unchanged so
  that hosts on Attesto 1.x and AttestoPhoenix 2.x keep resolving.
- With Attesto 2.11.0, claims passed to host callbacks carry JSON `null` as
  `nil` whichever JSON backend JOSE uses. Under JOSE's builtin OTP backend they
  previously carried `:null`.

## [3.1.1] - 2026-11-04

- `subscription_timeout` now bounds the lifetime of a `subscriptions/listen`
  stream, counted from when the listen request is dispatched, on HTTP and
  stdio. Before, every keepalive and every notification restarted it, so an
  HTTP listen stream with keepalives (every 15 seconds by default) never
  reached it and stayed open until the client or a proxy cut the connection,
  and a stdio listen receiving notifications more often than the timeout
  never ended either. At the deadline the server closes the subscription and
  sends the listen request's final response, as the timeout path already
  did; a client that wants further notifications opens a new listen. With
  the 300000 ms default, listen streams now end after five minutes. The
  deadline is enforced once dispatch returns, so a dispatch that itself runs
  longer (bounded by `request_timeout`) delays the end by that much. When a
  proxy or hosting platform caps request duration, set
  `subscription_timeout` below that cap, with room for the time the request
  spends before and during dispatch. The option is now described in the usage guide and the
  Plug documentation.
- On HTTP, a listen whose client disconnects, or whose dispatch fails after
  its subscription opened (a request timeout, for example), no longer leaves
  the subscription registered or its queued messages in the connection
  process, which may go on to serve further requests.

## [3.1.0] - 2026-10-31

- A `{module, function, extra_args}` host callback with a non-empty
  `extra_args` list is refused at startup until the host confirms the 3.0
  argument order with
  `config :attesto_mcp_server, host_callback_order: :call_args_first`. A
  tool registration with such an `authorize` callback returns
  `{:error, {:callback_order_unconfirmed, :authorize}}` instead. In 3.0.0 a
  callback left in the 2.x order started normally and received its arguments
  swapped, and one with a catch-all clause silently stopped working. The
  error names the function and its argument counts, never the argument
  values. Functions, `{module, function}` pairs, and empty `extra_args` lists
  need no confirmation.
- The README has an "Upgrading to 3.0" checklist, including a test for each
  migrated callback that asserts on its output.

## [3.0.0] - 2026-10-31

- **Breaking:** a `{module, function, extra_args}` host callback now receives
  the per-call arguments first and `extra_args` after them
  (`apply(module, function, call_args ++ extra_args)`), the order attesto,
  attesto_phoenix, attesto_mcp, and this package's tool handlers already use.
  Releases before 3.0 passed `extra_args` first. This affects three-tuple
  values for the plug's `:client_ip`, `:principal_binding`, `:authorize`, and
  `:context_builder`; a tool's `authorize`; the server's
  `:instructions_provider`, `:tool_presentation`, `:handler_task_init`, and
  `:exception_reporter`; the `:cache_policy` `resolver`; and the
  `AttestoMCP.Server.Phoenix` `:principal` builder. Functions and
  `{module, function}` pairs are unchanged, and so is the zero-argument
  `:auth` resolver the installer generates.

  To upgrade, move the extra parameters of each such callback to the end. For
  example, `client_ip: {MyApp.Net, :client_ip, [:trusted]}` now calls
  `MyApp.Net.client_ip(conn, :trusted)` where it called
  `MyApp.Net.client_ip(:trusted, conn)`. Arity is unchanged, so 3.0.0 starts
  with a callback left in the old order and passes it swapped arguments;
  3.1.0 refuses to start until the order is confirmed (see the README's
  "Upgrading to 3.0").

## [2.9.0] - 2026-10-31

- Answer `allow_dynamic_origin` requests only when the request `Host` is in
  the new `:allowed_hosts` auth option, which defaults to `localhost`,
  `127.0.0.1`, and `::1` with or without a port; any other host receives
  `403 forbidden host` before origin, metadata, or token work. In that mode
  the expected origin was derived from the request itself, so a browser page
  whose DNS name was rebound to the loopback address passed the `Origin`
  comparison. Pinned-origin mounts are unchanged and reject `:allowed_hosts`.
  Surfaced by mining the class behind ash_ai CVE-2026-81315 and tidewave
  CVE-2026-109823.
- Serve the RFC 9728 metadata document for a dynamic-origin mount reached
  over plain `http`, as the authenticated legs already were; it answered
  `500 metadata_unavailable` before.
- Require JSV 0.26.2 or later (GHSA-cvmg-hgv6-jqcp / CVE-2026-117680).
  Earlier releases reported a regex whose backtracking budget ran out as a
  non-match, so a tool argument forbidden by `not`/`pattern`, or left
  unchecked under `patternProperties`, reached the handler as valid. JSV
  0.26.2 reports exhaustion as an indeterminate pattern that combinators
  cannot invert. The previous requirement `~> 0.24.0 or ~> 0.25.0` could
  not resolve to the fixed release.
- JSV 0.26.2 also counts `minLength` and `maxLength` in Unicode code points,
  as JSON Schema requires, instead of grapheme clusters. A tool argument
  containing combining marks or multi-code-point emoji is now longer than
  before (a decomposed `é` counts 2), so `maxLength` rejects strings it used
  to accept and `minLength` accepts strings it used to reject. Check any
  length-bounded tool schema whose arguments can carry such text.

## [2.8.1] - 2026-10-27

- Require JOSE 1.11.13 or later, which fixes CVE-2026-65625 through
  CVE-2026-65632. AttestoMCP Server makes no JOSE calls of its own; the
  floor covers every AttestoMCP release it admits, whose token verification
  with earlier JOSE releases accepted ECDSA signatures padded with leading
  zero bytes.
- Replace the repository's dev/test-only Bandit git pin with the Hex
  requirement `~> 1.14`. Bandit 1.14.0 contains the GHSA-69m6-wcv4-rwcf fix
  the pin carried and fixes the Bandit advisories published with it. Runtime
  consumers do not inherit this dependency.

## [2.8.0] - 2026-10-19

- Wrap every HTTP authentication in the `auth/authenticate` telemetry span.
  Its `stop` event carries the elapsed `duration`, a bounded `outcome` (for
  example `:missing_credentials`, `:token_expired`, `:invalid_audience`,
  `:sender_constraint_mismatch`, `:dpop_replay`, `:dpop_nonce_required`,
  `:step_up_required`, `:verifier_unavailable`, `:verifier_failure`,
  `:principal_binding_failure`), the refusal's HTTP `status`, and the
  authenticated `binding`. The outcome AttestoMCP records on the connection is
  used when present; otherwise it is classified from the captured OAuth error
  envelope, so the span works with every supported AttestoMCP release.
  `auth/refusal` and `auth/policy_failure` are unchanged.

## [2.7.2] - 2026-10-18

- Fail the generated principal admission index migration before any DDL when
  `attesto_mcp_sessions` does not exist, instead of returning successfully.
  Ecto records a migration as applied once it returns, so the 2.7.1 skip left
  the index missing with no later run to add it. The version is not recorded on
  failure and the migration runs again once the sessions migration has been
  applied. A Postgres-backed regression test covers both outcomes.

## [2.7.1] - 2026-10-18

- Accept `--help` in `mix attesto_mcp_server.gen.migration`; it prints the
  usage and the accepted options instead of failing with "invalid options".
- Add `--skip-url-elicitations` to the migration generator so a host that does
  not use URL elicitation can rerun the task for later additions, such as the
  principal admission index, without the optional table coming back.
- End generated migrations with a newline so they pass
  `mix format --check-formatted` unchanged.
- Make the generated migrations idempotent: tables and indexes are created only
  when absent and dropped only when present, and the principal admission index
  migration skips itself with a warning when `attesto_mcp_sessions` does not
  exist yet instead of failing.

## [2.7.0] - 2026-10-18

- Keep request-path rate-limit decisions constant-time by storing buckets per
  traffic category, pruning expired buckets during periodic cleanup, and
  evicting one member of the largest category without scanning or sorting the
  10,000 live keys. Group authentication failures from one IPv6 `/64`. Once an
  authentication-failure bucket is exhausted, reject later attempts before
  token-signature verification. A separate refundable `auth_checks` bucket
  bounds concurrent verification without charging successful authentication
  against the failure rate; failures are recorded after verification. A full
  table reclaims one bucket from its most populous traffic category so one
  category cannot globally deny admission to new sources.
- Bind modern subscriptions and session-bound streams to the scopes captured
  when they open, on every transport. Delivery now checks generic catalog
  scopes and resource-definition scope alternatives before any optional host
  reauthorization callback. Transport-neutral callers must pass granted scopes
  when opening a subscription or stream; compatibility arities capture none
  and therefore receive only notifications with no scope requirement.
- Limit active session-bound sessions to 128 per principal and live legacy
  streams to eight per session and server process by default. Add
  `max_sessions_per_principal` and `max_legacy_streams_per_session`, exact
  active-session counts for the bundled stores, atomic admission across shared
  bundled stores, deterministic durable principal encoding across nodes, and
  namespace-aware optional count/admission callbacks for custom stores. Ecto
  updates now share the admission lock so an in-flight expiry extension cannot
  exceed the principal cap. Existing Ecto hosts should rerun
  `mix attesto_mcp_server.gen.migration` and apply the generated concurrent
  principal-admission index migration.
- Apply configured `default_scopes` to `completion/complete` before its
  prompt/resource fallback scopes.
- Replace full-catalog snapshots on selected tool, exact resource, and
  registered-header request paths with indexed registry lookups. Registered
  argument mirrors now follow a tool's wire-level name when it differs from
  its registry identity.
- Split URI-template matching, multi-round retry handling, store setup,
  startup option validation, request-event delivery, handler invocation,
  protocol negotiation, and scope policy into focused internal modules. Reuse
  the same Ecto adapter checks, legacy-session lookup, telemetry correlation,
  scope-set evaluation, and bounded JSON option parsing across their callers.
  These internal moves preserve the public API and transport message protocol.
- Consolidate test HTTP clients, polling, and supervised server startup in
  `test/support` so transport and concurrency regressions exercise the same
  helpers.
- Retain the hidden cacheable-method and icon-limit getters as callable 2.x
  compatibility entry points.
- Correct the multi-mount Phoenix example so every protected-resource metadata
  route names its trusted authorization-server issuer.
- Translate the server's legacy `:resource` endpoint-path option to MCP 2.1's
  unambiguous `:resource_path` boundary without forwarding both keys.
- Preserve the explicitly local `allow_dynamic_origin` mode by translating it
  to MCP 2.1's pinned callback contract, and have the installer emit
  `allow_http: true` only for an accepted HTTP loopback origin.
- Give bounded schema compilation and instance evaluation five seconds on a
  loaded host. Schema and JSON node, depth, and byte limits continue to bound
  the work below the server's 30-second request deadline.
- Verify the frozen 2.6 conformance fingerprint against its recorded release
  commit so later release work does not invalidate historical evidence.

## [2.6.0] - 2026-10-17

- Make the server-side HTTP authorization gate use the same per-method scope
  defaults and params-dependent completion/subscription rules as the Plug
  boundary. The Plug records its resolved policy so the direct server gate does
  not apply `default_scopes` twice. The local stdio adapter continues to require
  no fallback scopes unless `scope_map` or `default_scopes` is configured.
- Apply one header-name policy during both tool registration and HTTP request
  handling, including identical token syntax and length limits for every
  `x-mcp-header` suffix and its generated `Mcp-Param-*` wire header.
- Expand the supported `attesto_mcp` range to `>= 1.3.0 and < 3.0.0`, retaining
  the original minimum while allowing the coordinated AttestoMCP 2.0 release.
- Exercise the retained JSV 0.24.0 floor in an explicit CI lane, and label the
  archived 2.3.0 dependency inventory as historical release evidence.

## [2.5.0] - 2026-10-15

- Extend automatic AttestoPhoenix installation through the 4.x line while
  retaining the 2.14 floor and 3.x compatibility. The coordinated source and
  published-package lanes exercise the new major-version boundary.
- Make multi-round input requests all-or-nothing when the client lacks any
  required capability. Tool and prompt retries now validate their original
  arguments before merging typed input responses, reject response keys that
  collide with declared arguments, and leave signed request state unconsumed
  when the client can repair the request.
- Encode RequestState digests deterministically so clustered nodes agree on
  map-backed operation and caller bindings. This changes RequestState
  signatures: a mixed 2.4/2.5 rolling deployment can reject an in-flight
  multi-round request issued by the other version. RequestState lifetime is
  capped at 120 seconds, after which clients can begin a fresh round.
- Re-run the configured authentication `:principal` callback before each
  matching subscription event is delivered. This refreshes revocation and
  principal data while preserving the stream's original actor, binding, and
  tenant. Hosts should keep callback lookups indexed and bounded because their
  cost now applies once per candidate event and subscriber; rejection or
  callback failure suppresses that delivery.
- Reject `javascript:`, `data:`, and `vbscript:` resource identifiers and
  links. URI checks remain syntactic; hosts that dereference accepted resources
  must continue to enforce their own destination policy.
- Bound the built-in URL elicitation store to 10,000 records and 64 MiB by
  default. Add `url_elicitation_max_entries` and
  `url_elicitation_max_bytes` for configuring those limits. Admission reclaims
  enough expired records to avoid a false capacity failure and never evicts a
  live approval. `UrlElicitationStore.ETS.put/2` now returns
  `{:error, :already_exists}` for every duplicate key, including consumed
  records, and `{:error, :capacity}` when no safe space remains.
- Treat only Plug's exact `%{"_json" => list}` parsed-body wrapper as a
  top-level JSON array. A JSON-RPC object may use `_json` as an extension key
  without being mistaken for an unsupported batch.
- Scope one-time RequestState and cursor secret initialization locks to the
  local node, and treat an explicitly null token `client_id` like an absent
  client identifier during stream ownership checks.
- Temporarily pin the repository's dev/test-only Bandit dependency to upstream
  commit `d88b21953c65061f21136ea76a89a4f95a2ac7a1`, which contains the official
  fix for GHSA-69m6-wcv4-rwcf. No patched Hex release exists yet; replace this
  pin with the first patched release when Bandit publishes one. Runtime
  consumers do not inherit this repository-only dependency.

## [2.4.0] - 2026-10-06

- Expose an immutable, bounded snapshot of each request's `_meta` object to
  handlers and per-request callbacks as `context.request_meta`, for HTTP,
  stdio, and direct test dispatch. The snapshot is untrusted input kept apart
  from verified identity, scopes, tenant, and host context. Metadata above
  `max_request_meta_bytes` (65,536 bytes by default) is rejected, not
  truncated. `AttestoMCP.Server.RequestMeta` documents the contract.
- Bind multi-round retry state to operation parameters and request metadata,
  except `traceparent`, `tracestate`, `baggage`, `progressToken`, and
  `io.modelcontextprotocol/clientInfo`. Tracing, progress, and display values
  may change on retry; application metadata and protocol settings remain
  bound to the original request. Denied direct tool retries do not consume
  their signed state. Completed tool retries discard authored cache hints.
- Add `instructions_provider` for caller-specific guidance in modern discovery
  and session-bound initialization, and `tool_presentation` for caller-specific
  titles, descriptions, icons, and application `_meta` on visible tools.
  Failures return controlled errors, never fall back to static text, and leave
  a session-bound initialization retryable. Customized catalogs are part of
  the pagination fingerprint.
- Add `cache_policy` for cache hints by operation, resource definition, and an
  optional resolver, with handler hints that can only shorten or restrict.
  Definition policies apply without a server-level policy. Personalized,
  filtered, paginated, and retried results stay private; resource result
  metadata participates in privacy selection, and continuation cursors retain
  their caller binding. See the migration runbook for the corrections that
  apply without a policy.
- Add `server_icons` to the server implementation identity in discovery,
  modern result metadata, and `2025-11-25` initialization, with full icon
  validation. Preserve valid handler-authored identity, including empty
  optional text/icon arrays and HTTP icons, through bounded wire validation.
  Reject trailing control characters in configured icon MIME types and sizes.
- Add opt-in `export_schema_dialect` to declare the default JSON Schema 2020-12
  dialect on exported tool schema roots without changing validation.
- Extend `AttestoMCP.Server.Test` with resource, prompt, completion,
  discovery, catalog, and generic request helpers that share one request
  builder and support metadata, cursors, and multi-round retry fields. Reject
  invalid helper options and conflicting reserved request fields consistently.
- Initialize the fixed embedded JSON Schema meta-schemas at application
  startup, so the first request does not wait on their initialization lock.
  The three fixed roots share a ten-second startup deadline; user-supplied
  schema compilation and evaluation retain their one-second deadlines.

## [2.3.1] - 2026-10-04

- Support JSV 0.24.x as well as 0.25.x. Both retain the existing bounded
  validation and format policy. The 0.24.0 floor passes the server suite and
  pinned JSON Schema corpus with the same explicit exclusions.

## [2.3.0] - 2026-10-03

- Use JSV for bounded JSON Schema 2020-12 and draft-07 evaluation, including
  reference scope, numeric equality, and unevaluated annotations. Network
  resolution and casting remain disabled. Tool input and structured output
  retain format assertions by default, with `schema_formats: false` selecting
  annotation semantics.
- Reuse successfully compiled schemas across request processes through a
  bounded application cache. Schema and instance limits, format policy and
  validation timeouts still apply; cache restarts fall back to compilation.
  Large or output-heavy workloads can remain slower than the previous limited
  validator; see the [migration runbook](docs/migration.md#json-schema-evaluation-and-format-policy)
  for measured costs and cache storage limits.
- Enforce regex limits on compiled reference targets while preserving unused
  annotations and literal data.
- Gate the official required draft2020-12 corpus in CI with a frozen revision
  and explicit external-reference/custom-dialect exclusions.
- Move the rate-limit application error from the reserved MCP code `-32029`
  to `-33029`, retaining HTTP 429. Update clients that match the numeric code.
- Refresh the pinned official MCP source runner to the alpha.12 source plus
  PR #396; distinguish this commit from the published npm alpha.12 artifact.
- Add a coordinated-source OAuth-to-MCP integration fixture and exclude
  vulnerable Igniter/Mint dependency versions.
- Recover valid multi-round retries with missing answers by requesting only
  the remaining inputs. Preserve validated answers and the original expiry
  in fresh signed state, while rejecting unbound input and replay.

## [2.2.0] - 2026-09-13

- Allow a protected MCP endpoint to retain its canonical RFC 9728 resource in
  metadata while using Attesto core's explicit `:trusted_audiences` policy for
  access tokens issued to trusted reverse-gateway identifiers. Subscription
  delivery now reuses the same audience policy.

## [2.1.0] - 2026-09-03

- Add staged URL elicitation support for modern interactive requests in the
  `2026-07-28` protocol revision (`AttestoMCP.Server.UrlElicitation` and
  `AttestoMCP.Server.API` helpers: `stage_url_elicitation/5`,
  `resolve_url_elicitation/3`, `consume_url_elicitation/3`).
- Add `AttestoMCP.Server.UrlElicitationStore` behaviour with built-in
  in-process ETS adapter (`AttestoMCP.Server.UrlElicitationStore.ETS`) and
  optional PostgreSQL Ecto adapter (`AttestoMCP.Server.UrlElicitationStore.Ecto`).
- Implement atomic single-use consume semantics with foreign subject precedence
  to prevent cross-user state disclosure.
- Add periodic cleanup sweep of expired URL elicitations running alongside session
  cleanup with dedicated start, stop, and failure telemetry events.
- Make `mix attesto_mcp_server.gen.migration` write a second migration,
  `create_attesto_mcp_url_elicitations`, and skip each file whose base name
  already exists, so an existing host that reruns the task receives only the
  new table.
- Document `mode: "url"` elicitations in the usage guide: the link must carry
  the staged approval by opaque id, never as a bare route, and the staged
  record is subject-bound, single-use, time-limited, an explicit dead end when
  expired, consumed, or foreign, and swept. The section also states which
  operations deserve a browser gate and why the library does not refuse the
  mode by principal type.

## [2.0.1] - 2026-09-02

- Bind automatic protected-resource callbacks to the named profile loaded from
  the helper's `otp_app` argument on `attesto_phoenix` 3.x, keeping multiple
  named profiles isolated. The helper does not select a profile from
  `conn.private`. The `attesto_phoenix` 2.14 compatibility path supports one
  globally configured profile; using it for multiple profiles can route
  persistent replay or revocation reads through that global profile's store.

## [2.0.0] - 2026-09-02

- Make `PhoenixParser` treat each configured path as a decoded segment prefix:
  the prefix, route-equivalent trailing or repeated slashes, and every child
  path bypass host body parsing before authentication. This includes ordinary
  routes below the configured prefix, so unrelated routes must not overlap it.
  Malformed, oversized, multipart, and otherwise unsupported child requests
  reach the authenticated MCP boundary without prior body parsing.
- Add a validated Plug `client_ip` callback for authenticated and
  failed-authentication rate-limit buckets. The default remains
  `conn.remote_ip` verbatim, including non-IP local-peer terms; explicit
  callback failures fail closed and emit neutral `client_ip/exception`
  telemetry.
- Require `session_clustered: true` servers to configure the same explicit,
  shared `cursor_secret` on every node; an omitted or shorter-than-16-byte
  secret now refuses startup instead of generating incompatible per-process
  cursor keys. Load-balanced multi-node deployments serving stateless
  `2026-07-28` requests must also configure the same explicit secret, even when
  `session_clustered` is false, if cursors may cross nodes. Pagination cursors
  now bind to deterministic visible catalog content rather than node-local
  mutation history, so peers on the same OTP major with the same final catalog,
  secret, and pagination context can continue them across nodes even when their
  registration histories differ. A mixed-OTP-major rolling upgrade may
  invalidate in-flight cursors, so clients should restart pagination when that
  boundary is crossed.
- Emit periodic session-cleanup start/stop telemetry with a bounded reaped
  count and neutral outcome. Custom session-store cleanup responses must be
  valid batches of at most 1,000 keys; oversized or malformed responses are
  rejected as unavailable rather than truncated. Cleanup duration covers the
  store cleanup call and its bounded return normalization, failure reporting,
  and namespace filtering, but excludes start telemetry, local stream closing,
  and clustered close broadcast.

## [1.1.0] - 2026-09-01

- Add `AttestoMCP.Server.Result.tool_from_context/2,3` so tool handlers and
  shared adapters inherit the supervised server's JSON budget and output
  canonicalization settings without repeating or overriding those options.
  The standalone result constructors and their secure defaults remain
  unchanged.

## [1.0.0] - 2026-09-01

- Establish the stable 1.0 host API while preserving the strict output and
  string-keyed argument defaults from 0.14.
- Add a bounded `principal_binding` callback so handlers can receive complete
  loaded principals while session ownership, subscription isolation, cursors,
  and accounting use a small stable identifier. Add a separate post-auth,
  pre-body Plug `authorize` gate for mount-wide policy with neutral 403
  denials.
- Let `AttestoMCP.Server.Phoenix.protected_resource_options/2` compose a
  post-load principal callback without replacing AttestoPhoenix JTI revocation
  checks or principal loading.
- Add explicit `:json` and `:jason` tool-output canonicalization modes for
  protocol-encoded structs and atom values, retaining bounded input, encoded,
  decoded, and final wire validation. Trusted exception reporters receive a
  value-free JSON Pointer diagnostic when canonicalization fails.
- Add opt-in schema-limited atom keys for tool arguments. Conversion happens
  only after input validation, uses existing atoms, and never creates atoms
  from schemas or client data.
- Add `AttestoMCP.Server.Test.call_tool/4` for focused host tests that exercise
  scopes, definition policy, schemas, handler execution, and complete wire
  results through normal dispatch.
- Support up to 32 exact MCP paths in `PhoenixParser` and document a complete
  multi-server Phoenix deployment with distinct durable-session namespaces.
- Add bounded, cursor-based active legacy session ID pages for operator
  tooling. Bundled ETS and Ecto stores expose IDs without loading records or
  principal bindings; Ecto uses deterministic bytewise ordering.
- Add a public migration guide for moving documented `anubis_mcp` component,
  response, context, scope, and schema APIs onto AttestoMCP registrations.

## [0.14.0] - 2026-09-01

- Add an optional PostgreSQL-backed Ecto session store for the session-bound
  `2025-11-25` and `2025-06-18` revisions. Composite, collision-resistant
  server namespaces,
  row-locked updates, indexed expiry, and bounded cleanup let sessions survive
  application restarts and remain safe across nodes sharing one database.
- Make the Phoenix installer select durable session storage automatically when
  it finds exactly one statically confirmed, supervised PostgreSQL host Repo.
  It preserves existing custom choices, leaves Repo-free hosts on ETS, and
  falls back to ETS with an actionable notice when a sole Repo cannot be proven
  supervised or its adapter cannot be proven. It also resolves literal aliases
  in application and config source, refuses unsupported explicit or ambiguous
  Repo choices, and supports explicit `--session-store`, `--repo`, and
  `--schema-prefix` choices.
- Add `mix attesto_mcp_server.gen.migration` for the fixed
  `attesto_mcp_sessions` table. Generation is explicit and duplicate-safe;
  neither the installer nor the generator runs a database migration. Default
  paths follow the selected Repo's child application in umbrella projects.
- Keep Ecto optional so non-Ecto and stdio consumers retain the existing
  dependency footprint and in-memory default.
- Emit a neutral `[:attesto_mcp_server, :session_store, :failure]` event for
  each failed session-store call, keep adapter error details private, and
  preserve one `:session_store_unavailable` result through server, HTTP, and
  stdio boundaries.
- Bound Ecto query, transaction, and PostgreSQL row-lock waits below the server
  call budget. Record-bearing listings use small batches, counts use a SQL
  aggregate, and cleanup loads only bounded keys. Direct loads and
  record-bearing listings discard detected corrupt rows under lock with
  bounded telemetry so one unusable row cannot wedge later work.
- Keep session activity timestamps monotonic under concurrent refreshes and
  constrain session timeouts to `1..9_000_000_000_000_000_000` milliseconds.
  Malformed external session identifiers behave like absent sessions. Invalid
  stored record versions are discarded atomically, while rolling upgrades
  preserve higher integer record versions and bindings that a node cannot
  decode without creating atoms. Conditional corruption cleanup rechecks the
  current record under the adapter lock before deletion.
- Reject Ecto adapter operations that require their own row-locking transaction
  when called inside a caller-owned Repo transaction, before changing
  transaction-local timeouts, returning an explicit unsupported nesting error
  without poisoning the host transaction.
- In clustered mode, propagate explicit session deletion and periodic
  expired-row cleanup to peer processes with versioned, namespace-bound,
  size-limited control messages so every node closes its local streams without
  rebroadcast loops.
- Make session-store outages detected before response streaming return HTTP 503
  consistently across JSON-RPC POST, session-bound notification, GET, and
  DELETE paths. Configured HTTP method-scope checks and core method
  authorization precede outage disclosure. `Stdio.main/1` now stops the server
  it owns on exit and raises when its initial durable session cannot be stored.
- Make HexDocs open on the installer-first README so the Phoenix SaaS path is
  the package's default documentation entry point.

## [0.13.0] - 2026-08-31

- Require `attesto_mcp >= 1.3.0 and < 2.0.0`, adding compatibility with the
  Attesto 2.x authorization contracts.
- Accept direct public-Hex `attesto_phoenix` requirements from the supported
  2.14.1 floor through the 3.x line, retaining fail-closed intersection and
  dependency-source validation.
- Refresh path-based `Mix.install/2` examples so an existing install cache
  cannot retain dependency versions from an earlier server release.

## [0.12.2] - 2026-08-30

- Reject `2026-07-28` request metadata paired with missing, duplicate, or
  mismatched HTTP mirror headers before session-bound routing, preserving one
  neutral `body_header_mismatch` response across methods and stale session IDs.
- Add a runnable Livebook walkthrough for an authenticated local server,
  including discovery, initialization, tool listing, and a tool call.
- Add regression coverage proving late-bound named-server transport limits use
  the active server JSON budget, including absent-server startup and server
  restarts above the secure 2 MB default.
- Make the real Bandit disconnect and stdio interleaving regressions
  independent of peer-request and EOF-drain timing on loaded test hosts.
- Document the complete modern mirror-header contract and streamline the
  README around the batteries-included Phoenix path, client onboarding, and a
  concrete non-Phoenix dependency setup.

## [0.12.1] - 2026-08-30

- Support bounded resource URI templates containing up to 16 separated simple
  or reserved path expressions and 32 globally unique variables. Reverse
  matching remains deterministic, rejects adjacent ambiguous expressions,
  encoded separators for simple variables, traversal, and oversized captures,
  and is shared by direct, batch, startup, and replacement registration paths.
- Bound URI-template work across the complete candidate scan for one resource
  lookup. Budget exhaustion is distinct from a non-match, fails closed for
  selected resource dispatch and notification scopes, and a local resource
  notification reuses one scope resolution for modern and legacy delivery.
- Limit the complete primitive catalog to 1,000 definitions across all types.
  Atomic batches and replacements, repeated additions, startup, and registry
  recovery enforce the same total without mutating the catalog or revision on
  rejection.
- Add the server-wide `max_json_bytes` budget. The secure default remains
  2,000,000 bytes; hosts may explicitly raise it to a finite maximum of
  64,000,000 bytes. The selected budget now governs JSON Schema instances,
  handler-result normalization, final result validation, JSON-RPC encoding,
  Streamable HTTP, and stdio. Transport limits may not exceed their supervised
  server's budget. Registered definition and schema data use that same budget
  during startup, dynamic registration, catalog replacement, and restoration.
- Cap omitted HTTP transport limits by the selected JSON budget, including
  budgets below the 2,000,000-byte nominal body default. Explicit limits above
  the selected budget still fail during initialization.
- Make invalid low-level JSON-RPC `max_bytes` options fail closed for decoding
  and ID recovery instead of relying on Erlang term ordering.
- Document the stdio adapter's 512-byte minimum frame limit alongside its
  server-budget ceiling.
- Clarify that `Schema.max_instance_bytes/0` denotes the secure default rather
  than the configurable ceiling, and that `nil` and `true` schemas remain
  subject to the active JSON budget.
- Allow the public content and result constructors to opt into the same larger
  finite budget with `max_json_bytes`, while retaining the 2,000,000-byte
  default and all structural and canonical-Base64 checks.

## [0.12.0] - 2026-08-29

- Add bounded `alternative_scope_sets` to primitive definitions. The primary
  `required_scopes` clause and each alternative remain all-of requirements,
  while any complete clause can authorize the definition consistently across
  catalogs, selected lookups, resource templates, subscriptions, and both
  protocol eras.
- Add typed, strict `AttestoMCP.Server.Content` constructors and complete tool
  and resource constructors in `AttestoMCP.Server.Result`. They emit canonical
  string-key maps and enforce the same content, URI, JSON, and padded-Base64
  rules as handler-output validation; handwritten maps remain supported.
- Revalidate every finalized success result after adding protocol, cache, and
  server-identity fields. Oversized completion values and aggregate catalog or
  handler results now fail closed with bounded protocol errors in both eras.
- Align handler-output validation with the MCP content contracts. Embedded
  resources now require one text or blob resource-content entry rather than a
  nested `contents` array. Present optional string, map, list, and size members
  must now have their declared types, so explicit null text/blob siblings,
  null MIME/description/metadata members, malformed link titles, negative link
  sizes, and invalid link/resource icons or annotations are rejected. Use the
  public content constructors when migrating affected handlers.
- Document that JSON Schema defaults are annotations, and add the bounded,
  explicitly invoked `AttestoMCP.Server.Schema.apply_property_defaults/2`
  helper for direct property defaults without changing dispatch behavior.
- Add atomic `replace_catalog/2` for bounded generated catalogs. Failed and
  no-op replacements leave the catalog revision unchanged; successful changes
  emit one list-changed notification for each affected advertised catalog
  category. Resources and templates share one category; completion-only
  changes emit none.
- Make the 2,000,000-byte schema-instance ceiling explicit across server,
  Streamable HTTP, and stdio configuration. Oversized `max_body_bytes` or
  `max_message_bytes` settings now fail during initialization, while the
  message limit continues to govern JSON-RPC decoding.
- Validate `scope_map` through one shared bounded policy: only supported MCP
  request methods are accepted, and scope lists must be unique, valid,
  length-bounded, and aggregate-byte-bounded in both server and Plug options.
- Allow resolver-backed `:auth` to supply a strictly validated canonical
  resource or base origin after runtime configuration loads. The resolved URL
  must agree with the mounted path and any static pin, and the same identifier
  drives RFC 9728 metadata and audience verification.
- Require static and resolved `:base_url`/`:origin` values to be bare HTTP
  origins without application paths. A static path-bearing value now fails
  during Plug initialization, and a resolver-returned value fails closed when
  the resolver is evaluated, instead of producing protected-resource metadata
  that disagrees with the served route.
- Add a migration runbook for registrations, handler contracts, schema
  behavior, authorization ordering, Phoenix wiring, session continuity, and
  safe result construction.
- Bind clustered resource-notification delivery to a versioned, bounded
  publisher scope snapshot and the recipient's current definition scopes.
  Legacy cluster resource envelopes without publisher scopes fail closed, so
  catalog drift during deployment cannot weaken modern or legacy delivery
  authorization. Per-publish authorization callbacks now suppress both modern
  and legacy delivery consistently.
- Clarify the distinct modern and legacy subscription scope rules, including
  additive `subscriptions/listen` and per-notification requirements.
- Add explicit `2025-06-18` HTTP, stdio, initialization, and revision-filtering
  regressions, and make live stdio tests wait for owned child processes before
  removing isolated build directories.

## [0.11.1] - 2026-08-29

- Document the existing per-definition `authorize` contract, including callback
  forms, host context, evaluation order, neutral denial behavior, and the
  subscription boundary; test function and MFA callbacks on both allow and
  deny paths.
- Refuse non-isolated or uninspectable Phoenix endpoint sources before editing,
  distinguish those failures from safe installer warnings, and make metadata
  route reuse diagnostics specific without relaxing preflight.
- Clarify host-owned custom-scope configuration and pin parser bypass behavior
  for route-equivalent repeated trailing slashes.

## [0.11.0] - 2026-08-28

- Add per-mount RFC 9728 `scopes_supported` configuration. Custom-scope
  deployments no longer have to advertise the package's generic scopes and
  cause clients to request grants the authorization server does not issue.
- Add isolated host context builders, bounded server-wide telemetry dimensions,
  exact primitive identity on handler spans, host exception reporting, and a
  handler-task initialization callback with function and MFA forms.
- Add explicit bounded client-safe handler failures with
  `AttestoMCP.Server.Result.error/2`; arbitrary failure terms and exceptions
  remain private.
- Add host-wide `default_scopes` with explicit method-map precedence and
  additive subscription delivery scopes.
- Add atomic bounded `register_all/2`, startup `:registrations`, coalesced
  catalog invalidations, exact registry recovery, and stable named child specs.
- Add a durable legacy-session adapter contract, versioned bounded records,
  fail-closed store monitoring, and an in-memory default adapter with bounded
  fair cleanup, including immediate cleanup bookkeeping removal on explicit
  deletion. Optional clustered session mode uses one explicit shared store and
  namespace and fans notifications out to live peers; process-backed streams
  reconnect after failover, and transient store reads do not mislabel live
  streams as expired.
- Add opt-in HTTP definition-scope policies for filtered tools/resource
  catalogs and selected tool/resource calls. Selected definitions are bound
  before MRTR retry-state consumption and authorized through the prepared
  Attesto boundary; hidden and denied definitions remain neutral, while the
  existing generic scope defaults and subscription generic-plus-definition
  reauthorization remain unchanged.
- Make AttestoPhoenix Client ID Metadata Documents an explicit installer opt-in;
  existing cache, repository, prefix, allowlist, and disabled settings remain
  authoritative, and Req is required only for that opt-in.
- Reuse only one statically proven published
  `attesto_routes(protected_resource_paths: [path])` metadata route for the
  selected MCP path, preserving it byte-for-byte and adding only MCP wiring.
- Preflight Phoenix endpoint parser provenance and add a literal static-route
  bypass, including route-equivalent trailing slashes, only for a direct
  standard `Plug.Parsers` declaration; custom or ambiguous body readers receive
  an actionable refusal.
- Require header-only bearer presentation for both static and resolved auth,
  require successful tools with `outputSchema` to return conforming structured
  content even under permissive schemas, reject ungrantable definition scopes,
  redact private server options from crash status, and ignore unrelated calls,
  casts, and mailbox messages without terminating the server.

## [0.10.6] - 2026-08-28

- Apply the automatic AttestoPhoenix access-token JTI revocation check and
  principal loader when authenticating each MCP request or stream, before
  request-body reads, returning a neutral invalid-token response when either
  rejects.
- Treat configured and canonical authentication assigns as boundary-owned:
  clear them before verification, repopulate them only from verified results,
  and reject non-atom, nil, boolean, duplicate, or cross-owned assign-key
  configurations at Plug initialization. Verifier exceptions also retain the
  cleared boundary.
- Emit a payload-free `[:attesto_mcp_server, :auth, :policy_failure]` telemetry
  event when the automatic Phoenix revocation check returns an invalid result
  or its revocation/principal callback or the HTTP verifier raises, throws, or
  exits.
- Fix modern and legacy DPoP- and mTLS-bound subscription delivery with loaded
  opaque principals, including static auth configurations that use custom
  assign keys. Delivery re-verifies the captured token and sender binding
  without running host policy callbacks in shared publish processes; later
  revocation or principal-policy changes take effect on the next request or
  stream reconnect.
- Require the oldest published compatible AttestoPhoenix release, 2.14.1,
  when the installer reuses its protected-resource policy.

## [0.10.5] - 2026-08-28

- Carry the host's current AttestoPhoenix protected-resource adapter options
  into generated MCP routes, including DPoP replay/nonce, canonical-request,
  and mTLS certificate callbacks, instead of retaining only the core verifier.
- Resolve automatic AttestoPhoenix authentication at request time while
  keeping the canonical resource and public origin statically pinned. Resolver
  failures fail closed; on protected MCP requests, unavailable servers,
  oversized headers, and unsupported methods are rejected before runtime
  configuration is requested.
- Add a constrained runtime auth resolver contract for external zero-arity
  callbacks and portable-literal MFA values. Generated routes remain safe for
  Phoenix compile-time Plug initialization and cannot replace package-owned
  assigns or advertise unsupported bearer-token locations.
- Migrate only exact legacy installer-owned AttestoPhoenix forwards, including
  interrupted mixed old/new installations, while preserving application tool
  registrations, refusing near matches, and leaving nested quoted examples
  untouched.

## [0.10.4] - 2026-08-28

- Preserve Attesto's scheme-correct OAuth challenges and error details for
  invalid DPoP proofs, sender-bound tokens presented as Bearer, nonce requests,
  and insufficient scopes instead of replacing them with a generic Bearer
  response.
- Keep anonymous discovery challenges error-free, pin challenge metadata to the
  configured canonical resource origin, and cover header and host-owned
  credential paths with DPoP regressions.

## [0.10.3] - 2026-08-28

- Configure detected `attesto_phoenix` hosts for URL client metadata and native
  loopback clients by enabling Client ID Metadata Documents and ephemeral
  `localhost` callback ports without replacing existing host choices.
- Add the compatible Req dependency required by the default secure CIMD
  fetcher only on the `attesto_phoenix` installer path; explicit Attesto
  callback installations remain dependency-neutral.
- Harden dependency preflight to inspect only literal catalogs, intersect
  stable Hex requirements with the supported `attesto_phoenix` and Req ranges,
  and stop without edits on dynamic, duplicate, incompatible, restricted,
  custom-source, or otherwise unsafe declarations.
- Harden route and ownership recognition across forward arities 2–4, qualified
  and effective scoped calls, source-ordered/chained/grouped aliases, dynamic
  plug refusal, Phoenix-router identity, exact generated callbacks, fully
  qualified generated routes, and rooted generated module references.
- Fail closed on executable managed-module attributes, compile hooks, custom
  macro enablement, enclosing-file compiler directives, unsafe nested modules,
  and non-canonical endpoint paths; installer and runtime paths now use only
  slash-separated ASCII URI-unreserved segments.
- Preserve compatibility with the exact zero-option `AttestoPhoenix.Router`
  integration emitted after a trusted primary Phoenix router use while keeping
  every other secondary router macro source opaque and requiring router modules
  to own their source file for lexical provenance.
- Normalize atom cache-scope options, expose pagination and cache controls
  through the stable facade type, and keep stdio-only controls out of owned
  server startup.
- Exercise the combined installers in both the reusable fixture and an actual
  Phoenix 1.8.13 `mix phx.new` application, including config construction,
  generated routes, warnings-as-errors compilation, starter tests,
  authorization-installer reruns, and a zero-diff second MCP installation.
- Harden subscription ownership and cleanup, contain non-exception Plug
  failures, serialize first-use cursor secrets, and exercise prompt retrieval
  through both dated HTTP fixture paths.
- Enforce prompt and resource completion scopes at the authenticated HTTP
  boundary, including one explicit method override for both reference types.
- Preserve evaluated array-item annotations when JSON Schema references are
  reached through applicators, avoiding false rejection by `unevaluatedItems`.
- Reject non-object request `_meta` values as correlated protocol errors while
  keeping both stdio and HTTP transports available for later requests.
- Bound each legacy session and each modern resource filter to 128 unique
  resource URIs at 4,096 bytes per URI, detach retained URI slices from request
  bodies, and canonicalize duplicates without extra entries.
- Route every supported resource-update alias through the same legacy URI
  filter and avoid extending idle lifetime for rejected subscription changes.
- Reject malformed public notification fields before modern or legacy fanout,
  and suppress malformed direct subscription events without terminating the
  registry or preventing a later valid delivery.
- Detach accepted binary JSON-RPC and modern subscription IDs from larger
  decoded request buffers before retaining them.
- Refuse installer edits when existing static, parameterized, glob, resource,
  or forwarded routes overlap either generated mount; reject required macro
  calls whose router effects cannot be proven and accept callback punctuation
  only as a terminal Elixir identifier suffix.
- Bind pagination cursors to their catalog method and skip explicit
  owner-local subscription IDs when allocating server-generated identifiers.
- Add direct regressions for HTTP Origin enforcement and header budgets, plus
  a live stdio pipe recovery check spanning malformed, oversized, and valid
  consecutive frames.

## [0.10.2] - 2026-08-27

- Document the distinct tool, prompt, resource, and completion callback inputs,
  including prompt and resource envelopes, their declared atom-keyed fields,
  and resource MRTR retry entries.
- Add copyable prompt callback guidance after a live-client interoperability
  exercise exposed the ambiguity in the earlier generic callback wording.
- Derive the default advertised server version from package application
  metadata so patch releases cannot retain a stale hard-coded version.

## [0.10.1] - 2026-08-27

- Accept JSON request bodies already decoded by a Phoenix or Plug parser while
  retaining message-size, nesting, JSON-RPC validation, and recoverable-ID
  checks.
- Add Phoenix-style parser-pipeline and pass-through parser regressions using a
  current legacy-initialize client request.

## [0.10.0] - 2026-08-27

- Add an optional, idempotent Igniter installer for Phoenix hosts.
- Scaffold a supervised MCP module, protected `/mcp` and RFC 9728 metadata
  routes, runtime configuration, and starter tests without inventing secrets or
  application authorization policy.
- Detect `attesto_phoenix` hosts and reuse their validated Attesto configuration
  while keeping authorization-server concerns out of this package.
- Use a generated application-owned metadata wrapper so Phoenix 1.7 can mount
  metadata and protocol routes as distinct forwarded plug modules.
- Refuse unsafe origins, ambiguous router/module collisions, and partial edits;
  compare existing routes across nested scopes and aliases, refuse dynamic
  forwards and Phoenix 1.7 plug reuse, and preserve a zero-diff second run
  across the supported Igniter range.

## [0.9.0] - 2026-08-26

- Accept and exactly echo MCP `2025-06-18` during legacy initialization while
  retaining `2025-11-25` and preferred `2026-07-28` behavior.
- Preserve the negotiated legacy revision in HTTP session state and enforce it
  on later protocol-version headers.
- Add stdio initialize/list/call coverage and authenticated HTTP lifecycle
  regression coverage for `2025-06-18`.
- Isolate the live stdio regression's installation cache so stale build state
  cannot contaminate protocol stdout startup.
- Use the negotiated session revision when a legacy HTTP client omits the
  protocol-version header, while rejecting invalid or changed header values.
- Gate catalog/content icons, explicit elicitation modes, and sampling tool
  selection to revisions that define those fields.
- Reject an initialize protocol-version header when its revision was disabled
  by the host's `protocol_versions` configuration.
- Expose the exact negotiated legacy revision as `context.protocol_version` to
  request handlers.

## [0.8.0]

Initial Apache-2.0 release of the Attesto-native dual-era MCP server.

- Require released `attesto_mcp ~> 1.2` and use its public prepared resource
  protection contract without sibling-path or older-auth fallbacks.
- Preserve unknown JSON-RPC extensions and add precise recursive message types.
- Isolate same-session legacy streams, prefer the newest live stream for
  server-originated client requests, wait briefly for an owned stream during
  connection startup, and make stale teardown ownership-safe.
- Make cancellation, detached-owner cleanup, nil-ID work, correlation, and
  request terminal telemetry exact-once under races.
- Add frozen official conformance evidence and exact TypeScript 2.0.0 and
  Python 2.1.1 client smoke gates for both supported eras.
