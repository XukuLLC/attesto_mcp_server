# Phoenix installation

`mix attesto_mcp_server.install` adds a protected MCP endpoint to a Phoenix
application that already runs `attesto_phoenix` as its authorization server.
This guide covers the installer, what it generates, its options, and the
manual wiring for hosts it does not cover. The options of the generated mount
are documented in [HTTP transport and authentication](http.md).

`attesto_mcp_server` owns the protected-resource protocol boundary. In a host
that also uses `attesto_phoenix`, the latter remains the authorization server:
it owns issuer, consent, token, refresh, revocation, and sender-constrained
credential behavior. The installer reuses both its validated core
`Attesto.Config` and its public protected-resource adapter for DPoP
replay/nonce, canonical-request, and mTLS certificate callbacks. The resulting
MCP boundary also applies the host's access-token JTI revocation check and
principal loader before reading the request body; it does not duplicate or
reconfigure those responsibilities. There is no hard dependency from this
package to `attesto_phoenix`.

## Prerequisites

- A Phoenix application whose `attesto_phoenix` issuer can issue access
  tokens and load allowed principals. If the host does not issue tokens yet,
  follow the [AttestoPhoenix setup](https://hexdocs.pm/attesto_phoenix/readme.html)
  first.
- `attesto_phoenix` declared directly from Hex with a requirement that
  overlaps `>= 5.6.1 and < 7.0.0`.
- Igniter available to the host. If it is not, add it to the development
  dependencies and run `mix deps.get`:

  ```elixir
  {:igniter, "~> 0.8.4", only: [:dev, :test], runtime: false}
  ```

- A shell inside the Phoenix child application. Umbrella roots are not
  supported.

Existing stable `attesto_phoenix` requirements, and Req requirements that
overlap `>= 0.6.1 and < 1.0.0`, are narrowed to their intersection with the
supported range, which must contain at least one stable release;
pre-release-only matches are rejected. The task accepts only the public
packages with safe runtime options; an ambiguous dependency catalog or a
dynamic, duplicate, incompatible, restricted, custom-source, or unsupported
declaration makes installation stop before any edit. The
[`--attesto-config` path](#hosts-without-attesto_phoenix) is
dependency-neutral.

## Run the installer

```sh
mix igniter.install attesto_mcp_server --base-url https://mcp.example.com
```

`--base-url` is the externally reachable HTTPS origin, without `/mcp`; the
installer mounts the MCP path itself. The task requires a canonical public
origin rather than inferring one from a request. If the dependency is already
present, call `mix attesto_mcp_server.install` with the same options.

The installer:

- creates an application-owned `<App>.MCP` server in its own source file and
  adds it to the application supervisor;
- adds conservative `server_options` in `config/config.exs`;
- mounts the protected `/mcp` forward and a public RFC 9728 metadata forward;
- connects the endpoint to the live `attesto_phoenix` configuration, so token
  revocation, principal loading, DPoP replay and nonce, canonical-request, and
  mTLS certificate checks stay with the authorization server;
- selects a [session store](#session-storage);
- wraps a standard endpoint body parser so MCP bodies stay unread until
  authentication (see
  [request body parsing](#request-body-parsing-and-replay-protection)); and
- adds a starter `server_status` tool and a registration test.

It only writes source: it does not run migrations, start a replay cache,
enable dynamic client registration, or invent client persistence. Review every
notice it prints, including any migration command and manual verification
step. When it selects the bundled Ecto store, run the command it prints and
then migrate:

```sh
mix attesto_mcp_server.gen.migration --repo MyApp.Repo
mix ecto.migrate
```

Run the generated starter test, then start the application:

```sh
mix test
mix phx.server
```

Replace the starter registration in `<App>.MCP` with application tools and
update the generated test to assert them; see
[Tools, resources, and prompts](registration.md). MCP clients connect to
`https://mcp.example.com/mcp` and authorize against the same authorization
server as the rest of the application; see
[connect an HTTP client](setup.md#connect-an-http-client).

The task is idempotent: generated modules, configuration, supervision, routes,
and tests are safe to produce again after an interrupted install. Use
Igniter's global `--dry-run` option to inspect the edits first.

## Generated routes

The installer mounts two top-level router forwards in this order. The
generated forwards contain `server`, `path`, `auth`, `resource`, and
`base_url`. A host that issues `workspace.mcp` can then add the
`scopes_supported` and `default_scopes` lines shown here:

```elixir
Elixir.Phoenix.Router.forward(
  "/.well-known/oauth-protected-resource/mcp",
  Elixir.MyApp.MCP.MetadataPlug,
  server: Elixir.MyApp.MCP,
  path: "/mcp",
  scopes_supported: ["workspace.mcp"],
  auth: {Elixir.AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
  resource: "/mcp",
  base_url: "https://mcp.example.com"
)

Elixir.Phoenix.Router.forward(
  "/mcp",
  Elixir.AttestoMCP.Server.Plug,
  server: Elixir.MyApp.MCP,
  path: "/mcp",
  scopes_supported: ["workspace.mcp"],
  default_scopes: ["workspace.mcp"],
  auth: {Elixir.AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
  resource: "/mcp",
  base_url: "https://mcp.example.com"
)
```

The generated metadata wrapper keeps the two forwarded plug modules distinct
for Phoenix 1.7 compatibility. The exact protected-resource options are
resolved after the server, request header budget, and HTTP method checks on
every protected MCP request. Public metadata requests resolve the same current
options independently.

The generated metadata wrapper and MCP forward may both receive
`scopes_supported: ["..."]`; use the grants that the authorization server can
issue for that resource. `default_scopes: ["..."]` separately replaces generic
MCP operation defaults unless a non-empty method entry in `scope_map` takes
precedence. See [method scopes](authorization.md#method-scopes).

Keep both forwards outside browser-session and CSRF pipelines. The metadata
route is public; the MCP route authenticates every protected leg.
Installation stops when an existing exact, parameterized, glob, resource, or
forwarded route could overlap either generated mount; resolve the conflict or
mount the two forwards manually at an intentional precedence point.

On this path the mount's DPoP `htu` comes from AttestoPhoenix's own
configuration, not from the mount's `base_url`; pin it as described in
[DPoP target URI](http.md#dpop-target-uri).

## Request body parsing and replay protection

The endpoint parser must install the OAuth body reader and must leave MCP
bodies unread until the MCP Plug has authenticated the request. For a direct,
standard `Plug.Parsers` declaration the installer wraps the parser, preserving
its options:

```elixir
plug AttestoMCP.Server.PhoenixParser,
  mcp_path: "/mcp",
  parsers: [:urlencoded, :multipart, :json],
  pass: ["*/*"],
  json_decoder: Phoenix.json_library(),
  body_reader: {AttestoPhoenix.DuplicateParameterGuard, :read_body, []}
```

`AttestoMCP.Server.PhoenixParser` bypasses body parsing for the configured
decoded path prefix, its route-equivalent trailing and repeated slashes, and
every deeper child path, and leaves metadata, browser, JSON, and form routes
outside that prefix unchanged. This is a path-prefix boundary, not proof of
router ownership: ordinary routes below the configured prefix also bypass body
parsing, so do not place unrelated routes there.

Protocol form and JSON requests without the OAuth body reader are refused.
Multipart protocol requests are also refused; unrelated upload routes can
retain multipart parsing. Custom body readers require manual integration as
described by `AttestoPhoenix.DuplicateParameterGuard`; do not replace or
bypass their checks.

What the installer does with the endpoint depends on what it can prove:

| Endpoint | Installer behavior |
| --- | --- |
| Direct, standard `Plug.Parsers` | Wraps it as shown. |
| Custom or ambiguous parser setup | Stops before editing any project file and reports the remediation. Fix the ambiguity or wire the parser and routes manually, then rerun the installer if appropriate. |
| Endpoint cannot be inferred from the router, or its source cannot be found | Warns and continues without an endpoint edit; the host verifies the parser pipeline manually. |
| Statically proven simple endpoint with no direct parser | Prints an informational warning and continues, leaving bounded body decoding to the MCP Plug. No endpoint edit is needed. |

Any host-owned parser added or discovered later must skip the configured
decoded MCP path prefix and every deeper child path, and use a body-length
limit at least as strict as the MCP Plug's `:max_body_bytes`, because host
parsing otherwise occurs before MCP authentication.

The installer does not start a DPoP replay cache. Configure a shared
`:replay_check` for multiple nodes, including rolling-deploy overlap. A host
that runs one node and uses the local fallback supervises
`{Attesto.DPoP.ReplayCache, single_node?: true}` explicitly.

## Session storage

The default `--session-store auto` selects a store for the session-bound
`2025-11-25` and `2025-06-18` revisions:

- one discovered Ecto Repo that is statically confirmed to use PostgreSQL and
  to be supervised as a literal application child selects the bundled Ecto
  store, orders the MCP child after that Repo, and prints the exact migration
  command;
- no Repo keeps the in-memory ETS store;
- a sole Repo that cannot be statically confirmed as a supervised PostgreSQL
  application child keeps the in-memory ETS store and prints a notice; no Ecto
  session configuration or migration guidance is added; and
- multiple Repos stop installation before editing until `--repo MyApp.Repo`
  selects one.

Explicit `--session-store ecto` and `--repo MyApp.Repo` choices fail closed
until PostgreSQL is statically proven. Use `--session-store ets` to keep
sessions in memory even when a Repo exists, and `--schema-prefix my_schema`
with the selected Repo when the application keeps these rows outside
PostgreSQL's default schema:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --session-store ets
```

Static discovery reads regular `.exs` files below `config/` without following
symlinks. Conflicting environment-specific Repo or session-store declarations
are treated as ambiguous; make the selection consistent or pass an explicit
supported choice rather than relying on file order.

[Session storage](operations.md#session-storage) describes the store itself,
its database behavior, and what several nodes need.

## Installer options

| Option | Meaning |
| --- | --- |
| `--base-url` | Required canonical public origin. HTTPS is required except with `--allow-http-loopback`. |
| `--mcp-path` | MCP route path; defaults to `/mcp`. |
| `--server-module` | Supervised host module; defaults to `<App>.MCP`. |
| `--router` | Phoenix router module; selected automatically when unique. |
| `--attesto-config` | Zero-arity callback such as `MyApp.Attesto.config/0`; unnecessary with `attesto_phoenix`. |
| `--reuse-metadata-route` | Reuse a statically proven exact AttestoPhoenix protected-resource metadata route instead of adding the package-owned metadata forward. |
| `--enable-cimd` | Enable AttestoPhoenix Client ID Metadata Documents and add the default fetcher's Req dependency. |
| `--session-store` | `auto` (the default), `ecto`, or `ets`. |
| `--repo` | Ecto Repo for the durable session store when the host has more than one, or when `ecto` is selected explicitly. |
| `--schema-prefix` | PostgreSQL schema used by the durable session store and its migration. |
| `--allow-http-loopback` | Allow an explicit HTTP loopback origin for local development only. |

Igniter's global `--dry-run`, `--yes`, and related options remain available.

### Paths, modules, and routers

`--mcp-path` must be a non-root ASCII path whose nonempty segments use only
URI-unreserved letters, digits, `.`, `_`, `~`, and `-`. The runtime Plug
enforces the same canonical path grammar, so an encoded client path cannot
silently differ from the configured resource.

The generated MCP module owns a dedicated source file; move unrelated modules
or file-level compiler directives elsewhere before rerunning the installer. A
selected Phoenix router must likewise be the only top-level module in its file
so inherited aliases and imports cannot redirect its routing DSL. If the
router cannot be selected uniquely, pass `--router MyAppWeb.Router`; the task
refuses ambiguous router selection and prints an exact manual snippet if no
router exists.

### Client ID Metadata Documents

Some clients identify themselves with an HTTPS Client ID Metadata Document
(CIMD). If the application already supports CIMD, its configuration is reused.
Otherwise the installer leaves CIMD disabled, because AttestoPhoenix's default
Ecto-backed CIMD cache needs the `attesto_client_id_metadata` migration. Run
that migration when using the default cache, or prepare the selected custom
cache, then rerun the same installer command with `--enable-cimd`, preserving
its other flags:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --enable-cimd
```

The opt-in adds the compatible Req dependency and, when the corresponding CIMD
key is absent, enables it. Together with the native-app default below, the
relevant settings are:

```elixir
config :my_app, AttestoPhoenix.Config,
  client_id_metadata: [enabled: true],
  native_apps: [loopback_include_localhost: true]
```

The default AttestoPhoenix fetcher retains its HTTPS, DNS/IP, size, timeout,
redirect, and cache validation. Deployments with a known client set should add
a narrow `:allowed_hosts` list. Existing cache, repo, table-prefix, allowlist,
native-app, and disabled settings remain authoritative; a custom cache module
does not require an Ecto table. See AttestoPhoenix's
[CIMD guidance](https://hexdocs.pm/attesto_phoenix/readme.html#url-client-metadata-for-native-clients).

Whether or not CIMD is enabled, the installer sets
`native_apps.loopback_include_localhost` to `true` only when that key is
absent. This lets a registered portless `http://localhost/...` native-app
callback use the ephemeral port chosen by the client. An application's
existing `true` or `false` choice remains authoritative.

### Reusing an existing metadata route

If the router already exposes matching `attesto_phoenix` protected-resource
metadata for `/mcp`, keep it and add only the MCP endpoint:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --reuse-metadata-route
```

The task requires exactly one supported zero-option `use AttestoPhoenix.Router`
followed by the literal `attesto_routes(protected_resource_paths: ["/mcp"])`
invocation (with the selected path substituted). It preserves that invocation
and inserts only the MCP forward immediately after it. It does not infer paths
from dynamic, parameterized, glob, scoped, ambiguous, duplicate, or mismatched
routes; if exact equivalence cannot be proven, it stops before editing and
prints the exact manual MCP forward required. A reused metadata endpoint
remains owned by AttestoPhoenix, so configure its protected-resource metadata,
including advertised scopes, there.

### Loopback origin for local development

HTTPS is mandatory for deployed origins. For local development, allow a
loopback origin explicitly:

```sh
mix igniter.install attesto_mcp_server \
  --base-url http://127.0.0.1:4000 \
  --allow-http-loopback
```

Connect local clients to `http://127.0.0.1:4000/mcp`; an unauthenticated probe
should reach the boundary and return 401 rather than 404.

### Hosts without attesto_phoenix

An Attesto host with its own configuration names a zero-arity callback that
returns the verifier configuration:

```sh
mix igniter.install attesto_mcp_server \
  --base-url https://mcp.example.com \
  --attesto-config MyApp.Attesto.config/0
```

This path keeps the static
`auth: [config: &Elixir.MyApp.MCP.attesto_config/0, resource: "/mcp",
base_url: "https://mcp.example.com"]` form. Such hosts remain responsible for
supplying every replay, nonce, canonical-request, and certificate callback
their sender-constraint policy needs, plus any application-specific
`:principal` callback that performs principal availability or access-token
revocation checks. The task still validates dependency, router, route, and
parser ownership before editing.

## Principal loading

On this automatic path, every authenticated token subject must resolve through
the host's `load_principal` callback. A revoked JTI, an unresolved subject, or
a non-transient callback failure denies the request with a neutral invalid-token
response (401). A host can instead return
`{:error, {:temporarily_unavailable, reason}}` from `load_principal` to answer
503 `temporarily_unavailable`. The builder passes this result through unchanged;
`Attesto.Plug.ResourceAuthenticate` discards the reason and sends neither a
`WWW-Authenticate` challenge nor `Retry-After`. No principal or context is granted.

Exceptions during the revocation check or principal loading are transient only
for `DBConnection.ConnectionError`, or `Postgrex.Error` with a `postgres.pg_code`
starting with `"08"` or equal to `"57P01"`, `"57P02"`, or `"57P03"`. They return
`{:error, {:temporarily_unavailable, module}}` and emit
`[:attesto_mcp_server, :auth, :principal_unavailable]` with `%{count: 1}` and
`%{category: :principal_policy, error: :exception, exception: module}`.
Other rescued exceptions emit `[:attesto_mcp_server, :auth, :policy_failure]`
with the same metadata and still answer 401. Throws and exits keep their existing
metadata. Only the exception module is reported, never its message or fields.
The revocation API requires a boolean and cannot return the outage tuple.

Handlers receive that complete loaded value as `context.principal` and
`context.attesto_mcp_principal`.

The loaded principal is also the default identity for sessions,
subscriptions, cursors, and accounting. Set the Plug's `principal_binding`
when the loaded value has fields that vary between loads or contains personal
data; see [principal binding](http.md#principal-binding).

### Transforming or rejecting the loaded principal

`protected_resource_options/2` can transform or reject the loaded principal
without replacing the automatic revocation and `load_principal` path. Its
`:principal` callback runs only after both steps succeed and receives the
loaded principal, verified claims, and sender information. It must return
`{:ok, non_nil_principal}` or `{:error, reason}`:

```elixir
auth:
  {AttestoMCP.Server.Phoenix, :protected_resource_options,
   [
     :my_app,
     [principal: {MyApp.MCPPrincipal, :finalize}]
   ]}

defmodule MyApp.MCPPrincipal do
  def finalize(loaded_principal, claims, _sender) do
    {:ok,
     %{
       account: loaded_principal,
       client_id: claims["client_id"]
     }}
  end
end
```

The function and MFA forms are strict three-argument callbacks; an MFA with
`extra_args` receives them after those three arguments. A malformed return or
exception denies authentication. Use the Plug-level [`authorize`
option](authorization.md#mount-authorization) for mount access policy that
should produce a neutral 403 rather than an invalid-token response.

## Named authorization profiles

One Phoenix host can serve multiple named profiles. The automatic integration
binds each protected-resource callback to the named profile loaded from the
`otp_app` passed to the helper, keeping those profiles isolated. It does not
select a profile from `conn.private`.

These bindings cover the DPoP, mTLS, URL, revocation, and principal callbacks.
Token signature verification uses the keystore carried by the derived
`Attesto.Config`; each named profile must therefore configure a keystore that
is safe to invoke without Phoenix request-local configuration.

## Several MCP servers in one host

The installer owns one generated mount. A host with several MCP resources can
wire them manually. Give every server a distinct registered name and session
namespace. The bundled Ecto adapter then keeps all sessions in the same
`attesto_mcp_sessions` table while its `{namespace, session_id}` key prevents a
session issued at one mount from being accepted at another:

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      MyApp.Repo,
      mcp_child(MyApp.MCP.Catalog, "mcp-catalog", MyApp.MCP.Catalog.registrations()),
      mcp_child(MyApp.MCP.Operations, "mcp-operations", MyApp.MCP.Operations.registrations()),
      mcp_child(MyApp.MCP.Preview, "mcp-preview", MyApp.MCP.Preview.registrations())
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
  end

  defp mcp_child(name, namespace, registrations) do
    {:ok, store} =
      AttestoMCP.Server.SessionStore.Ecto.new(
        repo: MyApp.Repo,
        namespace: namespace
      )

    {AttestoMCP.Server,
     name: name,
     registrations: registrations,
     session_store: {AttestoMCP.Server.SessionStore.Ecto, store},
     session_namespace: namespace}
  end
end
```

Replace the endpoint's ordinary `Plug.Parsers` declaration with the wrapper,
retaining the host's parser options. One wrapper accepts up to 32 unique static
MCP paths. It matches each decoded configured path as a segment prefix and
bypasses the prefix, trailing/repeated-slash equivalents, and every deeper child
path; parent paths and sibling segment prefixes still run the host parser.
Because this is a prefix-based body-parsing boundary, ordinary routes below a
configured prefix also bypass parsing and must not overlap it:

```elixir
plug AttestoMCP.Server.PhoenixParser,
  mcp_path: ["/mcp/catalog", "/mcp/operations", "/mcp/preview"],
  parsers: [:urlencoded, :multipart, :json],
  pass: ["*/*"],
  json_decoder: Phoenix.json_library(),
  body_reader: {AttestoPhoenix.DuplicateParameterGuard, :read_body, []}
```

Publish one path-specific protected-resource metadata document and one
protected forward per server. `root: false` avoids assigning the ambiguous
unsuffixed metadata document to any of the three resources:

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  use AttestoMCP.Router

  scope "/" do
    attesto_mcp_protected_resource_metadata "/mcp/catalog",
      scopes: ["catalog.mcp"],
      base_url: "https://mcp.example.com",
      issuer: "https://auth.example.com",
      root: false

    attesto_mcp_protected_resource_metadata "/mcp/operations",
      scopes: ["operations.mcp"],
      base_url: "https://mcp.example.com",
      issuer: "https://auth.example.com",
      root: false

    attesto_mcp_protected_resource_metadata "/mcp/preview",
      scopes: ["preview.mcp"],
      base_url: "https://mcp.example.com",
      issuer: "https://auth.example.com",
      root: false
  end

  forward "/mcp/catalog", AttestoMCP.Server.Plug,
    server: MyApp.MCP.Catalog,
    path: "/mcp/catalog",
    scopes_supported: ["catalog.mcp"],
    default_scopes: ["catalog.mcp"],
    auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
    resource: "/mcp/catalog",
    base_url: "https://mcp.example.com"

  forward "/mcp/operations", AttestoMCP.Server.Plug,
    server: MyApp.MCP.Operations,
    path: "/mcp/operations",
    scopes_supported: ["operations.mcp"],
    default_scopes: ["operations.mcp"],
    auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
    resource: "/mcp/operations",
    base_url: "https://mcp.example.com"

  forward "/mcp/preview", AttestoMCP.Server.Plug,
    server: MyApp.MCP.Preview,
    path: "/mcp/preview",
    scopes_supported: ["preview.mcp"],
    default_scopes: ["preview.mcp"],
    auth: {AttestoMCP.Server.Phoenix, :protected_resource_options, [:my_app]},
    resource: "/mcp/preview",
    base_url: "https://mcp.example.com"
end
```

Keep these routes outside browser-session and CSRF pipelines. Each metadata
path, Plug `:path`, protected resource, public origin, advertised scopes, and
server registration must agree for that mount.
