# Production dependency inventory

## Declared dependency floors

These are the direct requirements in the 3.18.0 Hex package. The archive
omits `mix.lock`, so generate a release SBOM from the dependency graph
resolved for your build.

| Component | Declared range | License policy | Production path |
|---|---:|---|---|
| attesto | `>= 2.39.0 and < 3.0.0` | MIT | direct; attesto_mcp |
| attesto_mcp | `>= 2.15.0 and < 3.0.0` | MIT | direct |
| jose | `>= 1.11.13 and < 2.0.0` | MIT | direct |
| plug | `>= 1.20.6 and < 2.0.0` | Apache-2.0 | direct |
| jason | `>= 1.4.1 and < 2.0.0` | Apache-2.0 | direct |
| jsv | `~> 0.28.0` | Apache-2.0 | direct |
| idna | `~> 8.0` | MIT | direct; jsv |
| telemetry | `~> 1.2` | Apache-2.0 | direct |
| ecto | `>= 3.14.3 and < 4.0.0` | Apache-2.0 | optional direct |
| db_connection | `>= 2.10.3` | Apache-2.0 | optional direct |
| igniter | `>= 0.6.0 and < 0.8.1 or >= 0.8.4 and < 1.0.0` | MIT | optional installer |
| mint | `>= 1.12.0 and < 2.0.0` | Apache-2.0 | optional direct |

## Historical production dependency inventory (2.3.0 evidence)

This section is frozen evidence for the 2.3.0 release. It is not the current
dependency inventory or an evergreen SBOM. The declared ranges in
`mix.exs`, the release package metadata, and the consumer's resolved dependency
graph are authoritative for the current release.

This inventory records the public-Hex resolution observed locally on 2026-10-03,
before the coordinated releases, using `mix deps.get` and
`mix deps.tree --only prod`. The Hex package does not ship the repository's
project lockfile, so consumers resolve the declared version ranges.

| Component | Resolved version | License policy | Production path |
|---|---:|---|---|
| attesto_mcp | 1.3.0 | MIT | direct |
| attesto | 2.1.0 | MIT | attesto_mcp |
| jose | 1.11.12 | MIT | attesto_mcp; attesto |
| plug | 1.20.3 | Apache-2.0 | direct; attesto_mcp; attesto |
| jason | 1.4.5 | Apache-2.0 | direct |
| telemetry | 1.4.2 | Apache-2.0 | direct; attesto; plug |
| mime | 2.0.7 | Apache-2.0 | plug |
| plug_crypto | 2.2.0 | Apache-2.0 | plug |
| jsv | 0.25.0 | Apache-2.0 | direct |
| decimal | 3.1.1 | Apache-2.0 | jsv |
| abnf_parsec | 2.1.0 | MIT | jsv; texture |
| nimble_parsec | 1.4.2 | Apache-2.0 | abnf_parsec |
| texture | 2.0.0 | Apache-2.0 | jsv |
| idna | 7.1.0 | MIT | jsv |

The coordinated source tests additionally exercise Attesto 2.2.0,
AttestoMCP 1.3.1, AttestoClient 2.6.0, and AttestoPhoenix 3.4.0. Those source
versions are separate from the earlier public-Hex resolution above. The JSON
Schema evaluator and its five additional components are part of the base runtime.

All listed base-runtime components are MIT or Apache-2.0 compatible. Bandit,
Phoenix, ExDoc, and Dialyzer are development/test-only. Package tests and the
fresh generated host use Phoenix 1.8.13; reusable compatibility hosts also
exercise Phoenix 1.7.24 where required. Pinned `phx_new` 1.8.13 supplies the
fresh host. None is a runtime dependency. The base consumer runtime contains
no web server, and this package does not start an HTTP client, OAuth
authorization-server endpoint, or token-issuer endpoint. CI asserts the
web-server invariant against the production dependency tree.

Igniter is a declared optional, non-runtime MIT-licensed installer dependency
(`>= 0.6.0 and < 0.8.1 or >= 0.8.4 and < 1.0.0`; 0.8.4 in the observed
development resolution). Optional Mint requires `>= 1.10.2 and < 2.0.0`, with
1.11.0 resolved, to exclude the disclosed vulnerable HTTP-client versions.
The project-level
production tree displays its optional tooling graph, including Req, Finch, and
Mint; those are not part of the base consumer runtime and no Igniter or HTTP
client module is used by the server or protected-resource boundary. A consumer
does not pull this optional graph unless the host independently enables
Igniter. `attesto_phoenix` is detected only when the host already declares it;
it is not a root dependency of this package. The installer does not enable CIMD
or add Req by default; with explicit `--enable-cimd`, the host receives a direct
compatible Req dependency because the enabled default CIMD fetcher needs an
HTTP client at runtime. The reusable and generated-host compatibility checks
accepted public-Hex `attesto_phoenix` requirements overlapping
`>= 2.14.1 and < 4.0.0` and Req requirements overlapping
`>= 0.6.1 and < 1.0.0`; the exact floor check resolved `attesto_phoenix`
2.14.1, the current 2.x check resolved 2.14.2, the 3.x check resolved 3.1.0,
and the enabled CIMD path resolved Req 0.7.4. The 2.x hosts resolved Attesto
1.15.0, while the 3.x host resolved Attesto 2.0.1. Automatic routes call the
public AttestoPhoenix protected-resource APIs at request time so replay, nonce,
canonical-request, certificate, access-token revocation, and principal-loading
policies remain host-owned. The explicit-callback installer path does not add
either dependency.

Ecto is a declared optional Apache-2.0-licensed dependency
(`>= 3.14.3 and < 4.0.0`; 3.14.3 in the observed development resolution) used
only when a host selects the
bundled PostgreSQL session store. Its optional graph adds the Apache-2.0-
licensed Decimal 3.1.1 package and reuses Jason and Telemetry. SQL execution
and the PostgreSQL driver remain supplied by the host's existing Repo; this
package uses `ecto_sql` and Postgrex only in tests. The dependency-neutral
consumer lane verifies that neither Ecto nor the Ecto session adapter is
loaded when the host does not declare Ecto.

The declared package floor is Elixir 1.18 with OTP 27. The 2.3.0 local gates
passed on Elixir 1.18.3/OTP 27.3 and Elixir 1.20.4/OTP 29.1.1. CI independently
declares strict lanes for Elixir 1.18.3/OTP 27.3 and Elixir 1.20.4/OTP 29.0.5.
License and version claims above are tied to this resolution date. Dependency
constraints have changed since 2.3.0, so this evidence must not be used as a
current inventory. Release and deployment tooling should generate an SBOM
from the dependency graph resolved for that build.
