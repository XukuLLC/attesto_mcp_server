# attesto_mcp_server

Add an MCP server to an Elixir or Phoenix application.
`attesto_mcp_server` combines the MCP server, Streamable HTTP transport, tool
catalog, request validation, and [Attesto](https://hex.pm/packages/attesto)
authorization in one Apache-2.0 package.

First-class registration helpers publish negotiated [MCP Apps](docs/usage.md#serving-an-mcp-app)
and integrity-bound MCP Skills without per-client catalog code. Apps can load
HTML on each resource read and retain a text fallback for clients without UI
support. Skills are discoverable through the `2026-07-28` extension methods
and readable through ordinary resources.

Start with the [setup guide](docs/setup.md) for a working tool, then add a
transport, authentication, application policy, and deployment settings as
needed. The [usage reference](docs/usage.md) contains the detailed contracts
and configuration examples.

| Starting point | First step | What you get |
| --- | --- | --- |
| Try it before changing an application | [Run the Livebook](examples/attesto_mcp_server.livemd) | A tool, focused checks, and authenticated loopback HTTP requests using a temporary local key. |
| Existing Phoenix application with AttestoPhoenix | [Install below](#install-in-a-phoenix-application) | A supervised server, protected `/mcp`, public resource metadata, and a starter tool. |
| Local process launched by an MCP client | [Use stdio](docs/setup.md#use-stdio-for-a-local-client) | MCP over stdin/stdout with identity supplied by the trusted launcher. |
| Another Plug host or an existing Attesto configuration | [Wire HTTP explicitly](docs/setup.md#use-another-plug-host) | The same server and authentication boundary with host-owned supervision and routing. |

For a Phoenix application already using
[`attesto_phoenix`](https://hex.pm/packages/attesto_phoenix), the
batteries-included setup is one Igniter command. It reuses the application's
existing issuer, token verification, revocation, principal loading, DPoP, and
mTLS policy; it does not create a second authentication system.

Want to exercise the full request path before changing an application? The
[runnable Livebook walkthrough](https://github.com/XukuLLC/attesto_mcp_server/blob/main/examples/attesto_mcp_server.livemd)
starts with a tool and a focused check, then starts Bandit and makes
authenticated MCP requests using an ephemeral local signing key. It finishes
with optional 2.4 features and deployment next steps. The demo mints its own
short-lived token; it does not set up an OAuth login or consent service.
Download the `.livemd` file, open it in Livebook, and run its cells in order
using a dedicated Elixir 1.18+ runtime.

## Post-quantum deployment

The server reuses the authentication and signing boundary from `attesto_mcp`
and `attesto`; it does not introduce a second cryptosystem. Run hosts on OTP
28.5 or later linked to OpenSSL 3.5 or later and prefer RFC 10024 hybrid TLS
for HTTP transports. RFC 9964 ML-DSA is enabled only through explicit core
policy and is not added to FAPI 2.0 defaults. See the core
[post-quantum deployment guide](https://github.com/XukuLLC/attesto/blob/main/guides/post_quantum.md).
For coordinated source validation, compile the Attesto 2.37 candidate before
AttestoMCP 2.14, then compile this server; the MCP layer consumes the core
post-quantum policy and must not be built against the earlier core floor.

## Upgrading to 3.0

3.0 changes the argument order of `{module, function, extra_args}` host
callbacks: the per-call arguments now come first and `extra_args` last, as in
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
   `client_ip: {MyApp.Net, :client_ip, [:trusted]}` now calls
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

The [CHANGELOG](CHANGELOG.md) has the full 3.0 entry.

## Install in a Phoenix application

Run this inside the Phoenix child application—not an umbrella root—with
Igniter available and `attesto_phoenix` declared directly from Hex at a
version compatible with `>= 5.5.0 and < 6.0.0`:

```sh
mix igniter.install attesto_mcp_server@3.20.0 --base-url https://mcp.example.com
```

`--base-url` is the externally reachable HTTPS origin, without `/mcp`; the
installer mounts the MCP path itself.

The installer:

- creates and supervises an application-owned `<App>.MCP` server;
- uses the application's single, statically confirmed and supervised
  PostgreSQL Ecto Repo for durable session-bound client sessions, while
  Repo-free applications retain the in-memory ETS default;
- mounts the protected `/mcp` endpoint and its public OAuth resource metadata;
- connects the endpoint to the live `attesto_phoenix` configuration;
- preserves token revocation, principal loading, DPoP replay/nonce, canonical
  request, and mTLS certificate checks;
- installs the parser bypass when it can prove a direct standard parser,
  refuses custom or ambiguous parser setups before editing, and reports the
  narrower cases that still need manual verification; and
- adds a starter `server_status` tool and registration test.

One Phoenix host can serve multiple named authorization profiles. The automatic integration keeps each
profile's runtime callbacks isolated.

Review every installer notice, including any migration command and exact manual
verification emitted when endpoint source is unavailable. When the installer
selects the bundled Ecto store, run the command it prints and then migrate:

```sh
mix attesto_mcp_server.gen.migration --repo MyApp.Repo
mix ecto.migrate
```

The installer does not run either command. After a successful install, run the
generated starter test before editing the sample:

```sh
mix test
```

Then replace the starter registration in `<App>.MCP` with application tools
and update the generated registration test to assert those tools. The generated
module uses the stable host-facing API:

```elixir
alias AttestoMCP.Server.API

def register(server) do
  API.register_all(server, [
    {:tool, "customer_lookup",
     %{
       description: "Look up a customer by ID",
       input_schema: %{
         "type" => "object",
         "properties" => %{
           "id" => %{"type" => "string", "minLength" => 1}
         },
         "required" => ["id"],
         "additionalProperties" => false
       },
       handler: fn %{"id" => id}, context ->
         customer = MyApp.Customers.fetch!(context.principal, id)
         {:ok, %{"id" => customer.id, "name" => customer.name}}
       end
     }}
  ])
end
```

Run the updated tests and start the application normally:

```sh
mix test
mix phx.server
```

For focused tool tests, `AttestoMCP.Server.Test.call_tool/4` runs input-schema,
scope, policy, handler, output-schema, and wire-result checks without setting up
an HTTP token. Keep separate Plug tests for the authentication boundary.

MCP clients connect to `https://mcp.example.com/mcp` and authorize against the
same Attesto authorization server as the rest of the application.

### Connect a client

First make the client known to the application's Attesto authorization server:
pre-register a known client in the host's client store, or enable Client ID
Metadata Documents (CIMD) when the client identifies itself with an HTTPS
metadata URL. See AttestoPhoenix's
[CIMD guidance](https://hexdocs.pm/attesto_phoenix/readme.html#url-client-metadata-for-native-clients).
Then point the client at the `/mcp` URL.

Tokens must be issued for the canonical MCP resource URL, not just the
application's existing API audience. Configure the authorization server's
resource issuance policy and have the client request that resource; the
[setup guide](docs/setup.md#connect-an-http-client) explains this alongside
client registration and scope grants.

The generated endpoint uses secure generic MCP scope defaults:
`mcp:tools:read`, `mcp:tools:call`,
`mcp:resources:read`, and `mcp:prompts:read`. Make sure the authorization
server grants those scopes, or set the mount's `scopes_supported` and
`default_scopes` to scopes the application already issues.

With package-generated routes, add `scopes_supported` to both the generated
metadata forward and MCP forward, and add `default_scopes` to the MCP forward.
With `--reuse-metadata-route`, AttestoPhoenix owns the public metadata, so
configure its advertised scopes there and the enforcement defaults on the MCP
forward.

Some clients identify themselves with an HTTPS Client ID Metadata Document. If
the application already supports CIMD, its configuration is reused. Otherwise,
run the `attesto_client_id_metadata` migration when using the default Ecto
cache, or prepare the selected custom cache, then rerun the same installer
command with `--enable-cimd`. Preserve its other flags, including
`--reuse-metadata-route` when used. The installer does not silently enable
dynamic client registration or invent client persistence. See
[Phoenix installation](docs/usage.md#phoenix-installation) for those host-owned
authorization-server choices.

## What application code owns

The package handles protocol negotiation, authenticated transport, catalog
discovery, MCP App negotiation, MCP Skill manifests, request validation,
bounded execution, result validation, sessions, subscriptions, and neutral
authorization failures. Application code supplies the useful part: registered
tools, resources, prompts, apps, skills, completion handlers, and
business-policy callbacks.

Session-bound transports default to 128 active sessions per principal and
eight live streams per session and server process. Notification delivery on
every transport is bound to the scopes captured when the stream or
subscription opens. The session limit groups by the authenticated subject or,
when there is no subject, the client identifier; deployments where one client
identity fronts many users should set `max_sessions_per_principal` for their
expected concurrency.

Registrations can be installed atomically at startup or through `register_all/2`.
The public API supports:

- tools with JSON Schema inputs and optional output schemas;
- static resources and bounded multi-expression URI templates;
- prompts and completions;
- catalog replacement for generated or reloaded catalogs; and
- notifications and subscriptions across the supported MCP revisions.

Handler inputs are specific to each primitive. An arity-2 handler receives the
decoded input followed by an authenticated context containing the principal,
tenant, scopes, claims, sender constraints, request metadata, and optional
application context. One-arity and MFA handlers are also supported. See the
[registration and handler contract](docs/usage.md#registration) for every input
form. Tool arguments remain string-keyed unless the server explicitly selects
`tool_argument_keys: :atoms`; that mode converts only schema-declared keys whose
atoms already exist and never creates atoms from client input.

## Handler results

Handlers can return simple strings or valid string-key maps. Public `Content`
and `Result` constructors are available for text, structured tool results,
resources, prompts, images, audio, and canonical Base64 blobs. They catch
malformed output before it reaches a client; raw maps remain supported for
extensions. See [registration and handler results](docs/usage.md#registration).

Inside an arity-2 tool handler, prefer the context-aware constructor. It uses
the supervised server's JSON budget and output canonicalization settings,
which also makes it the safe default for shared adapters:

```elixir
alias AttestoMCP.Server.{Content, Result}

handler: fn _arguments, context ->
  {:ok,
   Result.tool_from_context(Content.text("loaded"), context,
     structured_content: %{"status" => "ready"}
   )}
end
```

`Result.tool/1,2` remain available when no handler context exists.
Use standalone `Result.tool/2` for an intentional per-result budget or
canonicalization override; the context-aware constructor keeps its inherited
settings.
`Result.resource/1,2` and individual `Content` constructors continue to accept
an explicit `max_json_bytes` option when they must construct a value above the
secure 2,000,000-byte standalone default.

Structured output remains strict by default. A server may explicitly select
`output_canonicalization: :json` or `:jason` to stringify atom values and pass
structs through the corresponding encoder protocol under the normal bounded
output checks. Pairing `output_canonicalization: :jason` with
`tool_argument_keys: :atoms` is the direct migration setting for applications
whose existing handlers already use Jason-derived structs and atom-keyed tool
arguments.

Schema validation uses JSV with embedded 2020-12 and draft-07 dialects.
Remote references are disabled, schema compilation and validation have bounded
execution time, and validation never casts input data. Tool input and output
formats remain assertions by default in 2.x; set `schema_formats: false` on
the server to use annotation semantics. Protocol elicitation URLs and form
responses always assert their declared formats. Direct Schema callers also
retain format assertions; pass `formats: false` for annotation semantics.
CI runs the pinned official JSON Schema corpus in annotation mode, with
explicit exclusions for network references and custom network dialects.

JSON Schema `default` values are annotations and are not inserted during normal
dispatch. Applications that intentionally need bounded direct-property defaults
can call `AttestoMCP.Server.Schema.apply_property_defaults/2`.

For a business failure that is safe to disclose, return
`{:error, AttestoMCP.Server.Result.error(message, code)}`. Other errors and
exceptions remain generic at the protocol boundary.

## Scopes and application policy

`scopes_supported` is the public scope list MCP clients request for a mount.
`default_scopes` is the scope set enforced for protected operations without an
explicit method override. Keep both aligned with grants the application's
Attesto authorization server can issue.

Definitions can add narrow `required_scopes`, bounded alternative scope sets,
and an `authorize` callback for business rules that are not grants. These rules
apply consistently to catalog visibility and direct invocation.

Only literal `true` from `authorize` permits access; failures deny access
without disclosing whether the definition exists. An optional HTTP
`context_builder` can add application data under `context.host_context` without
replacing the authenticated identity or claims.

Loaded principal structs work as the default binding without extra
configuration (the session store persists a struct-free canonical comparison
form while handlers receive the original struct). When a loaded principal has
fields that vary between loads or contains PII, set the HTTP Plug's
`principal_binding` callback to a small stable identifier. Handlers continue to
receive the complete value as `context.principal`, while sessions,
subscriptions, cursors, and accounting use `context.principal_binding`. A
separate Plug-level `authorize` callback can gate the complete mount once per
authenticated HTTP leg and returns a neutral 403 on denial. See
[principal loading and mount authorization](docs/usage.md#phoenix-installation).

Applications needing definition-scoped HTTP authorization can enable the
bounded `scope_policy` modes documented in
[definition authorization](docs/usage.md#per-definition-authorization).
Omitting that option retains the secure method-level defaults.

## Installer options

The automatic path above is intended for most Phoenix SaaS applications. These
options cover less common installations:

### Choose session storage

The default `--session-store auto` behavior is deliberately simple:

- one discovered, statically confirmed and supervised PostgreSQL Ecto Repo
  selects the bundled store and prints the exact migration command;
- no Repo keeps the in-memory ETS store; and
- multiple Repos stop installation before editing until `--repo MyApp.Repo`
  selects one.

If the sole Repo is not statically confirmed as a supervised PostgreSQL
application child, automatic selection keeps the in-memory ETS store and
prints a notice; no Ecto session configuration or migration guidance is added.
Explicit `--session-store ecto` and/or `--repo MyApp.Repo` choices remain
fail-closed until PostgreSQL is statically proven. Use `--session-store ets` to
make the in-memory choice explicit.

Use `--schema-prefix my_schema` with the selected Repo when the application
keeps these rows outside PostgreSQL's default schema. To keep sessions in
memory even when a Repo exists, opt out explicitly:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --session-store ets
```

The Ecto store keeps negotiated `2025-11-25` and `2025-06-18` sessions across
application restarts. The `2026-07-28` transport is session-free. Live streams
reconnect after process loss; persisted session state does not promise event
replay. Distributed Erlang deployments that need cross-node notification
fanout can additionally enable `session_clustered: true`. Clustered servers
must use the same genuinely shared adapter, namespace, and explicit
`cursor_secret` (at least 16 bytes; 32 bytes is recommended); omitting it or
using a short value refuses startup. Any load-balanced multi-node deployment
serving the stateless `2026-07-28` transport must also configure the same
explicit cursor secret on every node, even when `session_clustered` is false,
if cursors may cross nodes. Cursors bind to the final visible catalog content,
so peers may reach that content through different registration histories, but
their catalogs and pagination parameters must agree. Deterministic continuation
also assumes every node uses the same OTP major; a mixed-major rolling upgrade
may invalidate in-flight cursors, so clients should restart pagination across
that boundary. Treat the session table as authorization-sensitive data and use a
least-privilege PostgreSQL role; the
[durable-session guidance](docs/usage.md#atomic-startup-telemetry-and-durable-sessions)
covers database timeouts, capacity, and cutover requirements.

### Enable Client ID Metadata Documents

The installer leaves CIMD disabled unless explicitly requested, because the
default `attesto_phoenix` cache may require the
`attesto_client_id_metadata` migration. After verifying that storage, run:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --enable-cimd
```

Existing cache, repository, table-prefix, allowlist, native-app, and disabled
settings remain authoritative.

### Reuse an existing metadata route

If the router already exposes matching `attesto_phoenix` protected-resource
metadata for `/mcp`, retain it and add only the MCP endpoint with:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --reuse-metadata-route
```

Ambiguous or mismatched routes are left unchanged and reported with manual
remediation.

### Use a loopback origin for local development

HTTP remains disabled for deployed origins. For local development, explicitly
allow a loopback origin:

```sh
mix igniter.install attesto_mcp_server \
  --base-url http://127.0.0.1:4000 \
  --allow-http-loopback
```

Connect local clients to `http://127.0.0.1:4000/mcp`; an unauthenticated probe
should reach the boundary and return 401 rather than 404.

When the AttestoPhoenix native-app callback setting is absent, the installer
also enables `localhost` callback matching so a registered portless callback
can use a client's ephemeral local port. It preserves any existing `true` or
`false` choice.

### Use Attesto without attesto_phoenix

An application with its own Attesto configuration callback can still use the
installer:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --attesto-config MyApp.Attesto.config/0
```

The task validates dependency, router, route, and parser ownership before
editing. It refuses ambiguous or custom parser arrangements instead of
guessing. All installer options and recovery steps are in
[Phoenix installation](docs/usage.md#phoenix-installation).

## Other hosts and transports

Non-Phoenix Plug hosts can add the package directly:

```elixir
def deps do
  [{:attesto_mcp_server, "~> 3.20"}]
end
```

Supervise `AttestoMCP.Server`, register definitions through
`AttestoMCP.Server.API`, and mount `AttestoMCP.Server.Plug` directly. The
[`examples/bandit.exs`](https://github.com/XukuLLC/attesto_mcp_server/blob/v3.20.0/examples/bandit.exs) program demonstrates direct server
startup, registration, and the protected Plug; the [usage guide](docs/usage.md)
documents the transport and authentication options. Router and supervision
wiring remain specific to the host. It also includes a
[three-server Phoenix example](docs/usage.md#three-named-mcp-servers-in-one-phoenix-host)
for applications with multiple MCP mounts.

The production library depends on Plug rather than a particular HTTP server.
Bandit is the documented development/test adapter. The loopback example returns
401 until given a valid credential. The stdio adapter is available through
`AttestoMCP.Server.Stdio.run/2` and
[`examples/stdio.exs`](https://github.com/XukuLLC/attesto_mcp_server/blob/v3.20.0/examples/stdio.exs).

## Add features as needed

The minimal server needs registered definitions and a transport. These options
can be added independently when the application needs them:

| Need | Feature | Guide |
| --- | --- | --- |
| Read application data or offer reusable prompt templates | Resources, URI templates, prompts, and completions | [Registration](docs/usage.md#registration) |
| Tailor guidance to the caller | `instructions_provider` | [Server guidance](docs/usage.md#server-guidance) |
| Tailor visible tool descriptions without changing eligibility | `tool_presentation` | [Tool presentation](docs/usage.md#tool-presentation) |
| Receive application metadata alongside validated identity | `context.request_meta` | [Request metadata](docs/usage.md#request-metadata) |
| Publish server identity and schema dialects | `server_icons`, `export_schema_dialect` | [Identity](docs/usage.md#server-identity-and-icons), [dialects](docs/usage.md#json-schema-dialects) |
| Set bounded freshness hints for modern clients | `cache_policy` and resource `cache:` | [Cache hints](docs/usage.md#cache-hints) |
| Tell clients about changes in your application | MCP Events, by polling, over a stream or by webhook (beta) | [Events](docs/usage.md#serving-mcp-events) |
| Serve request methods of your own MCP extension | `register_method/3` with required scopes | [Extension methods](docs/usage.md#extension-methods) |
| Ask for user input or approvals, or stream updates | Multi-round requests, URL elicitation, subscriptions | [Interactive requests](docs/usage.md#modern-subscriptions-and-interactive-requests) |
| Operate across restarts or several nodes | Durable stores, routing, and shared signing secrets | [Sessions and startup](docs/usage.md#atomic-startup-telemetry-and-durable-sessions) |

Guidance and presentation do not grant access. Request metadata is untrusted
client input, and cache hints do not enable HTTP caching. The setup guide's
[deployment stage](docs/setup.md#prepare-for-deployment) connects these options
to the application's security and storage responsibilities.

## Operations and limits

Secure defaults bound JSON values, outputs, queues, concurrency, and execution
time. Applications with larger tool inputs or Base64 resources can raise the
finite `max_json_bytes` budget together with the relevant `max_body_bytes` and
`max_message_bytes` transport ceilings. `Result.tool_from_context/2,3`
inherits that budget for the complete tool-result envelope. Individual
`Content` values and `Result.resource/1,2` still need an explicit higher limit
when they exceed the standalone constructor default before wrapping. Atomic
catalogs, the bundled PostgreSQL session store, custom session-store adapters,
clustered routing, cache policy, telemetry, and
exception reporting are documented in the [usage guide](docs/usage.md).

Operator code can page active session-bound client IDs with
`AttestoMCP.Server.API.active_session_ids/2` without loading session records,
principals, or tenants. The session-free `2026-07-28` transport has no server
session IDs to list.

The server prefers MCP `2026-07-28` and also negotiates `2025-11-25` and
`2025-06-18`. Current official runner scores (`2026-07-28`: 37/37 scored,
`2025-11-25`: 30/30 scored) and SDK smoke evidence are recorded in
[`CONFORMANCE.md`](CONFORMANCE.md).

At this package's protected HTTP boundary, clients sending a `2026-07-28` POST
must include the required version, method, and selected-definition mirror
headers. Missing, duplicate, or mismatched mirrors return a neutral HTTP 400.
See [modern HTTP mirror headers](docs/usage.md#modern-http-mirror-headers) for
the complete contract and request examples. The earlier session-bound MCP
revisions use their negotiated session rules instead.

## Package boundaries

[`attesto_mcp`](https://hex.pm/packages/attesto_mcp) supplies the protected
resource boundary used before body decoding. In the batteries-included Phoenix
path, `attesto_phoenix` remains the OAuth authorization server and token issuer;
`attesto_mcp_server` supplies the MCP protocol server and transports. The
installer connects them using the host application's validated runtime
configuration.

## More documentation

- [Setup: a working tool through deployment](docs/setup.md)
- [Runnable Livebook](examples/attesto_mcp_server.livemd)
- [Usage and deployment reference](docs/usage.md)
- [Migration runbook](docs/migration.md)
- [Security policy](SECURITY.md)
- [Conformance evidence](CONFORMANCE.md)

See [text and catalog bounds](docs/usage.md#text-and-catalog-bounds) for the opt-in
`display_text_policy: :reject` policy and registration budgets. The
[hardening migration notes](docs/migration.md#34-hardening) and
[3.10 dependency floors](docs/migration.md#310-dependency-floors) cover stricter
elicitation validation, complete interaction ownership, revoked stream gating,
and subscription closure.
