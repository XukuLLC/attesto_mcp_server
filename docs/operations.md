# Deployment and operations

This guide covers what a host decides before and after an endpoint goes live:
limits, session storage, running several nodes, and telemetry.

## Deployment checklist

| Area | Deployment decision |
| --- | --- |
| Issuer and keys | Use the real authorization server, persistent key management, registered clients, and explicit grants and consent. Replace any temporary signer used in local examples. |
| Public address | Pin the HTTPS resource and audience and configure trusted proxy normalization. Authenticate before parsing request bodies. See [HTTP transport](http.md). |
| Identity and policy | Load valid principals, select stable session bindings, enforce revocation and application permissions, and configure sender constraints when used. See [Scopes and authorization](authorization.md). |
| Persistence | Choose stores for the protocol revisions and approval flows the deployment enables. Migrate before use. See [session storage](#session-storage). |
| Multiple nodes | Arrange routing and shared state and signing keys; a shared session table alone does not distribute local streams or pending requests. See [several nodes](#several-nodes). |
| Event webhooks | With [webhook delivery](events.md#webhook-delivery) on, use the PostgreSQL store, keep its encryption key with the host's other secrets, answer revocation in `:authorize`, and allow outbound HTTPS. |
| Limits | Keep finite body, JSON, metadata, frame, timeout, queue, and concurrency limits aligned with expected data sizes. See [limits](#limits). |
| Operations | Monitor [telemetry](#telemetry), test refusal paths and restart behavior, and verify clients against the enabled revisions. |
| Runtime | Run a patched Erlang/OTP release and terminate TLS at the deployment edge. [SECURITY.md](../SECURITY.md) lists the runtime floor and the post-quantum deployment posture. |

## Limits

Secure defaults bound JSON values, outputs, queues, concurrency, and execution
time.

### Concurrency, queues, and sessions

`max_concurrency`, `per_principal_concurrency`, `request_timeout`,
`max_request_timeout`, `max_queue`, `stream_keepalive_ms`,
`stream_queue_size`, `max_sessions_per_principal`, and
`max_legacy_streams_per_session` are the bounded server limits. A Plug option
overrides the corresponding server option for that adapter.
`subscription_queue_size` may override `max_queue` for modern subscriptions;
otherwise all stream and subscription queues use `max_queue`.

The two session-bound defaults are **128** active sessions per principal and
**eight** live streams per session and server process. A principal is the
authenticated subject or, when absent, the client identifier. Hosts where one
client identity fronts many users should raise `max_sessions_per_principal` to
match expected concurrency.

The `capabilities` object a client sends in a session-bound `initialize` is
stored in the session record and is limited to a fixed 16,384 bytes of encoded
JSON (or `max_json_bytes`, when that is lower); a larger object is rejected
with `-32602` and reason `invalid_initialize_params`.

[Subscription capacity](interactive.md#capacity) describes the bound on open
`subscriptions/listen` streams, and
[text and catalog bounds](registration.md#text-and-catalog-bounds) the
registration budgets.

### Payload size

`max_json_bytes` bounds JSON Schema instances, handler-result normalization,
final response validation, and JSON-RPC encoding. It defaults to 2,000,000
bytes and accepts explicit finite values from 512 through 64,000,000 bytes.
The minimum leaves room for a bounded protocol error.
`max_body_bytes` bounds the HTTP body and `max_message_bytes` bounds JSON-RPC
decoding (and the complete stdio frame). HTTP limits must be positive; the
stdio frame limit must be at least 512 bytes. None may exceed the supervised
server's `max_json_bytes` value. The nominal HTTP defaults
remain 2,000,000 body bytes and 1,000,000 message bytes; omitted values are
automatically capped by a smaller selected JSON budget. Explicit transport
limits above that budget fail before body reading. Configure all three together
when opting into a larger payload. The stdio adapter defaults to the smaller of
64,000 bytes and the supervised server's JSON budget unless
`max_message_bytes` is supplied explicitly.

`Result.tool_from_context/2,3` inherits the selected budget for the complete
tool-result envelope. Individual `Content` constructors validate before that
envelope is built, and `Result.resource/1,2` remains a standalone constructor;
pass `max_json_bytes: selected_budget` to either when the value itself exceeds
the secure 2,000,000-byte constructor default.

### Rate limits

`rate_limits` is an optional map of bounded token buckets for `calls`,
`completion`, `subscriptions`, `auth_checks`, `auth_failures`, and
`webhook_verifications`; each entry is
`%{burst: positive_integer, window_ms: positive_integer}`. Defaults are
600/60s, 300/60s, 100/60s, 1,024/60s, 120/60s, and 60/60s respectively.
`webhook_verifications` limits [webhook endpoint checks](events.md#webhook-delivery) per
destination host, across all callers.
`auth_checks` is a refundable concurrent-verification bound: its token is
returned after either success or failure. `auth_failures` records only failed
authentication and is checked before signature verification. A request that
presents no credential (no `Authorization` or `DPoP` header, no body token,
and no host `credential_from_conn` extractor) receives the `401` challenge
without consuming `auth_failures`, so unauthenticated discovery requests from
a shared address cannot exhaust the bucket that valid tokens from that address
are checked against. A category can
be set to `false` only when the host explicitly accepts unlimited traffic for
that category; malformed settings fail closed. Rejections use HTTP 429 and
JSON-RPC `-33029` (outside the reserved protocol range), and are isolated by principal plus client address. If
`client_ip` is omitted, the Plug uses `conn.remote_ip` verbatim, including a
non-IP local-peer term. An explicit `client_ip` callback, configured as a
one-argument function or MFA, must return a trusted canonical IPv4 or IPv6
tuple derived from the proxy-aware connection. The callback is used for both
authenticated and failed-authentication buckets; invalid returns or callback
failures fail closed and emit neutral `client_ip/exception` telemetry. Do not
trust a raw client-supplied
`X-Forwarded-For` entry; use only connection state normalized by a correctly
configured trusted-proxy component.

Every address-keyed bucket, authenticated or failed, groups IPv6 addresses by
the `rate_limit_ipv6_prefix` server option (an integer from 1 to 128, default
`64`), so a client rotating addresses within the prefix it controls shares one
bucket and cannot consume the complete 10,000-bucket table. Set it to the
prefix length your network assigns to one subscriber, or `128` to key on the
full address. IPv4 addresses, including IPv4-mapped IPv6 addresses
(`::ffff:192.0.2.1`) reported by dual-stack listeners, are keyed on the full
IPv4 address.

Each authentication attempt checks existing failure capacity before
signature verification and atomically reserves `auth_checks` capacity. The
concurrent-check reservation is refunded after either result, and only a
failure consumes `auth_failures` capacity. Fully refunded check buckets are
removed immediately. A new source at the 10,000-bucket cap triggers one
bounded-table prune; if every entry remains live, the server reclaims the
oldest bucket from the most populous traffic category before admitting it.
Periodic server cleanup also removes expired buckets.

## Session storage

The `2026-07-28` transport is session-free. Clients that negotiate
`2025-11-25` or `2025-06-18` use a session, kept in the server's session
store. The default store is in-memory ETS state owned by the package: it is
local to one node and lost on restart. Persisted session state does not
promise event replay; live streams reconnect after process loss.

### PostgreSQL store

The Phoenix
installer selects the bundled PostgreSQL adapter only when exactly one Repo is
statically confirmed as both supervised and PostgreSQL-backed. Manual
configuration may use the same stateless data handle in application config:

```elixir
store = %{
  repo: MyApp.Repo,
  namespace: "primary-mcp",
  schema_prefix: nil
}

server_options = [
  session_store: {AttestoMCP.Server.SessionStore.Ecto, store},
  session_namespace: "primary-mcp"
]
```

`AttestoMCP.Server.SessionStore.Ecto.new/1` validates and returns the same
handle when called from application startup code after the Repo module is
available. Do not call it while evaluating `config.exs`, before host modules
have been compiled.

Generate and apply `attesto_mcp_sessions` before starting the server:

```sh
mix attesto_mcp_server.gen.migration --repo MyApp.Repo
mix ecto.migrate
```

Run the generator again after upgrading the package. It skips migration files
already present and writes only missing ones, such as the concurrent
expression-index migration for the encoded principal and expiry columns.

The adapter supports PostgreSQL and uses row locks for atomic updates. Its
required namespace is bound into the store handle, so key operations and
indexed listing/cleanup cannot cross server namespaces. Several named MCP
servers can therefore share one table without sharing sessions. It stores the
complete versioned record as JSONB, preserves unknown JSON-native fields with
binary object keys, validates indexed expiry mirrors before use, and uses those
mirrors for bounded listing and cleanup. Record-bearing listings return the
first eight active rows ordered by expiry and session ID; they are bounded
snapshots rather than a pagination API, and concurrent row locks may cause
`list_active` to omit otherwise active rows. Session counts use a separate SQL
aggregate. Per-principal admission and activity updates share a PostgreSQL
advisory lock, and the generated expression index keeps the admission count
bounded to that principal's live rows. Cleanup trusts the indexed expiry column, selects only keys, and
claims at most 1,000 rows, so periodic passes drain larger backlogs without
loading their record payloads. Direct loads and record-bearing listings verify
the complete record against its expiry mirrors. Malformed rows detected there
fail closed and are removed under a row lock so one row cannot block later
work.

### Database behavior

Session expiry uses wall-clock timestamps while refreshes preserve monotonic
activity. Clock skew between nodes can therefore extend a session's effective
TTL; synchronize clocks across every node using the durable store.

Database operations fail closed. The adapter limits PostgreSQL row-lock waits
to one second, individual query calls to 1.5 seconds, and transactions to three
seconds so a stalled database returns a neutral store-unavailable result before
the server's call budget. Size the Repo pool for ordinary application demand
plus concurrent MCP requests, and monitor checkout pressure and
`session_store/failure` events. The host Repo must supply `ecto_sql` and
Postgrex; this package keeps only Ecto itself as an optional dependency so
ETS-only consumers do not inherit a SQL stack.

Adapter operations that require their own row-locking transaction must run
outside caller-owned `Repo.transaction/2` blocks. Those operations reject
nested use before opening another transaction or changing transaction-local
timeouts, returning `{:error, :nested_transaction_unsupported}`. Let the MCP
server own its short session-store transaction rather than wrapping it in an
application transaction.

The table contains serialized authenticated principal and tenant bindings.
Treat it as part of the authorization trust boundary: grant the application
role only the required table/schema privileges, prevent unrelated writers, and
apply normal encrypted-backup and database audit controls. Before moving a
custom store to Ecto, confirm every persisted record is JSON-native and every
map key is a UTF-8 string; atom-keyed or otherwise BEAM-specific records are
rejected rather than coerced.

Principal and tenant bindings may contain existing atoms. Safe restoration
never creates atoms from persisted data, so every node that must use an
atom-bearing binding needs those atoms loaded already. A node where an atom is
absent treats the binding as unavailable and leaves the durable record intact;
use binary or string identities when nodes do not share the same loaded atom
set.

### Custom stores

Hosts needing another backend can implement
`AttestoMCP.Server.SessionStore` and configure:

```elixir
session_store: {MyApp.MCPSessions, store_handle},
session_namespace: "primary-mcp"
```

Records are bounded versioned maps produced by
`AttestoMCP.Server.Session.to_record/1`; adapters preserve unknown fields and
perform update/TTL/cleanup atomically. Principal and tenant bindings are
bounded BEAM terms: pids, ports, references, functions, improper lists,
non-byte-aligned bitstrings, bindings deeper than 32 levels, bindings with more
than 10,000 nodes, and encoded bindings larger than 64 KiB are rejected. Plain
data without structs is stored directly; any binding containing a struct is
converted into a struct-free canonical plain-data representation before
encoding, and the pre-decode ETF scanner refuses every map with an atom
`:__struct__` key so no struct is ever materialised from persisted bytes. When
a node encounters a record whose binding it cannot decode (such as an absent
atom or a legacy struct-encoded record from 3.15.1), it treats the session as
not found and leaves the stored row untouched until its TTL expires. The server
stops if a monitored store process is lost; adapters with non-process handles
fail closed when an operation cannot reach their backend.

Custom session-store adapters may implement the namespace-aware
`count_active/2` callback for exact server statistics and
`count_active_for_principal/3` for durable per-principal admission checks.
Shared adapters should implement `save_below_principal_limit/4` as an atomic
count-and-save operation so simultaneous admission on multiple server
processes cannot exceed the configured limit. The bundled adapters implement
all three callbacks. Adapters without them remain compatible, but their pre-existing
durable sessions are counted by materializing `list_active/1`, and their
fallback count-then-save admission is only serialized within one server
process. Adapters may also implement
the optional `list_active_keys/4` callback from
`AttestoMCP.Server.SessionStore` to support this view. It must
return only `{namespace, session_id}` keys and a cursor, never record payloads
or principal bindings. Adapters that do not implement it return
`{:error, :unsupported}`; malformed pages and adapter failures are converted to
the neutral `:session_store_unavailable` result.

### Listing active sessions

For operator tooling, `AttestoMCP.Server.API.active_session_ids/2` returns bounded,
cursor-based pages of active session IDs without loading or returning principals,
tenants, or session records:

```elixir
{:ok, %{session_ids: ids, next_cursor: cursor}} =
  AttestoMCP.Server.API.active_session_ids(MyApp.MCP, limit: 100)

next_page =
  if cursor do
    AttestoMCP.Server.API.active_session_ids(MyApp.MCP, cursor: cursor, limit: 100)
  end
```

The default page is 100 IDs and the maximum is 1,000. Pass the returned
`next_cursor` unchanged to continue; a `nil` cursor means the page is complete.
IDs are ordered lexicographically and are scoped to the server's configured
`session_namespace`. This is an operator visibility API, not a session-loading
or administration API: use the normal authenticated session operations when a
specific session must be inspected or closed. The method applies to the
session-bound revisions; the 2026 stateless transport has no server-side
session IDs to list.

## Several nodes

For multiple Erlang nodes, add `session_clustered: true` with a genuinely
shared adapter, explicit namespace, and one shared `cursor_secret` on every
server. The cursor secret must be a binary of at least 16 bytes; 32 bytes is
recommended. Startup rejects clustered session servers that omit it or use a
short value instead of silently generating a per-process secret. A
load-balanced multi-node deployment serving the session-free `2026-07-28`
transport must also configure the same explicit cursor secret on every node,
even when `session_clustered` is false, if cursors may cross nodes. Cursors bind
to final visible catalog content rather than node-local mutation history, so
peers may reach identical content through different registration histories when
the catalog and pagination context agree. Deterministic continuation assumes
all nodes use the same OTP major. Mixed-major rolling upgrades may invalidate
in-flight cursors, so clients should restart pagination across that boundary.
Requests
on any peer can load the same session, publishes fan out asynchronously once to
each live peer, and explicit session deletion or periodic expired-row cleanup
closes matching local streams on every reachable peer.

Peer catalog drift cannot reduce publisher-required scopes; drain mixed
old/new clusters rather than rely on them for resource notifications. Use a
globally unique namespace when unrelated deployments share the store or Erlang
cluster. Streams remain local processes and reopen after failover; event replay
and exactly-once delivery across a network partition are not promised.
Session-bound notification delivery reloads each live stream's session and rechecks
its authorization before enqueueing an event. Store latency and signature
verification cost are therefore part of the session-bound fanout path; size durable
backends for the expected number of concurrent session-bound streams.

Shared cursor and request-state secrets must remain consistent where callers
can move between nodes. URL approvals and webhook subscriptions have their own
stores; see [approval storage](interactive.md#approval-storage) and [running
several nodes](events.md#running-several-nodes). A DPoP replay cache shared by
every node is the host's responsibility; see [Phoenix
installation](phoenix.md#request-body-parsing-and-replay-protection).

## Request workers and exception reports

`telemetry_metadata` is a map of at most 16 bounded scalar dimensions. Reserved
protocol keys cannot be replaced. Handler spans include the registered
primitive type and exact identity; unknown wire methods are reported as
`:unknown`. `handler_task_init` runs in the request worker before the handler,
and `exception_reporter` receives a trusted exception report without copying
private details into protocol responses or Telemetry. Function, `{Module,
:function}`, and `{Module, :function, extra_args}` callback forms are
supported; a three-tuple receives the per-call arguments first and
`extra_args` after them. A three-tuple with non-empty `extra_args` requires
`config :attesto_mcp_server, host_callback_order: :call_args_first`; see
[host callback forms](registration.md#host-callback-forms).

## Telemetry

Events use the `[:attesto_mcp_server, ...]` prefix. Metadata is filtered to
protocol version, method, transport, status, duration, outcome, and opaque
correlation values. Request/auth/handler/stream/progress/subscription/task and
protocol error events are safe to attach to an application reporter. The
stable event contract is:

* `http_request` and `stdio`: `start`, `stop`, and `exception`.
* `request`, `handler`, and `stream`: `start`, `stop`, `exception`, with
  `timeout`, `open`, `close`, and `backpressure` where applicable.
* `auth/authenticate`: `start`, `stop`, and `exception` around every HTTP
  authentication.
* `auth/refusal`, `auth/policy_failure`, `auth/principal_unavailable`, `protocol/error`, `cancellation/request`,
  `cancellation/stop`, and `progress/emit` or `progress/reject`.
* `principal_binding/exception` and `context_builder/exception`.
* `mrtr/round`, `subscription/open`, `subscription/close`,
  `subscription/suppressed`, and `subscription/backpressure`.
* `event_webhook/subscription`, `event_webhook/verification`, and
  `event_webhook/delivery`, for [webhook delivery](events.md#webhook-delivery).
* `event/invalid_result`, for an [event handler result](events.md#invalid-results) the
  server refused. It is the one event that carries an `:event_id`.
* `cache/choice`, `cache/invalidation`, `session/open`, `session/close`,
  `session_store/failure`, `session_store/cleanup/start`,
  `session_store/cleanup/stop`, `client_ip/exception`, and
  `supervision/restart`.

`auth/authenticate/stop` reports the elapsed `duration`, an `outcome` from a
bounded set, the refusal's HTTP `status`, and for an authenticated request its
`binding` (`:bearer`, `:dpop`, or `:mtls`). The outcomes are `:ok`,
`:missing_credentials`, `:invalid_token`, `:token_expired`,
`:token_not_yet_valid`, `:invalid_audience`, `:invalid_issuer`,
`:sender_constraint_mismatch`, `:invalid_dpop_proof`, `:dpop_replay`,
`:dpop_nonce_required`, `:step_up_required`, `:policy_rejected`,
`:insufficient_scope`, `:unauthenticated`, `:verifier_unavailable`,
`:principal_unavailable`, `:verifier_failure`, `:principal_binding_failure`,
and `:other`. The span
covers credential verification, assign canonicalization, and the principal
binding; mount policy and route-scope decisions keep their own events. Tokens,
claims, principals, and error descriptions are never attached.

The `event_webhook` events count one each and carry an `outcome` and the event
type as `primitive_identity`; checks and deliveries also have a `duration`.
Subscription outcomes are `:created`, `:refreshed`, `:unsubscribed`, `:expired`,
`:suspended`, `:resumed`, and `:terminated`. Delivery outcomes are
`:acknowledged`, `:failed` (will be retried), `:refused` (`410` or `413`), and
`:abandoned`, with `kind` (`:event`, `:gap`, or `:terminated`) and a `reason`
such as `:http_5xx` or `:timeout`. URLs, subscription IDs, secrets, principals,
and event data are never attached.

`auth/refusal` keeps its existing `category` (`:invalid_credentials`,
`:insufficient_scope`, or `:mount_policy`) and `transport: :http` fields, and
adds privacy-safe diagnostics without changing HTTP status codes or RFC 6750
responses. When a refusal maps to the bounded diagnostic set, `reason` is one
of `:missing`, `:malformed`, `:expired`, `:audience_mismatch`,
`:issuer_mismatch`, `:revoked`, `:signature_invalid`, or `:insufficient_scope`.
`client_id` and `token_age_seconds` are attached only when cryptographic
signature verification succeeded and a later claim, revocation, or scope check
failed, and only when the verified token provides a safe single-line `client_id`
(at most 256 bytes, no control characters) or a valid non-negative `iat` (within
clock skew). Token contents, secrets, arbitrary claims, raw exceptions, and
stack traces are never attached. Refusals outside the bounded reason set (such
as DPoP proof errors or replay, sender-constraint mismatches, `not_yet_valid`,
RFC 9470 step-up challenges, non-revocation `:principal` rejections, 503
outages, verifier exceptions, and `:mount_policy` denials) omit `reason`. Do
not use `client_id` as a metric label because its cardinality is unbounded. The
sanitized value is suitable as structured telemetry metadata but is not quoted
or escaped for a textual log format; escape it for the output sink.

`auth/policy_failure` can report the `:mount_policy` category. A failed
`principal_binding` callback emits `principal_binding/exception`, and a failed
`context_builder` callback emits `context_builder/exception`; both remain
value-free and use the configured `exception_reporter` when applicable.

`auth/policy_failure` adds an exception module for rescued principal-policy failures;
it otherwise identifies the failing boundary through a safe
`principal_policy`, `mount_policy`, or `verifier` category and an atom failure
kind; it never includes the callback reason, token claims, or principal.
Both `auth/refusal` and `auth/policy_failure` retain the mount's trusted
`telemetry_metadata`, so a stable mount label can attribute failures in a host
that serves more than one MCP endpoint. Principal-policy failures and
`auth/principal_unavailable` events emitted inside the automatic AttestoPhoenix
adapter inherit the same metadata from the authentication span; router auth
configuration does not need a second copy of the mount label.

`session_store/failure` identifies the failed operation only through its bounded
`source` atom. The outcome is `unavailable`, or `corrupt_discarded` when the
bundled Ecto adapter removes a structurally corrupt persisted row so later
bounded passes can continue. Adapter reasons, session identifiers, records, and
exception text are never included.

Each periodic expiry pass emits `session_store/cleanup/start` and
`session_store/cleanup/stop`. The stop measurement contains a non-negative
`duration` for the store cleanup call and its bounded return normalization,
failure reporting, and namespace filtering; it excludes start telemetry, local
stream closing, and a clustered close broadcast. It also reports the bounded
number of sessions reaped for this server's namespace in `count` (at most
1,000); metadata reports `outcome: :success` or `outcome: :unavailable`. A
custom adapter response over 1,000 keys, or an otherwise malformed response, is
rejected as unavailable without truncating or processing any returned keys.
Adapters must batch larger backlogs across later passes. A failed pass still emits
`session_store/failure`, and the cleanup implementation adds no keys, records,
principals, tenants, or adapter error details. Explicitly configured trusted
`telemetry_metadata` remains attached to these events.

Credential, proof, request-state, baggage, private content, and arbitrary
callback values are removed before Telemetry emission.

### W3C trace context

Request `_meta` may carry `traceparent`, `tracestate`, and `baggage`. The core
syntax-validates the whole `traceparent` value; `tracestate` and `baggage` are
opaque forwarding values restricted to visible ASCII, space, and tab, so a value
containing CR, LF, another control character, or a non-ASCII byte is rejected
with `invalid_trace_context`. Each field is limited to 4096 bytes and accepted
values are passed to handlers as `context.trace_context`. Baggage is available
to the handler only; it is never included in logs or Telemetry.
