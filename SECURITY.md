# Security policy

HTTP traffic enters the approved `AttestoMCP.Plug.ProtectResource` boundary
before body decoding and protocol dispatch; its prepared dynamic authorization
API receives route-derived scopes. Configure a trusted static or
runtime-resolved resource origin behind TLS-terminating proxies,
an Attesto issuer, sender constraints, replay/nonce checks, and least-privilege
scopes. Do not put credentials, proofs, request state, or private content in
logs or telemetry. Hosts using definition-scoped grants may explicitly set the
Plug `scope_policy` for the supported catalog and selected tool/resource
methods. Selected definitions are resolved before retry-state consumption and
authorized through the prepared boundary; denied and unknown definitions have
the same neutral protocol result. Omit this option to retain generic method
scopes, and never overlap it with `scope_map` (including an empty entry).
Modern subscriptions use configured `default_scopes` instead of generic
category scopes when no non-empty `scope_map["subscriptions/listen"]` entry
exists. A non-empty method entry is additive to generic category scopes, and
`subscription_scopes` are always additive. Modern delivery rechecks that
opening union plus notification requirements; resource updates also require the
generic resource scope and any matched definition scopes. Legacy
subscription-notification delivery reauthorizes catalog events with their
generic category scope; resource-update notifications also require any matched
definition scopes. If a Phoenix endpoint parses bodies before the router,
install the configured decoded path-prefix parser bypass (including every
deeper child path) or enforce an equally strict parser limit before relying on
the Plug's authenticate-before-decode guarantee. This bypass is a body-parsing
boundary, not proof of router ownership; ordinary routes below the prefix also
bypass parsing and must not overlap it.
Definitions with empty required scopes are authenticated-only only under
explicit definition policy; defaults and empty map entries retain generic scope
checks. Report security issues privately to the maintainers.

`alternative_scope_sets` is an OR of complete all-of clauses, not a list of
independent scopes. Keep each alternative least-privilege and review broader
administrative clauses deliberately. The server applies the same bounded
clauses to catalogs, selected lookups, templates, subscriptions, and both
protocol eras, then runs a definition's `authorize` callback once after one
clause succeeds. Alternatives never weaken token validation, sender binding,
revocation, principal loading, or request reauthentication.

Set `scopes_supported` per MCP mount when the authorization server issues
custom grants. Advertising generic package scopes for a custom-scope resource
can make discovery-driven clients request an unusable grant. When
AttestoPhoenix owns a reused metadata route, its protected-resource
configuration is authoritative.

A resolver-backed `:auth` may provide its absolute canonical resource or base
origin at runtime. Treat that callback and its configuration source as part of
the security boundary. The server requires exact agreement with the mounted
path and any static resource/origin value, and uses the same resolved identifier
for metadata and audience verification. Do not use `allow_dynamic_origin` in
production or derive an audience from an untrusted Host header. In that
development mode only requests whose `Host` is in `:allowed_hosts` (loopback
names by default) are answered; the `Origin` check alone cannot stop a page
whose DNS name was rebound to the loopback address.

The server-wide `max_json_bytes` budget defaults to 2,000,000 bytes and accepts
values from 512 through 64,000,000 bytes. The minimum leaves room for a bounded
protocol error. HTTP `max_body_bytes` and `max_message_bytes` must be positive;
stdio `max_message_bytes` must be at least 512 bytes. None may exceed the
supervised server's selected budget. The message limit still governs JSON-RPC
decoding. Raising the budget increases peak allocation and
response-amplification exposure; set only the smallest value required. Keep an
upstream parser's limit at least as strict as the MCP Plug and preserve the
authenticate-before-body-read ordering.

Every successful result is bounded again after protocol, cache, and server
identity fields are added. This final check applies to modern and legacy
responses, including aggregate catalog pages and completion values; a result
that no longer fits is replaced with a bounded internal protocol error.

An HTTP `context_builder` receives the authenticated connection and may return
application data for handlers. The returned map is available only at
`context.host_context`; it cannot replace authenticated identity, grants, or
Attesto assigns. A non-map return or callback failure stops dispatch and emits
only a generic client response. Use `AttestoMCP.Server.Result.error/2` only for
bounded failure text and codes intentionally safe to disclose.

Content and result constructors validate protocol data; they do not decide
whether data is safe to disclose. Keep secrets and untrusted diagnostic detail
out of text, resources, annotations, and `_meta`. Binary constructors accept an
already encoded canonical padded-Base64 value, so hosts remain responsible for
content classification and media-type policy. JSON Schema defaults are never
inserted by dispatch. The opt-in property-default helper is bounded and
revalidates its result, but defaults remain host-authored input and must not
carry authority or bypass authorization checks.

External legacy-session adapters are part of the security boundary. They must
implement atomic update and expiry callbacks, preserve unknown record fields,
keep `{namespace, session_id}` as data rather than atoms, and enforce access
controls appropriate to their backend. Cluster mode requires a shared adapter,
explicit namespace, and the same explicit shared cursor secret (at least 16
bytes) on every node; startup refuses a missing or short secret. A
load-balanced multi-node deployment serving stateless `2026-07-28` requests
also needs the same explicit cursor secret on every node when cursors may cross
nodes, even with `session_clustered` false. Cursors bind to final visible
catalog content rather than node-local mutation history; peers may reach
identical content through different registration histories when the content and
pagination context agree. Deterministic continuation assumes all nodes use the
same OTP major, and a mixed-major rolling upgrade may invalidate in-flight
cursors. Since 0.12.0, peer catalog drift cannot reduce publisher-required
scopes; drain mixed old/new clusters rather than rely on them for resource
notifications. Stream processes are node-local and must reconnect after
failover; never treat a session identifier as authorization.

`replace_catalog/2` atomically swaps the in-memory definition catalog, but the
host remains responsible for the trusted source of those definitions. Validate
that a generated replacement contains every intended authorization clause and
handler before applying it; omitted definitions are removed. Failed and no-op
replacements do not advance the revision or emit catalog invalidations.

## Runtime floor

Every outbound TLS connection a host makes alongside this package, such as
authorization-server metadata and JWKS fetches, rides Erlang/OTP `ssl`, and any
TLS termination or client-certificate verification on the BEAM node uses
Erlang/OTP `ssl`, `public_key`, and `inet_drv`. Earlier 2026 OTP advisories
allowed a TLS client to skip server authentication: CVE-2026-55953 (TLS 1.2 and
DTLS client accepts an unoffered anonymous cipher suite; fixed in OTP
27.3.4.15, 28.5.0.4, 29.0.4) and CVE-2026-89422 (TLS 1.3 client skips server
authentication on an unsolicited `pre_shared_key` extension; fixed in OTP
27.3.4.18, 28.5.0.7, 29.1.1). Five December 2026 OTP advisories are fixed in
OTP 27.3.4.21, 28.5.0.10, and 29.2: CVE-2026-129343 (`public_key`
`pkix_path_validation` computes permitted name-constraint subtree intersections
wrongly, letting a leaf certificate carry a `dNSName`, URI, or `rfc822Name`
disallowed by a subordinate CA, affecting every caller of
`:public_key.pkix_path_validation` including TLS client-certificate
verification), CVE-2026-130425 (`public_key` reads the signature algorithm for
certificates, CRLs, and OCSP responses from the outer unsigned
`signatureAlgorithm` field without comparing it with the signed field or issuer
key for EdDSA, ML-DSA, and SLH-DSA issuers), CVE-2026-123639 (`ssl` performs a
quadratic number of signature verifications when building candidate paths from
unordered or extra peer certificates before a trust decision, affecting TLS
clients contacting a hostile server and servers requesting client
certificates), CVE-2026-128875 (heap buffer overflow in `inet_drv` TCP packet
parsing with `{read_ahead, false}` and `asn1`/`line`/`http` packet modes; no
fix exists for OTP 26), and CVE-2026-133565 (`{packet, 4}` length wrap exposes
VM memory when `packet_size` is near `UINT_MAX`). Run this package on OTP
27.3.4.21, 28.5.0.10, or 29.2 or later, which also carry the October 2026 `ssl`
and `inets` fixes. OTP 26 has received no security patches since OTP 29.0
shipped.

When hosting the Plug over Bandit, use Bandit `>= 1.16.0` (`>= 1.16.0 and < 2.0.0`)
and hpax `>= 1.1.1`. Bandit 1.14.1 accumulates HTTP/2 request bodies into a
single binary instead of retaining per-frame chunks across small DATA frames
(GHSA-pxjf-g536-7r93), and Bandit 1.16.0 accepts HTTP/1 headers up to 32,768
bytes by default, which RFC 9449 DPoP proofs signed with ML-DSA keys need.
hpax 1.1.1 bounds the HTTP/2 header compression state that a client controls
(EEF-CVE-2026-139970, EEF-CVE-2026-144493).

## Post-quantum deployment posture

For new HTTP deployments, prefer a fully patched runtime on OTP 28.5 or later
linked to OpenSSL 3.5 or later and RFC 10024 hybrid TLS. The server inherits
registered signature handling and policy from `attesto`; it defines no
MCP-specific key or signature format. RFC 9964 ML-DSA remains opt-in and
outside the FAPI 2.0 allowlist. See the core
[post-quantum deployment guide](https://github.com/XukuLLC/attesto/blob/main/guides/post_quantum.md).
