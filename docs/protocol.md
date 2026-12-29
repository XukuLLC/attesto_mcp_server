# Protocol revisions and transports

## Supported revisions

Only three frozen versions are accepted: `2026-07-28` for modern discovery and
per-request metadata, plus `2025-11-25` and `2025-06-18` for the negotiated,
session-bound lifecycle.

Hosts may narrow that set with the server `protocol_versions` option. It must
be a non-empty subset of those revisions. An HTTP session is bound to the
revision selected by `initialize`. Clients must send that revision in the
`Mcp-Protocol-Version` header on later POST, GET, and DELETE requests. For
backward compatibility, the server uses its authenticated session binding when
the header is absent; an invalid or changed value fails closed.

A session-bound `initialize` that requests a revision the server does not
enable is answered with the newest enabled session-bound revision, as the MCP
lifecycle requires and recommends; the client then decides whether to continue.
A `2024-11-05` or `2025-03-26` client gets `2025-11-25`, or `2025-06-18` when
`protocol_versions` enables only that revision. The session is bound to the
negotiated revision, and client capabilities are validated against it.
Negotiation never selects `2026-07-28`: an `initialize` naming it, a modern
metadata envelope, and an unsupported `Mcp-Protocol-Version` header are
rejected. When `protocol_versions` enables no session-bound revision,
`initialize` is rejected.

Modern discovery reports every revision the server supports. A client choosing
`2026-07-28` continues with per-request metadata. A client choosing either
earlier revision must open the dated `initialize`/`notifications/initialized`
flow; a modern metadata envelope cannot carry a session-bound revision.

Revision-specific output is filtered before it reaches the client.
`2025-06-18` catalogs, resource content, and implementation identity omit the
later `icons` field, and its tool schemas never receive an exported `$schema`. That
revision cannot send an explicit elicitation `mode` or sampling
`tools`/`toolChoice` fields; form elicitation remains available by omitting
`mode`. A server-side attempt to use one of those later fields returns
`{:error, :unsupported}`.

For session-bound requests, handler context exposes the session's exact negotiated
revision as `context.protocol_version`. This is `2025-11-25` or `2025-06-18`,
not a generic marker, so handlers can make revision-aware decisions
without re-reading transport headers.

## Request shape per revision

Modern requests carry `_meta.io.modelcontextprotocol/protocolVersion` and
`clientCapabilities` per request and use POST-only request-scoped responses.
`_meta` must be a JSON object when present; non-object values return a
correlated protocol error without terminating the transport.
Host-published catalog notifications accept only `type` and optional object
`_meta`; resource-update notifications additionally require a valid `uri`.
Unknown fields and malformed metadata are rejected before either delivery
path.
The earlier, session-bound `2025-11-25` and `2025-06-18` revisions start with
`initialize`, then `notifications/initialized`, and may use an expiring principal-bound
`Mcp-Session-Id`. The server echoes and retains the exact accepted revision;
modern requests never use one of these sessions.

HTTP requests on `2026-07-28` also mirror routing fields into headers; see
[mirror headers](http.md#mirror-headers-on-2026-07-28).

### JSON-RPC decoding

The JSON-RPC decoder rejects batches, invalid UTF-8, fractional/null IDs,
oversized or over-deep messages, and malformed response objects. Duplicate
JSON member names are outside this package's accepted protocol contract; the
decoder delegates their handling to Jason and does not promise an ordering
policy. Producers must not send duplicates; hosts requiring rejection should
reject those bytes before dispatch.

## Session-bound streams and requests

Session-bound GET is a standing incremental SSE stream with bounded keepalive and
session-owner delivery. DELETE closes the authenticated session and its
streams. Clustered mode coordinates live peers but does not replicate stream
processes or event history. Last-Event-ID resumption is not supported; a
Last-Event-ID GET is rejected rather than replayed.

Session-bound initialization advertises the server's `resources.subscribe` capability;
clients do not need to self-declare that server capability. After
`notifications/initialized`, negotiated `sampling`, `elicitation`, and `roots`
client capabilities permit corresponding server-originated requests on the
SSE/stdio route, with typed JSON-RPC responses correlated to the waiting
handler. During HTTP connection startup, a server-originated request waits for
the session's owned standing stream for at most one second or the configured
client-request timeout, whichever is shorter; it then fails closed as not
ready.

### Rejecting an initialization

Hosts may provide `initialize_callback: fn context, params -> :ok end` to
reject session-bound initialization before negotiated state is committed. Callback
exceptions and arbitrary rejection terms are converted to a generic correlated
JSON-RPC internal error; no callback reason is sent to clients, and the Plug
endpoint remains available for later requests. The callback runs after version
negotiation, and `params["protocolVersion"]` is the revision the client
requested, which can differ from the negotiated one.

## Tasks

The optional modern and session-bound task profiles are disabled in this release. No
task capability is advertised, modern `tasks/*` methods return
method-not-found, the `legacy_tasks` opt-in is ignored, and the supervised task
boundary fails closed. The `modern_tasks` and `legacy_tasks` options cannot
enable the incomplete in-memory implementation; a future release must provide
a durable store contract before advertising either profile.

## Stdio

`AttestoMCP.Server.Stdio.run/2` serves a registered server over
newline-delimited JSON-RPC on stdin and stdout. The launcher supplies a
trusted `context`: it represents the local launcher's identity and
permissions and is not populated from an OAuth bearer token. The
[setup guide](setup.md#use-stdio-for-a-local-client) has a first request.

`elixir examples/stdio.exs` launches the line-delimited adapter with no
credentials embedded. During cold installation it temporarily assigns Mix's
group leader to standard error (and also uses `Mix.Shell.Quiet` with
`verbose: false`), then restores the protocol stdout before starting the
adapter. Compilation and dependency diagnostics therefore stay off stdout;
stdout
contains protocol frames only. The preferred modern 2026 flow uses discovery and
per-request `_meta` protocol-version/capability metadata; it does not send an
`initialize` request. The adapter also accepts the `2025-11-25` and
`2025-06-18` session-bound initialize/initialized flows on stdin, writes only compact
JSON-RPC messages to stdout, and exits on EOF. Its default bounded frame limit
is 64,000 bytes; larger limits must be explicit. A host may instead call
`AttestoMCP.Server.Stdio.run/2` with its own supervised server and context.
`AttestoMCP.Server.Stdio.main/1` accepts the adapter-only identity, input,
server-request, and EOF controls too; it removes those controls before starting
the owned server so core unknown-option validation stays strict. `run/2` returns
one of these startup error tuples: `{:error, :session_store_unavailable}`,
`{:error, :nonportable_binding}`, `{:error, :binding_too_large}`,
`{:error, :record_too_large}`, or `{:error, :session_limit}`. `main/1` stops its owned server after the
adapter exits and raises for a startup failure so an executable wrapper cannot
silently report a successful exit.

### Admission and slow output

The reader has a one-frame credit window. It waits for dispatch admission or
rejection, including any immediate output write, before reading another frame.
Oversized-frame notices use the same credit. A stopped or failed dispatcher ends
a reader waiting for credit. Slow stdout propagates backpressure to stdin instead
of accumulating a mailbox of input frames. Input callbacks must honor the
configured frame bound themselves; the built-in reader already does so.

At most `max_queue` (default 128) dispatcher workers are pending. When full,
requests receive `invalid_params` with reason `concurrency_limit`; ordinary
notifications are dropped. Client responses and cancellation notifications are
still routed so existing work can finish. Server concurrency, request deadlines,
notification queue budgets, rate limits, and output budgets remain independent.
