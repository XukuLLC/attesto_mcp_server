# attesto_mcp_server

An MCP server for Elixir and Phoenix applications. `attesto_mcp_server`
implements the Model Context Protocol server role: the Streamable HTTP and
stdio transports, the catalog of tools, resources, and prompts, request and
result validation, sessions, and subscriptions. Over HTTP, every request is
authenticated as an OAuth protected resource through
[Attesto](https://hex.pm/packages/attesto) before its body is read.

Application code supplies the registered tools, resources, prompts, and
business-policy callbacks. The package handles protocol negotiation, catalog
discovery, bounded execution, and neutral authorization failures.

It is not an OAuth authorization server. The host's authorization server
registers clients, authenticates users, grants scopes, and issues tokens; in a
Phoenix application that is usually
[`attesto_phoenix`](https://hex.pm/packages/attesto_phoenix). It is not an MCP
client either, and the MCP Tasks profiles are disabled.

| Package | Role |
| --- | --- |
| `attesto` | Token, DPoP, mTLS, and scope verification. |
| [`attesto_mcp`](https://hex.pm/packages/attesto_mcp) | The protected-resource boundary that runs before body decoding. |
| `attesto_phoenix` | OAuth authorization server and token issuer (optional). |
| `attesto_mcp_server` | The MCP protocol server and its transports. |

## Requirements

Elixir 1.18 or later. HTTP hosting uses Plug; the host chooses the HTTP
server. [SECURITY.md](SECURITY.md) lists the Erlang/OTP runtime floor and the
post-quantum deployment posture.

## Install

```elixir
def deps do
  [{:attesto_mcp_server, "~> 3.22"}]
end
```

A Phoenix application that already runs `attesto_phoenix` can use the
[installer](#phoenix-with-attesto_phoenix) instead.

## A working tool

Start a server with one tool and call it through the dispatcher:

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

%{"result" => %{"structuredContent" => %{"message" => "hello"}}} =
  Test.call_tool(server, "echo", %{"message" => "hello"})
```

`Test.call_tool/4` runs the input schema, scope and policy checks, the
handler, and result validation with a test identity. It does not authenticate
a token; a transport does that. The [setup guide](docs/setup.md) continues
from here to a transport, a connected client, and a first HTTP request.

To run the whole HTTP path without changing an application, open the
[Livebook](examples/attesto_mcp_server.livemd): it registers a tool, starts
Bandit, and makes authenticated requests with a temporary local signing key.

## Choose a transport

### Phoenix with attesto_phoenix

Inside the Phoenix child application (not an umbrella root), with Igniter
available and `attesto_phoenix` declared from Hex at a version compatible with
`>= 5.6.1 and < 7.0.0`:

```sh
mix igniter.install attesto_mcp_server --base-url https://mcp.example.com
```

`--base-url` is the public HTTPS origin without `/mcp`. The installer adds a
supervised `<App>.MCP` server, a protected `/mcp` route, public OAuth resource
metadata, and a starter `server_status` tool with its test. The endpoint
reuses the application's existing issuer, token verification, revocation,
principal loading, DPoP, and mTLS policy. Review the notices it prints, run
the migration command if it selected the PostgreSQL session store, then run
`mix test`.

[Phoenix installation](docs/phoenix.md) covers prerequisites, every option,
the generated routes, body-parser handling, and manual wiring for several MCP
mounts.

### Another Plug host

Supervise `AttestoMCP.Server`, register definitions through
`AttestoMCP.Server.API`, and mount `AttestoMCP.Server.Plug` with an executable
Attesto configuration and a pinned public resource identifier. See
[HTTP transport and authentication](docs/http.md).

### Stdio

`AttestoMCP.Server.Stdio.run/2` serves a local process launched by an MCP
client over stdin and stdout. The launcher supplies the trusted identity;
there is no OAuth token. See [stdio](docs/protocol.md#stdio).

## Connect an HTTP client

1. Make the client known to the authorization server: pre-register it, or
   enable Client ID Metadata Documents when it identifies itself with an HTTPS
   metadata URL.
2. Issue tokens for the canonical MCP resource URL
   (`https://mcp.example.com/mcp`). A token for another API audience is
   refused.
3. Grant the scopes the mount enforces. The defaults are `mcp:tools:read`,
   `mcp:tools:call`, `mcp:resources:read`, and `mcp:prompts:read`; set
   `scopes_supported` and `default_scopes` on the mount to use scopes the
   application already issues.

[Connect an HTTP client](docs/setup.md#connect-an-http-client) has the
configuration, a first `curl` request, and a symptom table for 400, 401, and
403 responses.

## Write handlers

An arity-2 handler receives the decoded input and an authenticated context
holding the principal, tenant, scopes, claims, sender constraints, and request
metadata. Tool arguments are string-keyed maps by default, validated against the tool's
JSON Schema before the handler runs. A handler can return a string or a
string-keyed map, or build a result with the `Content` and `Result`
constructors:

```elixir
alias AttestoMCP.Server.{Content, Result}

handler: fn _arguments, context ->
  {:ok,
   Result.tool_from_context(Content.text("loaded"), context,
     structured_content: %{"status" => "ready"}
   )}
end
```

For a business failure that is safe to disclose, return
`{:error, AttestoMCP.Server.Result.error(message, code)}`. Other errors and
exceptions reach the client as a generic failure.

[Tools, resources, and prompts](docs/registration.md) documents every
primitive's handler input, result constructors, schema validation, output
canonicalization, and catalog limits. [Testing](docs/testing.md) covers
`AttestoMCP.Server.Test`.

## Authorize

The mount enforces method scopes. A definition can add `required_scopes`,
alternative scope sets, and an `authorize` callback for business rules that
are not grants; only literal `true` permits access, and a denied definition
looks unregistered in both listings and direct calls. A Plug-level `authorize`
callback gates a whole mount with a neutral 403. See
[Scopes and authorization](docs/authorization.md).

## Capabilities

| Need | Feature | Guide |
| --- | --- | --- |
| Expose readable data or reusable prompt templates | Resources, URI templates, prompts, completions | [Tools, resources, and prompts](docs/registration.md) |
| Report progress or log from a handler | `context.progress/3`, `notify/1` | [Notifications](docs/registration.md#notifications-progress-and-logging) |
| Push catalog and resource changes to clients | Subscriptions | [Subscriptions](docs/interactive.md#subscriptions) |
| Ask for user input, an approval, or a model completion | Multi-round requests, URL elicitation, sampling | [Interactive requests](docs/interactive.md#multi-round-requests) |
| Give a tool an HTML view | MCP Apps | [MCP Apps](docs/extensions.md#mcp-apps) |
| Publish integrity-bound skill packages | MCP Skills | [MCP Skills](docs/extensions.md#mcp-skills) |
| Tell clients about changes in the application | MCP Events by polling, stream, or webhook (beta) | [MCP Events](docs/events.md) |
| Serve request methods of an application-defined extension | `register_method/3` | [Extension methods](docs/extensions.md#extension-methods) |
| Tailor guidance or tool descriptions to the caller | `instructions_provider`, `tool_presentation` | [Guidance and presentation](docs/presentation.md) |
| Read application metadata sent with a request | `context.request_meta` | [Request metadata](docs/presentation.md#request-metadata) |
| Set freshness hints for `2026-07-28` clients | `cache_policy` | [Cache hints](docs/presentation.md#cache-hints) |
| Keep sessions across restarts or run several nodes | PostgreSQL session store, clustering | [Session storage](docs/operations.md#session-storage) |
| Raise or lower payload, concurrency, and rate limits | Server and Plug limits | [Limits](docs/operations.md#limits) |
| Monitor an endpoint | Telemetry events, trace context | [Telemetry](docs/operations.md#telemetry) |

Guidance and presentation do not grant access. Request metadata is untrusted
client input, and cache hints do not enable HTTP caching.

## Protocol revisions

The server prefers MCP `2026-07-28`, which is session-free, and also
negotiates the session-bound `2025-11-25` and `2025-06-18` revisions. On
`2026-07-28`, HTTP clients mirror the protocol version, method, and selected
definition into request headers; a missing, duplicate, or mismatched mirror
returns a neutral HTTP 400. See
[Protocol revisions and transports](docs/protocol.md) and
[mirror headers](docs/http.md#mirror-headers-on-2026-07-28).

Official runner results (`2026-07-28`: **37/37** scored; `2025-11-25`:
**30/30** scored) and SDK smoke evidence are recorded in
[CONFORMANCE.md](CONFORMANCE.md).

## Documentation

- [Setup](docs/setup.md): a working tool, a transport, a connected client
- [Livebook](examples/attesto_mcp_server.livemd): the authenticated HTTP path, runnable
- [Phoenix installation](docs/phoenix.md)
- [HTTP transport and authentication](docs/http.md)
- [Tools, resources, and prompts](docs/registration.md)
- [Scopes and authorization](docs/authorization.md)
- [Testing](docs/testing.md)
- [Subscriptions and interactive requests](docs/interactive.md)
- [MCP Apps, Skills, and extension methods](docs/extensions.md)
- [MCP Events](docs/events.md)
- [Request metadata, guidance, and cache hints](docs/presentation.md)
- [Deployment and operations](docs/operations.md)
- [Protocol revisions and transports](docs/protocol.md)
- [Security policy](SECURITY.md), [conformance evidence](CONFORMANCE.md),
  [dependency inventory](docs/sbom.md)

## Upgrading

The [migration runbook](docs/migration.md) has the steps for each release that
needs them, and for moving an existing catalog from another MCP server
library. The [CHANGELOG](CHANGELOG.md) lists every change.
