# Request metadata, guidance, and cache hints

These server options shape what a caller sees and what a handler learns about
the request. None of them grants access: every catalog and invocation check in
[Scopes and authorization](authorization.md) still applies.

| Need | Option |
| --- | --- |
| Read application metadata a client attached to a request | [`context.request_meta`](#request-metadata) |
| Explain the workflow to the current caller | [`instructions_provider`](#server-guidance) |
| Change a visible tool's title, description, icons, or metadata per caller | [`tool_presentation`](#tool-presentation) |
| Name the server and give it icons | [`server_name`, `server_version`, `server_icons`](#server-identity-and-icons) |
| Tell `2026-07-28` clients how long a result stays fresh | [`cache_policy`](#cache-hints) |

## Request metadata

Handlers and per-request callbacks receive `context.request_meta`, an
immutable snapshot of the request's `params["_meta"]` object with its JSON
string keys and values unchanged. A session-bound request without `_meta`
produces `%{}`. HTTP, stdio, and `AttestoMCP.Server.Test` dispatch expose the
same value.

```elixir
handler: fn _arguments, context ->
  purpose = context.request_meta["com.example/request-purpose"]
  {:ok, "recorded for #{purpose || "unspecified"}"}
end
```

The snapshot is client input. It is never merged into `principal`,
`principal_binding`, `tenant`, `scopes`, claims, sender constraints, or
`host_context`, and the server never derives an issuer, audience,
authorization decision, or outbound destination from it. Protocol keys such as
`io.modelcontextprotocol/protocolVersion` appear exactly as sent; the server's
validated interpretation stays in `context.protocol_version`,
`context.trace_context`, and `context.logging_level`.
`AttestoMCP.Server.RequestMeta.application/1` returns only keys outside the
reserved MCP names.

The complete `_meta` object must encode within `max_request_meta_bytes`
(65,536 bytes by default, configurable from 512 bytes up to `max_json_bytes`)
and the existing JSON depth and node bounds. Larger metadata returns invalid
params with reason `"request_meta_too_large"`; it is never truncated. Metadata
values are not added to logs, telemetry, error payloads, or response metadata.
`handler_task_init` runs before request validation and does not receive the
snapshot.

## Server guidance

`instructions` remains a static string. An `instructions_provider` callback
returns guidance for the current authenticated caller in modern
`server/discover` and session-bound `initialize`:

```elixir
instructions_provider: fn context ->
  if "reports.write" in context.scopes,
    do: {:ok, "Use draft_report before publish_report."},
    else: {:ok, "Reports are read-only for this account."}
end
```

The provider returns `{:ok, instructions}` (a non-empty UTF-8 string of at most
65,536 bytes), `:omit` to send none, or `{:error, reason}`. When configured it
supplies the instructions; the static string is used only without a provider,
and a failing provider never falls back to it. Errors, exceptions, exits,
throws, invalid values, and the request timeout return an internal error with
reason `"instructions_provider_failure"`. Session-bound `initialize` runs the
provider and checks the final reply size, including the stdio frame limit,
before committing the negotiated revision. A failure leaves the session
unnegotiated so a later valid `initialize` can succeed. Guidance is not an
authorization mechanism; every catalog and invocation check still applies.

## Tool presentation

`tool_presentation` customizes descriptors for tools the caller can already
see. It receives the tool's public descriptor and the request context:

```elixir
tool_presentation: fn tool, context ->
  case tool["name"] do
    "search" when context.tenant == "acct-eu" ->
      {:ok, %{"description" => "Search EU records.", "_meta" => %{"com.example/region" => "eu"}}}

    _other ->
      :default
  end
end
```

Overrides may set `"title"`, `"description"`, `"icons"`, and application
`"_meta"` keys, which merge over the registered `_meta`. Names, schemas,
annotations, `execution`, handlers, scopes, authorization callbacks, reserved
`_meta` keys, and unknown fields fail the whole list with
`"tool_presentation_failure"`; no partial catalog is returned. Scope clauses,
`authorize`, and HTTP definition policies run first, so hidden tools never
reach the callback, and `tools/call` repeats its own eligibility checks. The
callback runs for every visible tool on each `tools/list` page because the
customized catalog is part of the cursor fingerprint. Keep it cheap and
deterministic; a cursor stops working when the presentation it was issued for
changes. Registered definitions are never modified.

## Server identity and icons

`server_name`, `server_version`, and `server_icons` define the implementation
value sent in modern discovery, the `io.modelcontextprotocol/serverInfo`
stamp on modern results, and session-bound `initialize`:

```elixir
server_icons: [
  %{src: "https://example.com/icons/catalog.png", mime_type: "image/png", sizes: ["48x48"]},
  %{src: "https://example.com/icons/catalog-dark.svg", mime_type: "image/svg+xml", theme: "dark"}
]
```

Each configured icon `src` must be an absolute HTTP/HTTPS URL or a Base64 `data:` URI with
an `image/*` media type. `mimeType` must be an `image/*` type, `sizes` entries
are `"WxH"` or `"any"`, and `theme` is `"light"` or `"dark"`. At most 16
icons are accepted, with a 131,072-byte encoded budget. Empty icon and size
arrays are accepted, and size entries are bounded to 128 bytes. Icon URLs are never
fetched or resolved. `2025-06-18` initialization omits icons. A handler may
author its own `serverInfo` in a modern result's `_meta`; it is kept only when
every field satisfies the bounded MCP wire contract (`name`, `version`,
`title`, `description`, `websiteUrl`, and `icons`), and is otherwise replaced
by the configured value. Authored optional text and icon/size arrays may be
empty; authored MIME types and sizes do not acquire the stricter configured
image/size syntax rules. Implementation identity is display
metadata only. Icons on registered definitions keep their own registration checks.

## Cache hints

Modern complete results from `server/discover`, `tools/list`, `prompts/list`,
`resources/list`, `resources/templates/list`, `resources/read`, `skills/list`,
and `skills/get` carry `ttlMs` and `cacheScope`. The server does not cache responses. Without
`cache_policy` or a selected definition's `cache:` policy, `cache_ttl_ms`
(default `30_000`) and a private scope apply. `prompts/get` keeps emitting the same extra fields; it is not a
standard cacheable operation.

```elixir
cache_policy: [
  methods: %{
    "server/discover" => [ttl_ms: 300_000],
    "tools/list" => [ttl_ms: 60_000, scope: :public],
    "resources/read" => [ttl_ms: 5_000]
  },
  resolver: {MyApp.MCPCache, :policy, []},
  max_ttl_ms: 600_000
]
```

A resource or resource template may carry `cache: [ttl_ms: 1_000]` or
`cache: [scope: :private]`, even when no server-level `cache_policy` is set.
Precedence is the global default, then the method
policy, the definition policy, the optional resolver, and valid handler hints
on `resources/read`. Handler hints can shorten `ttlMs` or select
`"private"`; they cannot lengthen freshness or select `"public"`. The resolver
receives `%{method:, definition:, policy:}` and the request context and returns
`{:ok, policy}` or `:default`. A resolver failure produces `ttlMs: 0` with a
private scope for that response.

These constraints apply with or without `cache_policy`:

- Interim `input_required` results carry no hints, and otherwise cacheable
  complete results from a multi-round retry use `ttlMs: 0` and `"private"`.
  Completed tool retries discard authored hint extras; tool calls are not
  standard cacheable operations.
- `"public"` requires `allow_public_cache: true`, an explicit public choice,
  and a caller-independent response. A list is caller-independent only when
  no definition of that type has scope clauses or an `authorize` callback, no
  HTTP definition policy applies, and no presentation callback is configured.
  Paginated catalogs stay private on every page because their cursors bind the
  caller. A resource read requires an unrestricted selected definition and no
  potentially personalized result/content metadata. An authored implementation
  identity equal to the configured constant does not count as personalized;
  another identity or other handler metadata does. A method-level
  scope requirement does not make a result caller-dependent; a public hint
  lets shared caches serve it to callers without that scope, so choose public
  only for content you would publish.
- Output that includes `instructions_provider` or `tool_presentation` results
  is private, with `ttlMs: 0` unless a method policy, definition policy, or
  resolver supplies a TTL.
- Potentially personalized resource metadata is private and uses `ttlMs: 0`
  unless a method policy, definition policy, or resolver supplies a TTL.
- A list page with `nextCursor` is never fresher than the cursor lifetime,
  and a private hint is never fresher than the verified access token.
- Every page of one list request has the same scope, and a continuation is
  rejected if the effective scope changes.
- Session-bound results never carry `ttlMs` or `cacheScope`.

MCP cache hints do not authorize HTTP caching. Protected HTTP responses keep
`Cache-Control: private, no-store`. The `cache/choice` telemetry event reports
only the method, the chosen scope, and the policy source.
