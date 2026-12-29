# Conformance evidence

This is reproducible test evidence for `attesto_mcp_server` 3.7.0 (anchored to
the verified 3.1.1 release-snapshot commit below). It does not establish
certification, endorsement, or support for every optional MCP extension.

## Official runner v0.2.0 (2026-12-28, after 3.21.1)

`scripts/run_conformance_fixture.sh` against the released
`@modelcontextprotocol/conformance` v0.2.0 source
(`42652fa94e5797dab97380c765564ecb2d4ccbbe`, archive SHA-256
`ceb814d0036b64852a69c78591482268b65bcd698613c7f37f6dfcd7c3b3690d`), run on
the 3.21.1 tree with the changes listed under Unreleased in the changelog,
Elixir 1.20.5, OTP 29.2 and Node 24:

| Requirements | Selected | Scored | Not scored | Raw assertions | Result |
| --- | ---: | --- | --- | --- | --- |
| `2026-07-28` | 50 | 37/37 passed | 4 passed, 9 failed | 162 passed, 30 failed | exit 0 |
| `2025-11-25` | 33 | 30/30 passed | 3 passed, 0 failed | 80 passed, 0 failed | exit 0 |

The requirement sets are frozen at each revision's release, so v0.2.0 selects
the same scenarios as the alpha.12 source below and the counts match. The nine
unscored failures are the Tasks-extension scenarios; Tasks are disabled and not
advertised. No expected-failure file was used.

v0.2.0 has 65 server scenarios in all. The other 15 belong to earlier
revisions only, or to extensions: the three `sep-2640-skills-*` scenarios ran
and skipped their checks, because the fixture does not declare the skills
extension.

CI's `official-interop` job runs this source. The authorization-server DPoP
scenario below stays on the alpha.12 source with PR #396; v0.2.0 lists it under
`draft`.

## Official runner re-verification (2026-11-14, 3.7.0)

Re-running `scripts/run_conformance_fixture.sh` against the pinned
`@modelcontextprotocol/conformance@0.2.0-alpha.12` runner
(`c37eec888e1c6ff140af79987a40008548b7cc5f`) produced:

| Requirements | Selected | Scored | Not scored | Raw assertions | Result |
| --- | ---: | --- | --- | --- | --- |
| `2026-07-28` | 50 | 37/37 passed | 4 passed, 9 failed | 162 passed, 30 failed | exit 0 |
| `2025-11-25` | 33 | 30/30 passed | 3 passed, 0 failed | 80 passed, 0 failed | exit 0 |

The coordinated source installer gate (`scripts/check_installer_coordinated.sh`
against sibling `attesto`, `attesto_phoenix`, and `attesto_mcp` checkouts) also
passed on 2026-11-14.

## MCP Events

The pinned official runner does not score the MCP Events extension. The
repository's own tests cover it, including webhook delivery to a local TLS
receiver that checks signatures without using the server's signing code. They
are not a conformance score.

Webhook delivery differs from the extension draft in these places:

- `webhook-id` is the `eventId` by default, where the draft asks for a random
  value. Receivers in use reject a delivery where the two differ.
  `webhook_id: :random` follows the draft.
- `events/unsubscribe` succeeds when there is no such subscription, so a client
  can repeat it. The draft's error table lists `NotFound`.
- `Retry-After` is honored in seconds, not as a date.

## Release snapshot (2026-11-04)

- release commit: `7590405f5375c15d90d30a3164d894ba45b0a727`
- source fingerprint:
  `8d9e818b5263dde00b03dc6c9bb8c784f7cfd56909b996db5c6004f63f51bc6e`

This fingerprint covers the tracked code, configuration, tests, scripts, and
fixtures in the 3.1.1 release candidate. The package, installer, coordinated
source, and exact released-dependency OAuth gates described below were repeated
for this candidate.

The official runner scores and exact SDK smoke results below remain frozen
evidence for the tested `v2.4.0` candidate. They are not relabeled as 3.1.1
results. CI repeats those pinned interop lanes before release.

For the preceding 2.4.0 documentation update, all ten updated Livebook code
cells passed headlessly against public Hex
`attesto_mcp_server` 2.4.0, AttestoMCP 1.3.2, Attesto 2.2.2, Bandit 1.12.5,
and JSV 0.25.0 on Elixir 1.20.4/OTP 29.0.5. Two complete repeats also verified
cleanup, closed loopback ports, and restoration of prior static-keystore
configuration. These walkthrough checks are separate from the official MCP
results below. The setup guide's focused tool checks and stdio command passed,
and the documentation built with warnings treated as errors.

## Frozen official runner candidate (`v2.4.0`)

- release commit: `bef18c29cd51cd59936cc02a52aee5bc0e660b17`
- tested source fingerprint:
  `b1391d61552c8fae1ed5e94bd67d349c8e11f73f4eabb0ddee1fa9da12acefbc`
- official runner source: package version `0.2.0-alpha.12`, including PR #396
- runner commit: `c37eec888e1c6ff140af79987a40008548b7cc5f`
- runner archive SHA-256:
  `a890632d5d8c2576652cfd1fdccb11b2595a2e635e3a335c14e1a224b175548b`
- MCP expected-failure files or exemptions: none

This source pin is distinct from the published npm alpha.12 artifact, whose
`gitHead` is `f44482ba17df816d3176962a11cdf36aec9bda00`. The pinned source
contains the authorization-server DPoP scenario added by
[PR #396](https://github.com/modelcontextprotocol/conformance/pull/396).
Authorization-server scenarios have no official scored requirements; the server
scores below do not include authorization-server tests. The separate DPoP
authorization-server scenario passed all three checks as recorded below.

The fingerprint covers the tracked `mix.exs`, `config`, `lib`, `examples`,
`scripts`, `test`, and `fixtures` files:

```sh
git ls-files -z mix.exs config lib examples scripts test fixtures |
  xargs -0 shasum -a 256 |
  shasum -a 256
```

## Official server runner

| Requirements | Selected | Scored | Not scored | Raw assertions | Result |
| --- | ---: | --- | --- | --- | --- |
| `2026-07-28` | 50 | 37/37 passed | 4 passed, 9 failed | 162 passed, 30 failed | exit 0 |
| `2025-11-25` | 33 | 30/30 passed | 3 passed, 0 failed | 80 passed, 0 failed | exit 0 |

The 30 raw failures belong to nine Tasks-extension scenarios that are unscored
under `--requirements 2026-07-28`. Tasks are disabled and are not advertised.
This exclusion is specific to that requirements set. The unscored JSON Schema
and HTTP-header scenarios passed. No Tasks failure was ignored in the legacy run.

The 2.3.1 run recorded two modern SHOULD warnings because the frozen runner
sends `inputResponses` on the first call without obtaining or echoing request
state. The 2.4.0 console summary reports no per-check warning lines, so this
record does not restate them; the server still requires bound state for
retries and rejects `inputResponses` without it. Package regressions
cover valid retries that ignore unknown keys and request missing answers again,
preserving earlier validated answers and the original expiry.

To reproduce the runner setup:

```sh
RUNNER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mcp-conformance.XXXXXX")"
ARCHIVE="$RUNNER_DIR.tar.gz"
curl -fsSL \
  "https://github.com/modelcontextprotocol/conformance/archive/c37eec888e1c6ff140af79987a40008548b7cc5f.tar.gz" \
  -o "$ARCHIVE"
printf '%s  %s\n' \
  a890632d5d8c2576652cfd1fdccb11b2595a2e635e3a335c14e1a224b175548b \
  "$ARCHIVE" | sha256sum -c -
mkdir -p "$RUNNER_DIR"
tar -xzf "$ARCHIVE" -C "$RUNNER_DIR" --strip-components=1
(
  cd "$RUNNER_DIR"
  npx --yes npm@12.0.2 ci
  npx --yes npm@12.0.2 run build
)
scripts/run_conformance_fixture.sh "$RUNNER_DIR" 2026-07-28
scripts/run_conformance_fixture.sh "$RUNNER_DIR" 2025-11-25
```

## Official client SDKs

The authenticated fixture negotiated each scored revision, listed tools, called
`test_simple_text`, validated the response, and closed the connection using
these exact released SDK versions:

| Client | `2025-11-25` | `2026-07-28` |
| --- | --- | --- |
| `@modelcontextprotocol/client@2.0.0` | passed | passed |
| `mcp==2.1.1` | passed | passed |

The entrypoints are `scripts/client_smoke_ts.mjs`,
`scripts/client_smoke_python.py`, and `scripts/run_client_smoke_fixture.sh`.
This fixture internally mints a token and therefore covers authenticated protocol
interoperability without establishing OAuth token acquisition.

## Coordinated OAuth fixture

`fixtures/oauth_host` uses source-linked Attesto, AttestoClient,
AttestoPhoenix, AttestoMCP, and AttestoMCP.Server. Its five tests exercise
discovery, authorization code and PKCE, token acquisition through the real
client, ID-token verification, and authenticated MCP requests across both
scored revisions. Negative cases include wrong resources, PKCE, code replay,
DPoP key binding, nonce retry, proof replay, `ath`, HTTP method, and target URI.

Run `scripts/run_oauth_fixture.sh` with sibling family checkouts, or set
`ATTESTO_SOURCE_PATH`, `ATTESTO_CLIENT_SOURCE_PATH`,
`ATTESTO_PHOENIX_SOURCE_PATH`, and `ATTESTO_MCP_SOURCE_PATH` explicitly.
The in-process Req transport preserves the client discovery checks but does
not establish external TLS or an official authorization-server score.

## Official authorization-server DPoP scenario

The pinned source runner's `authorization --scenario dpop` passed three checks
with zero failures, warnings, or skips: asymmetric algorithm metadata, exclusion
of `none`/HMAC algorithms, and actual `token_type: DPoP`/JWT `cnf.jkt` binding.
The request trace includes discovery, PKCE authorization, a `use_dpop_nonce`
challenge, and a successful token exchange using a fresh proof with that nonce.
These are unscored checks and do not alter either MCP server score.

```sh
scripts/run_authorization_conformance_fixture.sh \
  "$RUNNER_DIR/dist/index.js" /path/to/empty-evidence-directory
```

The fixture starts a test-only HTTPS listener and trusts its temporary
certificate only in the runner subprocess. It cleans up the certificate, key,
and settings afterward. Its fixed-client policy does not advertise CIMD, so
this DPoP scenario does not establish the separate CIMD metadata check.

## JSON Schema corpus


The pinned official JSON Schema Test Suite commit is
`5b0ee1613e45fcc2bddac00e07c19cd49b00d8a8`. Across 46 required draft2020-12
files, the adapter passes 1,252 cases, with 49 explicit exclusions and zero
mismatches or exceptions. The exclusions cover external references and
unavailable dialects; they are recorded in
`test/support/json_schema_suite_exclusions.json`. The runner rejects stale
exclusions so newly supported cases cannot silently remain omitted.

```sh
mix run scripts/run_json_schema_suite.exs /path/to/JSON-Schema-Test-Suite
```

The corpus selects `formats: false` annotation semantics. Direct validation
and server tool input/output retain format assertions by default in 2.x.
Internal elicitation URLs and form responses always assert their formats.

The corpus also passed on Elixir 1.18.3/OTP 27.3 with JSV 0.24.0:
1,252 passes, the same 49 explicit exclusions, and zero mismatches or exceptions.

## Package gates

- All 879 checks (two doctests and 877 tests) passed in a complete run on
  Elixir 1.20.4/OTP 29. Forty-nine tests, including the optional
  PostgreSQL-backed tests, were skipped by their declared conditions. Coverage
  was 80.55%.
- The fixed embedded meta-schemas initialize at application startup under
  one ten-second total deadline. User-supplied schema compilation and
  evaluation retain their one-second deadlines. Cold-start and held-lock
  regressions passed; earlier attempts and their failures were retained
  separately from these complete runs.
- Dialyzer completed with zero errors and zero skips.
- Package construction, source/package hygiene, formatting, documentation,
  the production dependency tree check, and the Hex advisory audit passed.
- The published-dependency installer matrix and coordinated source installer
  checks passed.
- The coordinated OAuth fixture passed all five tests against the exact
  released family pins.
- Default strict Credo is not a passing gate. The repository does not
  configure Credo; a temporary default configuration reported style and
  complexity findings in both the baseline and candidate. This record does
  not claim lint cleanliness.

The frozen runner does not score `2025-06-18`. Package-owned HTTP, stdio,
lifecycle, revision-filtering, and configuration regressions cover that
revision without presenting an official runner score for it.
