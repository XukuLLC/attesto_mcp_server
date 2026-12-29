# Subscriptions and interactive requests

A server can push notifications to a listening client, and a handler can ask
the client for user input, a model completion, or its roots before finishing.
Add these when a specific tool or client workflow needs them. For progress and
log notifications from inside a handler, see
[notifications, progress, and logging](registration.md#notifications-progress-and-logging).
For application events, see [MCP Events](events.md).

## Subscriptions

`subscriptions/listen` accepts a non-empty `notifications` object containing
the category flags `toolsListChanged`, `promptsListChanged`,
`resourcesListChanged`, and/or a `resourceSubscriptions` URI list. The listen
request ID is the subscription ID. The stream begins with
`notifications/subscriptions/acknowledged`; each later notification keeps its
actual MCP method and carries the ID under
`params._meta["io.modelcontextprotocol/subscriptionId"]`. Delivery is bounded,
filtered, and checked against the scopes captured when the subscription opens
on HTTP, stdio, and custom transports. Optional host reauthorizers run only
after that scope check. See
[subscriptions and stream delivery](authorization.md#subscriptions-and-stream-delivery)
for the scopes an open and each delivery need.

A listen stream lasts `subscription_timeout` milliseconds (default 300000,
five minutes), counted from when the listen request is dispatched.
Keepalives and notifications do not extend it. At the deadline the server
closes the subscription and sends the listen request's final response; a
client that wants further notifications opens a new listen. The deadline is
enforced once dispatch returns, so a dispatch that itself runs longer (a
slow `handler_task_init`, for example, bounded by `request_timeout`) delays
the end by that much. Set it as a server or Plug option (the Plug value
takes precedence over the server's), or pass it to `Stdio.run/2`. When a
proxy or hosting platform caps the total duration of a request, set
`subscription_timeout` below that cap, with room for the time the request
spends before and during dispatch, so the stream ends with its final
response instead of being cut off.

### Capacity

Open `subscriptions/listen` streams are not counted against `max_concurrency`
or `per_principal_concurrency` once dispatch returns, and have no separate
per-principal or global stream cap of their own. Under default settings, the
effective upper bound is `rate_limits.subscriptions` (100 opens per 60 seconds
per principal and address) multiplied by `subscription_timeout` (300 seconds),
or up to about 500 concurrent open streams per principal and address. Each open
stream retains roughly 83 KiB with a small filter and up to roughly 1.1 MiB
with a maximum filter of 128 resource URIs at 4,096 bytes each—up to roughly
550 MiB per principal and address at the default bound. Operators can lower
that ceiling by reducing `rate_limits.subscriptions` or `subscription_timeout`
and by capping concurrent connections at the HTTP server or reverse proxy.

Resource subscriptions for session-bound revisions and modern resource
filters per subscription have fixed defensive bounds of 128 unique URIs and
4,096 bytes per URI. Session-bound subscriptions are stored in the session
record and are also limited to 32,768 URI bytes in total per session; a
subscription beyond either session limit returns
`resource_subscription_limit`. Repeating an existing session-bound
subscription is idempotent, unsubscribing releases its entry, and modern
filters preserve the first occurrence of each URI. Invalid or over-limit
session-bound changes do not refresh the session idle deadline.

### Scopes on stdio and custom transports

Stdio hosts supply granted scopes through `Stdio.run/2`'s `:scopes` option or
the context map. Custom transports put the granted scope list in the dispatch
context. Direct callers of `Subscriptions.open/9` and
`Server.open_legacy_stream/7` pass the same list in the final argument. The
older compatibility arities capture an empty list and consequently receive
only notifications with no scope requirement.

## Multi-round requests

Modern tool, resource, and prompt handlers may return `{:input_required,
requests}` containing real `elicitation/create`, `sampling/createMessage`, or
`roots/list` request objects. A keyed request map preserves its unique authored
keys; the singleton and list forms receive server-assigned `input_N` keys.
The response includes `inputRequests` and an integrity-protected `requestState`.
Retry with a new JSON-RPC ID, echo the returned state, and use the actual
`inputRequests` keys for typed `inputResponses`. Keep the original method,
selected definition, arguments, application metadata, and authenticated
identity unchanged. Elicitation responses use `action` (and accepted
`content`), sampling responses use `role`, `content`, `model`, and an optional
`stopReason`, and roots responses use a `roots` array.

A valid retry with missing answers receives another `input_required` result
containing only the remaining requests. The fresh signed state preserves
validated earlier answers and the original deadline; echo the new state on
the next retry. Form accept responses reject undeclared response keys outside
`requestedSchema.properties`, and schemas accept only the flat MCP 2025-11-25 /
SEP-1330 keywords. Unknown form action or tampered, expired, reused,
or unbound state and malformed supplied answers are rejected.

On the session-bound revisions a handler asks the client directly through
`context.client_request`; see
[session-bound streams and requests](protocol.md#session-bound-streams-and-requests).

## Sampling and tool use

For `2026-07-28`, put the `sampling/createMessage` request in `inputRequests`
and read the client result from the next round's `inputResponses`. For the
session-bound revisions, call `context.client_request.("sampling/createMessage", params)`
and handle the returned `{:ok, result}` or `{:error, reason}`.

Supply `messages` and integer `maxTokens` in each sampling request. In
`2026-07-28` and `2025-11-25`, either `tools` or `toolChoice` requires a client
declaration of `"sampling" => %{"tools" => %{}}`. The same missing-capability
error applies when the client declares only `sampling`. Each tool has a `name`
and an `inputSchema` with `"type" => "object"`. `toolChoice.mode` is optional and
accepts `"auto"`, `"required"`, or `"none"`.

A sampling result carries `role`, `content`, and the selected `model`.
`stopReason` accepts `"toolUse"` and provider-specific strings. When the client
returns an assistant result with `tool_use` blocks, a host can run the tools and
send another sampling request with the previous messages, the assistant message,
and an immediately following user message. The user message contains one
`tool_result` for every tool use, matching `toolUseId` to each tool use's `id`.
Parallel tool results may appear in any order. Put text or other content for a
tool inside its `tool_result.content` array.

`2025-06-18` accepts a single text, image, or audio block in each sampling
message or result. In the two later revisions, `content` may also be an array
of blocks, and tool uses and results belong to the assistant and user roles
respectively. Resource links and embedded resources can appear inside
`tool_result.content` in those revisions.

## URL elicitations

An `elicitation/create` request with `mode: "url"` hands the client a link for
a human to open. The `2025-11-25` and `2026-07-28` revisions accept the mode;
the `2025-06-18` revision cannot carry it. The server checks only that `url`
is a string in URI form. Everything that makes the link safe to act on is the
host's job. The link must carry the operation the human is approving, by an
opaque staged-record id, never as a bare route. A bare `/confirm` link lands
the person on a page with nothing to approve, because the only copy of the
proposed action was inside the tool call that already returned. A page that
then falls back to a manual form asks the human to reconstruct an action they
never saw.

### When to gate an operation

Decide first whether an operation deserves a browser gate at all. Reaching a
protected tool already means holding an OAuth token, scoped to the capability,
resolving to a named subject that is recorded on whatever the write produces. A
second gate in a browser re-establishes none of that; it moves the human to a
worse screen to repeat an assertion the token already made. Gate operations
that are irreversible or that leave the building: publishing to a
partner-facing site, granting an outside party access, filing a legal record.
Do not gate frequent, versioned, revertible internal edits; the friction drives
people around the tool. Where a gate is warranted, stage the approval with the
helpers below so the safety properties hold by construction:

* the staged action is bound to the subject it was minted for, so the link is
  an invitation to its author rather than to whoever holds it;
* the fields the approval binds are the exact fields the call executes with;
* the record is single use and expires;
* an expired, consumed, or foreign link renders an explicit dead end, never a
  fallback form;
* staged records are swept, because they hold what the reviewer had to read.

Whether a principal can act on a browser link is a host decision. A machine
principal can legitimately receive a URL elicitation when the client relays it
to a person, and an agent acting for a person on a machine token is a valid
topology, so the library does not refuse the mode by principal type. Decide it
in the handler before staging.

### Staging an approval

`AttestoMCP.Server.API.stage_url_elicitation/5` stores a record bound to a
SHA-256 digest of a versioned `AttestoMCP.Server.InteractionOwner`: the handler's
`:principal_binding`, verified issuer, subject, client and tenant. The raw owner
is never persisted in the approval store. The record also holds the action name
and exact fields, with a TTL that defaults to ten minutes and may be set between
one second and 24 hours. It returns an opaque 256-bit ID to embed in the URL.
Fields must be a JSON object within `max_json_bytes`. Staging returns
`{:error, :principal_binding_required}` without a binding, or
`{:error, :invalid_owner}` for a nonportable or oversized owner.

Elicitation URLs pass the same validator on legacy requests and modern retries:
HTTPS, no userinfo, fragments, raw controls or whitespace, and valid authority
and percent escapes. `elicitation_allow_loopback_http: true` on the server permits
HTTP only to literal `localhost`, `127.0.0.1` and `::1`; it does not resolve DNS or
permit arbitrary HTTP hosts. This is separate from mount authentication options.
The URL must contain no secrets, personal information, or pre-authenticated
access. An opaque record ID is a locator, not a credential. The client must obtain
consent before opening it, and the browser integration must authenticate the user
independently, verify the initiating client/tenant, and protect confirmations
against CSRF. Signed continuation state is not encrypted; keep secrets out of it
and out of approval fields returned to a client.

```elixir
def publish(arguments, context) do
  fields = %{"site" => arguments["site"], "revision" => arguments["revision"]}

  case AttestoMCP.Server.API.stage_url_elicitation(
         MyApp.MCPServer,
         context,
         "publish_site",
         fields,
         ttl_ms: 600_000
       ) do
    {:ok, %{id: id}} ->
      {:input_required,
       %{
         "approve" => %{
           "method" => "elicitation/create",
           "params" => %{
             "mode" => "url",
             "message" => "Approve publishing #{fields["site"]} at #{fields["revision"]}.",
             "url" => "https://app.example/approvals/#{id}"
           }
         }
       }}

    {:error, reason} ->
      {:error, reason}
  end
end
```

### The approval page

The approval page resolves the record with the identity the browser session
established, renders the staged action and fields for review, and consumes the
record only when the person confirms. The action then runs with the fields
returned by `consume_url_elicitation/3`, never with values taken from the
browser request. `resolve_url_elicitation/3` is read-only and returns
`{:error, :foreign}` before revealing anything when the identity does not
match; `{:error, :consumed}`, `{:error, :expired}`, and `{:error, :not_found}`
(unknown or malformed id) are the other dead ends. Render each as a terminal
message. `consume_url_elicitation/3` is atomic: under concurrent confirmations
exactly one succeeds and the rest see `{:error, :consumed}`.

```elixir
def show(conn, %{"id" => id}) do
  owner = AttestoMCP.Server.InteractionOwner.from_context(conn.assigns.verified_mcp_owner_context)

  case AttestoMCP.Server.API.resolve_url_elicitation(MyApp.MCPServer, id, owner) do
    {:ok, %{action: action, fields: fields}} -> render(conn, :review, action: action, fields: fields)
    {:error, reason} -> render(conn, :dead_end, reason: reason)
  end
end

def confirm(conn, %{"id" => id}) do
  owner = AttestoMCP.Server.InteractionOwner.from_context(conn.assigns.verified_mcp_owner_context)

  case AttestoMCP.Server.API.consume_url_elicitation(MyApp.MCPServer, id, owner) do
    {:ok, %{action: "publish_site", fields: fields}} -> MyApp.Publishing.run(fields)
    {:error, reason} -> render(conn, :dead_end, reason: reason)
  end
end
```

`verified_mcp_owner_context` is supplied by the host's authentication integration,
not by this library. It must contain the same `principal_binding`, `issuer`,
`subject`, `client_id`, and `tenant` as the initiating context. If it contains
verified `attesto_mcp_claims`, `iss`, `sub`, and `client_id` come from those claims.
These must describe the initiating OAuth client, not a different browser client.
Never copy identity fields from the URL or trust client-provided display metadata.
A bare principal binding matches only records staged without additional fields.

### Approval storage

Records live in the server's `url_elicitation_store`. The default is an
in-process store owned by the server, suitable for a single node. It defaults
to at most 10,000 live records and 64 MiB of approximate external-term data;
configure those bounds with `url_elicitation_max_entries:` and
`url_elicitation_max_bytes:`. When either limit is reached, staging fails
closed instead of evicting an unexpired approval. Before reporting capacity,
the store synchronously scans at most its configured entry bound and reclaims
as many expired records as the new record needs; periodic cleanup remains
limited to 1,000 records per sweep. These options apply only to the built-in
store. Clustered deployments configure
`url_elicitation_store: {AttestoMCP.Server.UrlElicitationStore.Ecto, store}`
with a handle from `AttestoMCP.Server.UrlElicitationStore.Ecto.new/1`
(`repo:`, `namespace:` matching `session_namespace`, optional
`schema_prefix:`). `mix attesto_mcp_server.gen.migration` generates the
`attesto_mcp_url_elicitations` migration alongside the session table, and an
existing host that reruns the task receives only the missing file. Expired
records are swept on the server's periodic cleanup tick, reported by the
`[:attesto_mcp_server, :url_elicitation_store, :cleanup]` start and stop
events; a failing store emits
`[:attesto_mcp_server, :url_elicitation_store, :failure]` and never affects
tool results.
