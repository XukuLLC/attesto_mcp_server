# HTTP transport and authentication

`AttestoMCP.Server.Plug` is the Streamable HTTP endpoint. It is an ordinary
Plug: Phoenix is optional, and the package depends on Plug rather than on a
particular HTTP server. This guide covers mounting it by hand, its `auth`
options, and the HTTP contract clients follow. A Phoenix application that
already runs `attesto_phoenix` can let the
[installer](phoenix.md) write this wiring.

## What the host supplies

| Piece | Responsibility |
| --- | --- |
| `AttestoMCP.Server` and registrations | Supervise the server and restore its catalog at startup. |
| `AttestoMCP.Server.Plug` | Mount `/mcp` with an executable Attesto configuration and a pinned public resource identifier. |
| OAuth protected-resource metadata | Publish the canonical resource, authorization server, and supported scopes for client discovery (RFC 9728). |
| HTTP adapter and proxy configuration | Serve the Plug, normalize trusted proxy information, and preserve authentication before body parsing. |

The token issuer and verifier must agree on the signing keys, issuer,
canonical MCP resource audience, principal kinds, and scopes. Setting an
issuer URL alone does not supply a token verifier, and an HTTP adapter does
not provide an OAuth authorization server.

## Mounting the Plug

Declare the HTTP server as a host dependency. Bandit is the adapter the
package's examples and tests use:

```elixir
defp deps do
  [
    {:attesto_mcp_server, "~> 3.22"},
    {:bandit, ">= 1.16.0 and < 2.0.0"}
  ]
end
```

Start the supervised MCP server before its HTTP adapter, register the
application's catalog, and pass the host's `Attesto.Config` to the Plug's
`auth` options:

```elixir
{:ok, server} = AttestoMCP.Server.start_link(name: MyApp.MCP)

plug =
  {AttestoMCP.Server.Plug,
   server: server,
   path: "/mcp",
   auth: [
     config: &MyApp.MCP.attesto_config/0,
     resource: "https://mcp.example.com/mcp"
   ]}

{:ok, _pid} = Bandit.start_link(plug: plug, scheme: :http, port: 4000)
```

[`examples/bandit.exs`](https://github.com/XukuLLC/attesto_mcp_server/blob/main/examples/bandit.exs)
is a runnable credential-free listener: from a repository checkout,
`elixir examples/bandit.exs` registers an echo tool and starts with an empty
static keystore, so protected requests return 401 until the host supplies a
matching issuer configuration and token. The
[Livebook](../examples/attesto_mcp_server.livemd) is the authenticated
example: it creates an issuer, registers a tool, obtains a token, and makes
authenticated requests.

Use TLS at the deployment edge, pin `base_url`/`origin` when a reverse proxy
terminates TLS, and configure trusted proxy normalization before the Plug.
Keep the mount outside browser-session and CSRF pipelines, and make sure no
host body parser reads an MCP request before the Plug authenticates it.

## Authentication options

The `auth` options enter the approved `AttestoMCP.Plug.ProtectResource` boundary
before body decoding on every protected POST/GET/DELETE leg. Its prepared
dynamic authorization step receives the route/filter scope union after bounded
POST decoding; Attesto owns token, DPoP, mTLS, RFC 9728 challenges, and scope
algebra. Configure an
issuer/resource verifier, `resource: "/mcp"` (or a canonical resource
identifier), `resource_metadata_url` only when explicitly pinned, and DPoP
replay/nonce plus mTLS DER callbacks when used by the deployment. Hosts using
the explicit callback path can also provide a `:principal` callback for
principal availability and access-token revocation policy. The metadata
endpoint is public; protected POST/GET/DELETE traffic is not.

An `auth` list with an `issuer:` and no verifier configuration is
metadata-only: it serves RFC 9728 metadata, and protected traffic fails closed
until the host supplies an executable Attesto configuration. A mount that
verifies tokens (`config:` or a dynamic verifier) with DPoP enabled also needs
an origin or URL pin: `:base_url`, `:origin`, `:htu`, or
`allow_dynamic_origin: true` with non-empty `:allowed_hosts`.

The package calls the public `AttestoMCP.Plug.ProtectResource` `prepare/1`,
`authenticate/2`, and `authorize/3` contract directly and shares the Origin
check with `AttestoMCP.Plug.Authenticate.origin_allowed?/2`.

[Reauthorization on each delivery](authorization.md#reauthorization-on-each-delivery)
describes which of these options run again while a stream is open.

### Trusted audiences

When a trusted reverse gateway substitutes its own RFC 8707 resource identifier,
keep `:resource` pinned to the canonical public endpoint and configure the exact
accepted identifiers through Attesto core's `:trusted_audiences` policy:

```elixir
auth: [
  config: &MyApp.MCP.attesto_config/0,
  resource: "https://mcp.example.com/mcp",
  trusted_audiences: [
    "https://mcp.example.com/mcp",
    "https://gateway.example.net/proxy/mcp"
  ]
]
```

The canonical resource continues to drive protected-resource metadata and
authentication challenges. The explicit list replaces single-resource audience
verification, including subscription reauthorization, so include the canonical
identifier when direct clients should remain valid. Every unlisted audience is
rejected.

### Runtime-resolved options

For advanced runtime integration, `:auth` may be an external zero-arity
function or an MFA whose arguments are portable compile-time literals. The
resolver must return a keyword list. It may supply the canonical absolute
`:resource`/`:resource_audience` or `:base_url`/`:origin` after runtime
configuration has loaded. The value is validated on every applicable request:
its path must exactly match the mounted Plug path, paired resource and origin
values must agree, and only an `http` or `https` URL without user information,
query, or fragment is accepted. The same resolved identifier drives RFC 9728
metadata and token-audience verification. A static top-level pin remains
supported and cannot conflict with a resolver result. Runtime results cannot
replace the mounted resource path or canonical assign keys, and cannot enable
non-header bearer-token locations. Resolution failure produces a generic 500
response. `allow_dynamic_origin` remains only for explicitly local development;
do not derive a production audience from an untrusted request Host header.
In that mode the Plug answers only requests whose `Host` is in
`:allowed_hosts` (default `localhost`, `127.0.0.1`, and `::1`, with or without
a port) and returns `403 forbidden host` for any other, so a browser page whose
DNS name was rebound to the loopback address cannot reach a local server.

### Browser origins

List additional trusted browser origins in `auth: [allowed_origins: [...]]`
alongside the verifier options, or return the list from the `:auth` resolver.
Each entry is an HTTP(S) origin with an optional port. The Plug validates
static entries at init and resolver entries when resolving the options. It
normalizes configured and request origins before comparison. The Host
allowlist still applies in dynamic-origin mode.

### Assign keys

Static `:auth` options may select distinct, non-nil, non-boolean atom keys for
`:claims_key`, `:context_key`, `:principal_key`, `:scopes_key`, and
`:sender_key`, provided a custom key does not reuse a different package-owned
canonical key. These configured slots and their canonical aliases belong to
the authentication boundary: it clears them before verification and
repopulates them only from the verified result. Do not use those assign names
for unrelated upstream state.

### Challenge scopes

Built-in 401 challenges omit `scope` by default. Clients following the MCP
scope selection strategy then request every entry in `scopes_supported`
from Protected Resource Metadata.
[MCP 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-selection-strategy)
and [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#scope-selection-strategy).

Set `:challenge_scopes` in `:auth` to a list of RFC 6749 §3.3 scope tokens or
a one-arity function that receives the connection and returns that list.
An empty list, an invalid callback result, or a callback failure omits `scope`.
A host's `:www_authenticate` callback controls the entire challenge.

Set `auth: [challenge_scopes: &AttestoMCP.Server.Plug.method_challenge_scopes/1]`
to advertise the scopes of a recognized 2026-07-28 `Mcp-Method`.
Legacy requests and requests without a valid method selection use the
`initialize` scopes. Definition-scoped methods omit `scope`. Clients that
request exactly the hint receive only the method's minimum. On a server that
filters listings by scope, they cannot see hidden tools and receive no
`403 insufficient_scope` for them to trigger step-up authorization.

### DPoP-only mounts

Set `dpop_bound_access_tokens_required: true` in `:auth` when the entire MCP
mount must refuse Bearer presentation. The mount then requires a DPoP-bound
access token and proof for every request and returns a DPoP challenge listing
the algorithms accepted by its effective classical or post-quantum policy.
Configure the shared `replay_check`; DPoP-only mode retains the normal replay
protection requirement.

### DPoP target URI

A DPoP proof signs the URI of the request it was made for (`htu`, RFC 9449
§4.3), and the boundary compares it with the URI it computes for the request.
If that URI follows the request `Host`, a server that answers more than one
`Host` accepts a DPoP-bound token together with a proof made for another
server. `AttestoMCP.Plug.Authenticate` chooses the URI in this order:

1. an `:htu` callback in the `auth` options, unchanged;
2. the mount's pinned origin (`base_url`/`origin`, or the origin of an
   absolute `resource`) followed by the request path.

Every mount pins its origin, so the static `auth: [config: ...]` path pins
the `htu` with no additional configuration. With `allow_dynamic_origin: true`
the origin is the request's own, so the `htu`
follows the request `Host`; `:allowed_hosts` bounds which hosts are answered.

On the AttestoPhoenix path
(`auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]}`),
the derived options always carry AttestoPhoenix's `:htu` callback. It counts
as step 1, so the mount's `base_url` does not choose the `htu` there. The
callback uses AttestoPhoenix's own configuration: its `:htu` when set, else
`:resource_origin` followed by the request path, else the request `Host`
(or the forwarded host from a peer in `:trusted_proxies`). Pin it with one value, the same origin as the mount's
`base_url`:

```elixir
config :my_app, AttestoPhoenix.Config,
  resource_origin: "https://mcp.example.com"
```

`:resource_origin` applies to every protected resource of that AttestoPhoenix
configuration, including its bundled UserInfo and credential endpoints. When
those are served on another origin than the MCP mount, or with an
`attesto_phoenix` release that predates `:resource_origin`, set AttestoPhoenix's
`:htu` callback instead, built from configured origins:

```elixir
config :my_app, AttestoPhoenix.Config,
  htu: {MyApp.MCP, :dpop_htu}

# in MyApp.MCP
def dpop_htu(%Plug.Conn{request_path: "/mcp"}), do: "https://mcp.example.com/mcp"

# nil keeps AttestoPhoenix's own derivation for its other endpoints.
def dpop_htu(_conn), do: nil
```

## Principal binding

The principal the authentication boundary returns is the identity used for
ownership, session and subscription isolation, cursors, and rate and
concurrency accounting. Struct principals work without configuration: at the
session-store boundary, any struct-bearing binding is converted into a
struct-free canonical plain-data form for persistence and comparison, while
handlers still receive the original struct in `context.principal` and
`context.principal_binding`.

For a loaded struct or any value whose fields can differ between loads (such
as timestamps or preloaded associations), or one that contains personal data,
configure the Plug's `principal_binding` callback. It receives the loaded
principal and returns a small stable identity term directly:

```elixir
forward "/mcp", AttestoMCP.Server.Plug,
  server: MyApp.MCP,
  path: "/mcp",
  auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
  principal_binding: {MyApp.MCPIdentity, :binding},
  resource: "/mcp",
  base_url: "https://mcp.example.com"

defmodule MyApp.MCPIdentity do
  def binding(%MyApp.Accounts.User{id: id}), do: {:user, id}
end
```

Anonymous one-argument functions and `{module, function, extra_args}` MFAs are
also supported; the principal comes first and `extra_args` follow it. The
return is not an `{:ok, value}` wrapper: it is the binding itself. It must be
non-nil, portable, and at most 64 KiB in its encoded form. Prefer a small
opaque identifier without profile data or other PII. Invalid returns and
callback failures stop the request with a generic internal error before a POST
body is read. The derived value is available to handlers as
`context.principal_binding`; the complete principal is not replaced.

The durable record format is version 1. HTTP sessions bind to a complete
`AttestoMCP.Server.InteractionOwner` in the existing `"principal"` field (the
custom or default binding plus verified issuer, subject, OAuth client and
tenant), encoded in the store as struct-free canonical plain data so no struct
is ever decoded from session-store bytes. Restored `%AttestoMCP.Server.Session{}`
records carry that struct-free comparison value in `session.principal`, while
handlers still receive the original loaded principal and the separate custom
binding. Modern continuation tokens and URL approvals also use the complete
owner. See [the migration notes](migration.md#rolling-deploy-from-3151-struct-free-session-bindings)
for rolling-deploy details.

## Application context

HTTP hosts may derive application context after authentication with the Plug's
`context_builder` option:

```elixir
context_builder: fn conn ->
  %{request_id: Plug.Conn.get_req_header(conn, "x-request-id") |> List.first()}
end
```

The map is exposed only as `context.host_context`. Returning anything else or
raising prevents handler invocation.

## Streaming tool responses

Plug-only streaming selection is explicit and validated at
`AttestoMCP.Server.Plug.init/1`:
`stream_tools: ["tool_name"]` enables request-scoped SSE for those tool calls,
while `stream_all_tools: true` enables it for every tool call. Names must be
unique strings and the all-tools flag must be boolean; malformed values fail
at startup rather than during a request. These options are intended for hosts
whose tools produce progress or server notifications. Subscriptions and calls
with a caller progress token remain streaming regardless of this selection.

On `2026-07-28` such a response opens at its first message or keepalive
(`stream_keepalive_ms`). An error the handler returns before either, such as a
missing client capability (`-32021`), is sent as JSON with the HTTP status it
has without streaming, as that revision requires. `2025-11-25` and
`2025-06-18` responses open before the handler runs.

## Mirror headers on 2026-07-28

The session-free `2026-07-28` transport mirrors routing fields into bounded
HTTP headers and requires them to agree with the decoded JSON-RPC request.
Header names are case-insensitive, but each required header must occur exactly
once.

| Header | `2026-07-28` | `2025-11-25` and `2025-06-18` |
| --- | --- | --- |
| `Mcp-Protocol-Version` | Required on every POST and equal to `params._meta["io.modelcontextprotocol/protocolVersion"]`. | During initialization it may be omitted; when present, it must be an enabled session-bound revision. After negotiation the protocol requires it on POST, GET, and DELETE, and it must match the session revision. The server accepts omission only for backward compatibility. |
| `Mcp-Method` | Required on every POST and equal to the JSON-RPC `method`. | Not required. |
| `Mcp-Name` | Required for the selected values listed below and equal to the corresponding body value. | Not required by the mirror contract. |

`Mcp-Name` carries:

- `params.name` for `tools/call` and `prompts/get`;
- `params.uri` for `resources/read`; and
- `params.taskId` for `tasks/get`, `tasks/update`, and `tasks/cancel`. Tasks are
  hard-disabled in this release, but malformed task mirrors are still rejected
  before the method-not-found response.

Other methods omit `Mcp-Name`, including catalog-list methods,
`completion/complete`, and `subscriptions/listen`. Literal ASCII values can be
sent directly. A value needing a header-safe representation can use the strict
`=?base64?...?=` sentinel described under tool argument mirrors below.

A missing, duplicate, or mismatched required mirror returns HTTP 400 and the
same neutral JSON-RPC error; the response does not identify which mirror
failed:

~~~json
{
  "jsonrpc": "2.0",
  "id": 7,
  "error": {
    "code": -32020,
    "message": "Invalid MCP metadata or header",
    "data": {"reason": "body_header_mismatch"}
  }
}
~~~

The following complete `tools/call` request selects the `customer_lookup`
tool. Replace the URL and bearer token with values issued for the deployed
Attesto resource:

~~~sh
curl https://mcp.example.com/mcp \
  --request POST \
  --header "Authorization: Bearer $ACCESS_TOKEN" \
  --header "Content-Type: application/json" \
  --header "Accept: application/json, text/event-stream" \
  --header "Mcp-Protocol-Version: 2026-07-28" \
  --header "Mcp-Method: tools/call" \
  --header "Mcp-Name: customer_lookup" \
  --data '{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "customer_lookup",
      "arguments": {"id": "cus_123"},
      "_meta": {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {}
      }
    }
  }'
~~~

For `resources/read`, `Mcp-Name` mirrors the complete `params.uri` value:

~~~sh
curl https://mcp.example.com/mcp \
  --request POST \
  --header "Authorization: Bearer $ACCESS_TOKEN" \
  --header "Content-Type: application/json" \
  --header "Accept: application/json, text/event-stream" \
  --header "Mcp-Protocol-Version: 2026-07-28" \
  --header "Mcp-Method: resources/read" \
  --header "Mcp-Name: urn:customer:cus_123" \
  --data '{
    "jsonrpc": "2.0",
    "id": 2,
    "method": "resources/read",
    "params": {
      "uri": "urn:customer:cus_123",
      "_meta": {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {}
      }
    }
  }'
~~~

### Tool argument mirror declarations

Modern tools/call mirror headers are declared by the registered tool's
input_schema property, never by request metadata. A property can require a
parameter header with the x-mcp-header annotation:

~~~elixir
input_schema: %{
  "type" => "object",
  "properties" => %{
    "account" => %{
      "type" => "string",
      "x-mcp-header" => "account"
    }
  }
}
~~~

The `x-mcp-header` value is a nonempty RFC 9110 `tchar` suffix; the server
constructs `Mcp-Param-{suffix}`. It is valid only on statically reachable
string, integer, or boolean properties. If the property is absent or null,
the client omits its header; otherwise exactly one header is required and its
decoded value must equal the nested `params.arguments` value. The normative
Base64 sentinel is `=?base64?SGVsbG8=?=`: padding and alphabet are strict, and
values missing either prefix or suffix are compared literally. Mixed-case
header names and RFC 9110 optional whitespace are handled safely. `Mcp-Name`
mirrors the tool name, while task methods mirror `params.taskId`.
