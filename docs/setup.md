# Set up an MCP server

This guide starts with one working tool, adds a transport, connects an HTTP
client, and verifies the first request. To run the local HTTP path from
beginning to end without changing an application, download the
[Livebook](../examples/attesto_mcp_server.livemd), open it in Livebook with a
dedicated runtime, and run its cells in order, including cleanup.

You need Elixir 1.18 or later and a compatible Erlang/OTP installation.
Initial dependency installation needs access to Hex. The HTTP examples use
Bandit; the library itself uses Plug and does not require a particular HTTP
adapter.

## Choose your starting point

| Situation | Follow this path |
| --- | --- |
| Learn the API without changing an application | Run the Livebook, or start with [one tool](#get-one-tool-working). |
| Add a remote endpoint to a Phoenix application using AttestoPhoenix | Use [the Phoenix installer](#phoenix-with-attestophoenix), then [connect a client](#connect-an-http-client). |
| A desktop client will launch a local process | Use [stdio](#use-stdio-for-a-local-client); the launcher supplies trusted identity. |
| Serve HTTP from another Plug application | Follow [another Plug host](#another-plug-host) and supply an executable Attesto verifier. |
| Upgrade an existing MCP server | Read the [migration runbook](migration.md) before changing configuration. |

For HTTP, the host's OAuth authorization server registers clients,
authenticates users, grants scopes, and issues tokens. `attesto_mcp_server`
verifies protected requests and implements MCP; it does not create that
authorization service. The Livebook supplies a temporary key and mints a local
token so the boundary can be exercised without a login flow.

## Get one tool working

In an existing Elixir project, add the dependency and fetch it:

```elixir
{:attesto_mcp_server, "~> 3.22"}
```

```sh
mix deps.get
iex -S mix
```

In IEx, start a server with one tool installed atomically:

```elixir
alias AttestoMCP.Server.{API, Test}

{:ok, server} =
  API.start_link(
    registrations: [
      {:tool, "echo",
       %{
         description: "Return a message",
         input_schema: %{
           "type" => "object",
           "properties" => %{"message" => %{"type" => "string"}},
           "required" => ["message"],
           "additionalProperties" => false
         },
         handler: fn arguments, _context -> {:ok, arguments} end
       }}
    ]
  )

response = Test.call_tool(server, "echo", %{"message" => "hello"})
%{"result" => %{"structuredContent" => %{"message" => "hello"}}} = response

%{"error" => _} = Test.call_tool(server, "echo", %{"message" => 123})
```

The registered tool returns a structured result for valid input, and invalid
input is rejected before the handler runs. `Test` dispatches through the
server's schema, policy, handler, and result checks. It supplies a test
identity and does not authenticate an HTTP token or perform transport
negotiation. Stop this temporary server with `GenServer.stop(server)`.

In an application, supervise the server and install registrations at startup
so a restarted process restores its catalog. Use `API.register_all/2` when
definitions are assembled in an application-owned registration module.
[Registering definitions](registration.md#registering-definitions) covers both
forms and catalog replacement.

## Add a transport

### Phoenix with AttestoPhoenix

The shortest deployed HTTP path is a Phoenix application whose AttestoPhoenix
already issues tokens. Run this inside the Phoenix child application:

```sh
mix igniter.install attesto_mcp_server --base-url https://mcp.example.com
```

The base URL is the public origin without `/mcp`. The installer adds a
supervised application-owned server, a `server_status` tool and its test, the
protected `/mcp` forward, and public resource metadata, and it reuses the
authorization server's live verification, principal, revocation, DPoP, and
mTLS configuration. Review its notices, run the migration commands it prints
if it selected the PostgreSQL session store, then run `mix test` and
`mix phx.server`.

For loopback development, use
`--base-url http://127.0.0.1:4000 --allow-http-loopback`. Production origins
use HTTPS. [Phoenix installation](phoenix.md) covers prerequisites, the body
parser, replay protection, CIMD, metadata reuse, manual wiring, and installer
recovery.

### Another Plug host

The host supervises `AttestoMCP.Server`, mounts `AttestoMCP.Server.Plug` at
`/mcp` with an executable Attesto configuration and a pinned public resource
identifier, publishes OAuth protected-resource metadata, and serves the Plug
from its HTTP adapter with authentication ahead of body parsing.
[HTTP transport and authentication](http.md) has the wiring and every `auth`
option. Start from the Livebook for a complete authenticated Bandit example.

### Use stdio for a local client

From a checkout of this repository, the runnable example starts an `echo` tool
and reads newline-delimited JSON-RPC from stdin. This single request exercises
the `2026-07-28` protocol without an HTTP token or an initialization
handshake:

```sh
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"hello":"world"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}' \
  | elixir examples/stdio.exs
```

Expect a JSON-RPC result containing `structuredContent: {"hello":"world"}`.
The launcher routes install diagnostics to stderr so stdout carries protocol
messages. For an MCP client that launches processes, configure `elixir` as the
command and the absolute path to `examples/stdio.exs` as its argument.

For your own application, run `AttestoMCP.Server.Stdio.run/2` against its
registered server and supply a trusted `context`. This context represents the
local launcher's identity and permissions; it is not populated from an OAuth
bearer token. [Stdio](protocol.md#stdio) covers framing, limits, startup
errors, and session-bound client compatibility.

## Connect an HTTP client

First make the client known to your authorization server. Pre-register it in
the host's client store, or enable CIMD when it identifies itself with an
HTTPS Client ID Metadata Document. Give it an appropriate grant and consent
policy. Dynamic client registration is a separate host decision. Point the MCP
client at the public `/mcp` URL; its OAuth support discovers the authorization
server and obtains a token for that resource.

Issue a resource-specific token whose `aud` matches the exact canonical MCP
resource URL. An existing token for another application API is not sufficient.
If this is a new resource, include it in the authorization server's issuance
policy. In AttestoPhoenix, that policy can include:

```elixir
resource_indicators: [allowed_resources: ["https://mcp.example.com/mcp"]]
```

Merge this entry with the host's existing allowed resources or per-client
policy. The client's OAuth requests select this resource through the
`resource` parameter (RFC 8707). See
[AttestoPhoenix resource indicators](https://hexdocs.pm/attesto_phoenix/readme.html#resource-indicators-rfc-8707)
for issuance configuration; keep MCP audience verification pinned to its own
resource.

The default method policies need `mcp:tools:read`, `mcp:tools:call`,
`mcp:resources:read`, and `mcp:prompts:read`. Make sure the authorization
server can grant them and the resource metadata advertises them, or configure
the mount's `scopes_supported` and `default_scopes` to use the application's
own scopes. See [method scopes](authorization.md#method-scopes).

### Verify the boundary and first request

Check public discovery and a protected endpoint without a token:

```sh
curl --include https://mcp.example.com/.well-known/oauth-protected-resource/mcp
curl --include https://mcp.example.com/mcp
```

The metadata route should return the configured resource description. The
unauthenticated MCP request should return 401 with an OAuth challenge. A 404
usually means the route is not mounted at that path.

After your authorization server issues a token for
`https://mcp.example.com/mcp` with `mcp:tools:read`, use it as `ACCESS_TOKEN`
to make a complete `2026-07-28` request. This example assumes an unbound
bearer token. A DPoP-bound token needs the DPoP authorization scheme and a
valid proof; an mTLS-bound token needs its matching client certificate. Use
the client's OAuth implementation to provide the sender constraints your host
requires.

```sh
curl --include https://mcp.example.com/mcp \
  --request POST \
  --header "Authorization: Bearer $ACCESS_TOKEN" \
  --header "Content-Type: application/json" \
  --header "Accept: application/json, text/event-stream" \
  --header "Mcp-Protocol-Version: 2026-07-28" \
  --header "Mcp-Method: tools/list" \
  --data '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

A successful body lists the installed tools. Calling one also needs
`mcp:tools:call`, `Mcp-Method: tools/call`, and `Mcp-Name` equal to its name;
use the [complete call example](http.md#mirror-headers-on-2026-07-28).
Check the JSON-RPC `error` member and a tool result's `isError`, as well as
HTTP status. Tool execution failures can use HTTP 200.

`2026-07-28` requests carry protocol metadata on every request and do not
require `initialize` or a session ID. Clients selecting `2025-11-25` or
`2025-06-18` use initialization and the negotiated session rules instead. Let
the client SDK manage those differences. See
[supported revisions](protocol.md#supported-revisions).

| Symptom | Check |
| --- | --- |
| 401 | Token expiry, issuer, resource audience, loaded principal, revocation, and any required DPoP or mTLS binding. |
| 403 | Granted method scopes and the host's mount policy. |
| 400 on a `2026-07-28` POST | Matching version, method, and name headers and body metadata, without duplicate headers. |
| Tool absent or invocation denied | Definition scopes and its application authorization callback. |
| JSON-RPC input error | The registered schema and string-keyed arguments. |

## Next steps

- Replace the sample with application tools, resources, and prompts:
  [Tools, resources, and prompts](registration.md). Passing the HTTP method
  scope does not establish permission to read a particular record; enforce
  that in the handler or with definition-level `required_scopes` and
  `authorize` callbacks, described in
  [Scopes and authorization](authorization.md).
- Write focused tests with `AttestoMCP.Server.Test`, and keep transport tests
  for token enforcement, header mirroring, framing, and session negotiation:
  [Testing](testing.md).
- Before moving to a shared endpoint, work through the
  [deployment checklist](operations.md#deployment-checklist).
- Add [subscriptions and interactive requests](interactive.md),
  [MCP Apps and Skills](extensions.md), [MCP Events](events.md), or
  [caller-specific guidance and cache hints](presentation.md) when a specific
  tool or client workflow needs them.
