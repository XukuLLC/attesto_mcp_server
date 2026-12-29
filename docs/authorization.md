# Scopes and authorization

A protected HTTP request passes these checks in order. Each one can only
narrow access.

| Check | Configured by | Failure |
| --- | --- | --- |
| Token, audience, sender constraint, revocation, principal | The mount's `auth` options ([HTTP transport](http.md)) | 401 |
| Mount policy | The Plug's `authorize` callback | Neutral 403 |
| Method scopes | `scope_map` and `default_scopes` | 403 `insufficient_scope` |
| Definition scopes through the Attesto boundary | The Plug's opt-in `scope_policy` | Unknown-definition result |
| Definition scopes | `required_scopes` and `alternative_scope_sets` | Definition hidden or unknown |
| Business rule | The definition's `authorize` callback | Definition hidden or unknown |

Stdio and custom transports have no token: the trusted launcher supplies the
principal and granted scopes, and the definition checks apply unchanged.

## Method scopes

`scopes_supported` is the public scope list MCP clients request for a mount.
`default_scopes` is the scope set enforced for protected operations without an
explicit method override. Keep both aligned with grants the application's
authorization server can issue.

Without host configuration, the HTTP defaults are:

| Operation | Default scope |
| --- | --- |
| List tools | `mcp:tools:read` |
| Call tools | `mcp:tools:call` |
| List or read resources | `mcp:resources:read` |
| List or retrieve prompts | `mcp:prompts:read` |

The server `scope_map` is the default policy; an explicit Plug `scope_map`
replaces it for HTTP, and the effective map is used both by the prepared
AttestoMCP authorization boundary and by protocol dispatch. There is no second
implicit scope source. Non-empty entries override method defaults; absent or
empty entries use `default_scopes` when configured and otherwise retain the
fail-closed HTTP defaults. For `completion/complete`, one explicit method
entry governs both prompt and resource references; without it,
`default_scopes` applies when configured and otherwise each reference uses its
category read scope.

The map accepts only the request methods the server implements:
`server/discover`, `initialize`, `ping`, `logging/setLevel`, `tools/list`,
`tools/call`, `resources/list`, `resources/templates/list`, `resources/read`,
`resources/subscribe`, `resources/unsubscribe`, `prompts/list`, `prompts/get`,
`completion/complete`, `subscriptions/listen`, `skills/list`, `skills/get`,
`events/list`, `events/poll`, `events/stream`, `events/subscribe`, and
`events/unsubscribe`. Notification names, task methods, and atom keys are
rejected. So are [extension methods](extensions.md#extension-methods), whose
scopes come from their registration. Each method has at most 128 unique
scopes, each scope is at most 256 bytes, and per-method and aggregate byte
limits are enforced during initialization.

With the Phoenix installer's generated routes, set `scopes_supported` on both
the metadata forward and the MCP forward, and `default_scopes` on the MCP
forward. With `--reuse-metadata-route`, AttestoPhoenix owns the public
metadata, so configure its advertised scopes there and the enforcement
defaults on the MCP forward. Which scopes a 401 challenge advertises is a
separate setting; see [challenge scopes](http.md#challenge-scopes).

## Definition scopes and callbacks

Every tool, resource, resource template, prompt, and completion definition may
include an `authorize` callback. It accepts any of these forms:

```elixir
authorize: fn context -> context.principal == "operator" end
authorize: {MyApp.MCPPolicy, :allowed?}
authorize: {MyApp.MCPPolicy, :allowed?, [:reports]}
```

The callback receives the authenticated base context from which the handler
context is built. Handlers additionally receive `primitive_type` and
`primitive_identity`; `authorize` does not, so encode definition-specific input
in the MFA `extra_args` when a shared policy module needs it. For the MFA
forms, the base context comes first and `extra_args` follow it; see
[host callback forms](registration.md#host-callback-forms). On HTTP, it
includes the package-owned principal, tenant, scopes, claims, and sender data;
when `context_builder` is configured, its result is available as
`context.host_context` too.

This callback controls all catalog results (`tools/list`, `resources/list`,
`resources/templates/list`, and `prompts/list`) and all definition lookups
(`tools/call`, `resources/read`, `prompts/get`, and
`completion/complete`); it does not filter `resources/subscribe` or
resource-update notification delivery (see
[subscriptions](#subscriptions-and-stream-delivery)). A literal `true` permits the definition. `false`, any
other return value, or a raise, throw, or exit denies it. Catalog methods omit
a denied definition. Lookup methods return the same method-specific unknown
result as an unregistered definition, including across modern and session-bound
protocol revisions, and never invoke its handler. Callback failures are
intentionally converted to denial and are not sent to `exception_reporter`.

For HTTP, authentication and the effective transport scope check occur before
protocol dispatch. Definition `required_scopes` are then checked before
`authorize`; if those scopes are missing, the callback is not invoked. For the
five methods explicitly mapped by an opt-in `scope_policy`, that policy also
has to permit the definition and runs before the local `required_scopes` and
`authorize` checks. Use `required_scopes` and `scope_policy` for grantable
Attesto scopes. Use `authorize` for host business rules that need the
authenticated context or `context.host_context`. When they are combined, every
applicable check must permit access.

### Alternative scope sets

`alternative_scope_sets` adds bounded alternatives to the primary all-of
`required_scopes` clause. Any one complete clause permits the definition; a
partial clause never does. For example:

```elixir
required_scopes: ["documents.read"],
alternative_scope_sets: [
  ["documents.admin"],
  ["workspace.read", "documents.execute"]
]
```

The primary clause must be non-empty when alternatives are present. Each
alternative is non-empty and duplicate-free, and clauses that differ only by
member order are duplicates. Registration accepts at most seven alternatives,
128 total scope memberships across all clauses, 8,192 aggregate scope bytes,
and 256 bytes per scope. Catalog filtering, selected lookups, templates,
subscription scope snapshots, and both protocol eras use the same clauses.
`authorize` is called once only after a clause succeeds. RFC 9728
`scopes_supported` remains host-configured, so advertise the meaningful narrow
scope clients should normally request rather than automatically exposing every
alternative.

## Definition-scoped HTTP policy

For hosts that issue definition scopes instead of generic method grants, add an
explicit Plug-only `scope_policy`:

```elixir
scope_policy: %{
  "tools/list" => :visible_definitions,
  "tools/call" => :selected_definition,
  "resources/list" => :visible_definitions,
  "resources/templates/list" => :visible_definitions,
  "resources/read" => :selected_definition
}
```

Visible-definition methods filter catalogs through each definition's required
scopes and authorization callback. Selected-definition methods resolve the
requested tool, exact static resource, or first matching URI template before
authorizing that definition through the prepared Attesto boundary; denial is
the normal neutral unknown result and cannot invoke a handler or consume an
MRTR retry state. For `resources/read` in both default mode and
`:selected_definition` mode, registered static URIs and request URIs are
normalized per RFC 3986 section 6.2.2 (decoding percent-encoded unreserved
characters, uppercasing remaining percent-encoding hex digits, lowercasing the
scheme, and refusing malformed percent-encoding) before static lookup and
template matching, and an exact static match shadows templates even when the
caller is denied access to that static resource. A static resource also shadows
a template that would resolve the request to the same variables as the static
resource's own URI, such as `a%40b` for `a@b`. The policy is opt-in and only supports the five methods
shown. Omitted policy retains generic method scopes, empty `scope_map` entries
retain their documented defaults, and a policy method cannot overlap
`scope_map` even with an empty list. An explicit Plug `scope_map` replaces the
server map; the effective map is checked again at request time for named or
restarted servers. A definition with `required_scopes: []` is authenticated-only
only on an explicitly policy-mapped method; defaults and empty-map methods keep
requiring their generic scope.

## Mount authorization

Use the HTTP Plug's `authorize` option for one business-policy gate covering an
entire mount:

```elixir
forward "/mcp/admin", AttestoMCP.Server.Plug,
  server: MyApp.AdminMCP,
  path: "/mcp/admin",
  auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
  principal_binding: {MyApp.MCPIdentity, :binding},
  authorize: {MyApp.MCPPolicy, :admin_mount?},
  resource: "/mcp/admin",
  base_url: "https://mcp.example.com"

defmodule MyApp.MCPPolicy do
  def admin_mount?(context), do: context.principal.role == :admin
end
```

The callback accepts a one-argument function, `{module, function}`, or
`{module, function, extra_args}`; the context comes first and `extra_args`
follow it.
It receives the authenticated base context, including the complete principal,
stable principal binding, tenant, scopes, claims, sender information, and
`host_context` when a `context_builder` is configured. Only literal `true`
permits access. Every other return and every raise, throw, or exit produces the
same plain 403 response without a `WWW-Authenticate` challenge or policy
details.

This gate runs once on each authenticated POST, GET, and DELETE leg, before a
POST body is read and before protocol dispatch. Invalid credentials still stop
at authentication and never invoke it. Because the request body has not been
classified yet, the callback does not receive an MCP method or its arguments;
use `scope_map`, `scope_policy`, and per-definition authorization for those
decisions. When both `context_builder` and mount authorization are configured,
the built context is cached and reused for dispatch, so each callback runs only
once. Metadata discovery is public and does not run the mount policy.

For streams and subscriptions, this policy governs the authenticated opening
leg. Delivery reauthorization continues to check the captured binding, tenant,
sender, and scopes; a later business-policy change takes effect on the next
request or reconnect.

## Subscriptions and stream delivery

Subscriptions are outside the `scope_policy` map and outside the definition
`authorize` contract. Opening a modern `subscriptions/listen` stream over
protected HTTP requires:

- with no non-empty `scope_map["subscriptions/listen"]` entry, the configured
  `default_scopes`, or without host defaults the generic category scopes of
  the requested notifications;
- with a non-empty entry, the requested generic category scopes plus that
  entry.

`subscription_scopes` are added in both cases. Modern delivery reauthorizes
the captured principal and tenant with that opening union plus the
notification's own requirements; resource updates also require the generic
resource read scope and any matched definition scopes. Session-bound delivery
reauthorizes catalog events with their generic category scope;
resource-update notifications also require any matched definition scopes.

Establishment does not consult a resource definition's `authorize`, and
delivery reauthorization checks the captured identity, sender binding,
applicable scopes, any matched resource definition scopes, and the configured
authentication `:principal` callback. It does not invoke a definition's
`authorize` callback, so do not rely on that callback to suppress subscription
updates.

### Reauthorization on each delivery

Per-delivery subscription reauthorization uses an executable
`%Attesto.Config{}` through `auth: [config: ...]`. It calls
`Attesto.Token.verify/3` directly to re-verify the captured access token's
validity, audience, sender binding, applicable scopes, and any matched
resource definition scopes before modern or session-bound
subscription-notification delivery. A custom `:verify` callback in the `:auth`
options runs only when the HTTP request or stream opens and is not called per
delivery.

When `:verify` is used, the authentication plug checks the returned claims for
sender confirmation only and does not re-check the `aud` claim, so a callback
that returns claims bearing another service's `aud` passes. The callback is
handed `:trusted_audiences` in its options and must check the token's audience
against that list.

Comparisons with the opening token actor, principal binding, and tenant
preserve the authenticated stream's ownership snapshot, including session-bound
GET SSE streams when selecting a live stream for server-initiated requests.
When `:principal` is configured, the server invokes it again with the freshly
verified claims and the established sender context before each matching event.
Put token revocation and live subject checks in `:principal` rather than in
`:verify` so they apply to every delivery on open streams. The Phoenix
integration therefore rechecks token revocation and reloads the principal for
every delivery. Keep those lookups indexed and bounded; rejection, an invalid
return, or a callback failure suppresses the event. Mount authorization still
runs only when the stream is authenticated.
