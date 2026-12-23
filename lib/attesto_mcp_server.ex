defmodule AttestoMCP.Server.API do
  @moduledoc """
  Stable host-facing facade for `AttestoMCP.Server`.

  Registration is performed before serving traffic. Definitions use JSON-style
  string keys for schemas and wire values. Handler callbacks receive a
  primitive-specific input plus an authorization context and return
  `{:ok, result}`, `{:error, reason}`, or the modern
  `{:input_required, requests}` MRTR form.

  The facade intentionally exposes no task profile in this release. Calls that
  would enable modern or legacy Tasks return the dated method-not-found result.

  Two-arity handler callbacks use `handler.(input, context)`; one-arity handlers
  receive only `input`, and MFA handlers follow the same input/context order. A
  tool's input is its arguments map. A prompt receives
  `%{name: name, arguments: arguments}`. A resource receives
  `%{uri: uri, params: template_params}`, and a completion receives
  `%{ref: ref, argument: argument, value: value, context: context}`. These
  envelopes use atom keys for their declared fields; a resource MRTR retry also
  carries its string-keyed input-response entries at the top level. Nested MCP
  values retain their JSON string keys by default. The server-wide
  `tool_argument_keys: :atoms` opt-in converts only literal, schema-declared
  property keys that already exist as atoms; it never creates atoms from
  schemas or client input. The callback context contains the
  complete authenticated principal, tenant, scopes, transport, negotiated
  version, request ID, `trace_context`, progress callback, and an optional
  stable `:principal_binding` supplied by the transport. The HTTP Plug always
  supplies that field, defaulting it to the complete principal when no binding
  callback is configured. It also supplies the Attesto assigns (`:attesto_mcp_claims`,
  `:attesto_mcp_scopes`, `:attesto_mcp_sender`, `:attesto_mcp_principal`, and
  `:attesto_context`) when the Plug boundary is used. The context also exposes
  the supervised server's `:max_json_bytes`, `:output_canonicalization`, and
  `:tool_argument_keys` values, and `:request_meta`, an immutable snapshot of
  the request's untrusted `params["_meta"]` object (see
  `AttestoMCP.Server.RequestMeta`). `AttestoMCP.Server.Result.tool_from_context/2,3`
  consumes the first two automatically; low-level constructors can still use
  them as explicit options. A successful callback
  returns `{:ok, result}`, an application failure returns `{:error, reason}`,
  and an interactive callback returns `{:input_required, request_map}` with
  typed MRTR request entries. An HTTP `context_builder` contributes only the
  nested `:host_context` map. Use `AttestoMCP.Server.Result.error/2` when an
  error message and stable code are intentionally safe to disclose.
  `:instructions_provider` and `:tool_presentation` customize server guidance
  and visible tool descriptors for the current caller
  (`AttestoMCP.Server.Presentation`); `:cache_policy` selects cache hints by
  operation and definition (`AttestoMCP.Server.CachePolicy`); `:server_icons`
  adds icons to the server's implementation identity; and
  `export_schema_dialect: true` makes the default JSON Schema 2020-12 dialect
  explicit in exported tool schemas without changing validation.
  For interactive workflows with `mode: "url"`, `AttestoMCP.Server.API` provides
  staged, single-use, subject-bound approval records via `stage_url_elicitation/5`,
  `resolve_url_elicitation/3`, and `consume_url_elicitation/3`.
  """

  @typedoc "A supervised server pid or a registered server name."
  @type server :: pid() | atom()

  @typedoc "A cache scope; string values are restricted to `\"private\"` or `\"public\"`."
  @type cache_scope :: :private | :public | String.t()

  @typedoc """
  A host callback: a function, `{module, function}`, or
  `{module, function, extra_args}`, invoked as
  `apply(module, function, call_args ++ extra_args)`.
  """
  @type host_callback :: function() | {module(), atom()} | {module(), atom(), list()}

  @typedoc """
  An MCP icon. `src` is an absolute HTTP/HTTPS URL or a Base64 `data:` URI with an
  `image/*` media type; `mimeType` (or `mime_type`), `sizes` (`"WxH"` or
  `"any"`), and `theme` (`"light"` or `"dark"`) are optional.
  """
  @type icon :: %{optional(atom() | String.t()) => String.t() | [String.t()]}

  @typedoc "One primitive registration accepted by the atomic batch and startup APIs."
  @type registration :: {atom(), String.t(), map() | keyword()}

  @typedoc """
  A supported server startup option and its value.

  With `:tool_schema_errors_as_results` set to `false` (the default),
  tool input schema failures return JSON-RPC `-32602`. Set it to `true`
  to receive an `isError` tool result when object or omitted arguments
  fail the schema. MCP 2025-11-25 and 2026-07-28 describe this tool result
  in Error Handling.
  MCP 2025-06-18 leaves the classification of input schema failures ambiguous.
  """
  @type server_option ::
          {:name, atom()}
          | {:protocol_versions, [String.t()]}
          | {:max_concurrency, pos_integer()}
          | {:per_principal_concurrency, pos_integer()}
          | {:request_timeout, non_neg_integer()}
          | {:max_request_timeout, pos_integer()}
          | {:client_request_timeout, pos_integer()}
          | {:legacy_initialized_grace_ms, non_neg_integer()}
          | {:session_idle_timeout, pos_integer()}
          | {:session_absolute_timeout, pos_integer()}
          | {:max_sessions_per_principal, pos_integer()}
          | {:max_legacy_streams_per_session, pos_integer()}
          | {:max_json_bytes, pos_integer()}
          | {:output_canonicalization, :strict | :json | :jason}
          | {:tool_argument_keys, :strings | :atoms}
          | {:tool_schema_errors_as_results, boolean()}
          | {:max_body_bytes, pos_integer()}
          | {:max_message_bytes, pos_integer()}
          | {:max_queue, pos_integer()}
          | {:stream_keepalive_ms, non_neg_integer()}
          | {:legacy_keepalive_ms, non_neg_integer()}
          | {:stream_queue_size, pos_integer()}
          | {:subscription_queue_size, pos_integer()}
          | {:event_poll_ms, pos_integer()}
          | {:event_heartbeat_ms, pos_integer()}
          | {:event_webhooks, keyword()}
          | {:rate_limits, map()}
          | {:rate_limit_ipv6_prefix, 1..128}
          | {:cursor_secret, binary()}
          | {:cursor_ttl, pos_integer()}
          | {:request_state_secret, binary()}
          | {:request_state_instance, binary()}
          | {:request_state_store, pid()}
          | {:clustered, boolean()}
          | {:request_state_ttl, pos_integer()}
          | {:scope_map, map()}
          | {:default_scopes, [String.t()]}
          | {:registrations, [registration()]}
          | {:session_store, AttestoMCP.Server.SessionStore.adapter()}
          | {:session_namespace, String.t()}
          | {:session_clustered, boolean()}
          | {:url_elicitation_store, AttestoMCP.Server.UrlElicitationStore.adapter()}
          | {:url_elicitation_max_entries, pos_integer()}
          | {:url_elicitation_max_bytes, pos_integer()}
          | {:telemetry_metadata, map()}
          | {:exception_reporter, term()}
          | {:handler_task_init, term()}
          | {:subscription_timeout, pos_integer()}
          | {:page_size, pos_integer()}
          | {:cache_ttl_ms, non_neg_integer()}
          | {:cache_scope, cache_scope()}
          | {:allow_public_cache, boolean()}
          | {:cache_policy, keyword() | map()}
          | {:max_request_meta_bytes, pos_integer()}
          | {:initialize_callback, (map(), map() -> :ok | {:error, term()})}
          | {:instructions, String.t()}
          | {:instructions_provider, host_callback()}
          | {:tool_presentation, host_callback()}
          | {:server_name, String.t()}
          | {:server_version, String.t()}
          | {:server_icons, [icon()]}
          | {:export_schema_dialect, boolean()}
          | {:capabilities, map()}
          | {:modern_tasks, false}
          | {:legacy_tasks, false}
  @typedoc "Keyword options accepted by `start_link/1`; task flags are disabled in this release."
  @type server_opts :: [server_option()]

  @typedoc "One conjunctive scope clause used by a primitive definition."
  @type scope_set :: [String.t()]

  @typedoc "A registered primitive definition with JSON-compatible fields. `required_scopes` is the primary all-of clause and `alternative_scope_sets` supplies bounded alternative all-of clauses."
  @type definition :: map() | keyword()

  @typedoc "Authorization and transport context passed to handlers."
  @type handler_context :: map()

  @typedoc "A text, image, audio, resource-link, or embedded-resource item."
  @type content_item :: map()

  @typedoc "A normalized tool result with content and optional structured output."
  @type tool_result :: map()

  @typedoc "A prompt message with a user or assistant role and content item."
  @type prompt_message :: map()

  @typedoc "A text or Base64 resource content entry."
  @type resource_content :: map()

  @typedoc "A modern result carrying resultType and protocol metadata."
  @type modern_result :: map()

  @typedoc "A normal, failed, or interactive handler return."
  @type handler_return ::
          {:ok, term()}
          | {:error, term()}
          | {:input_required, %{optional(String.t()) => map()}}

  @typedoc "A decoded JSON-RPC request, notification, or response."
  @type request :: map()

  @typedoc "Modern subscription category/resource filters."
  @type subscription_filter :: %{optional(String.t()) => boolean() | [String.t()]}

  @typedoc "A per-publication authorization callback applied to every matching subscriber."
  @type publish_option :: {:authorize, (map() -> boolean())}

  @typedoc "Interactive request-state and input-response payloads."
  @type mrtr_payload :: %{optional(String.t()) => term()}

  @doc """
  Starts the supervised, transport-neutral MCP server.

      iex> {:ok, server} = AttestoMCP.Server.API.start_link([])
      iex> is_pid(server)
      true
      iex> GenServer.stop(server)
      :ok
  """
  @spec start_link(server_opts()) :: GenServer.on_start()
  defdelegate start_link(opts \\ []), to: AttestoMCP.Server

  @doc "Returns a supervision child spec keyed by the optional registered server name."
  @spec child_spec(server_opts()) :: Supervisor.child_spec()
  defdelegate child_spec(opts \\ []), to: AttestoMCP.Server

  @doc """
  Registers a tool definition and publishes a modern catalog invalidation.

  The stored definition must fit the server's `:max_definition_bytes` (default
  1,000,000 bytes), and the count includes every variable an anonymous
  `:handler`, `:authorize` or `:cache` function captures, plus MFA arguments.
  A handler that captures a large value returns
  `{:error, :definition_too_large}`. Use a named function such as
  `&MyApp.Tools.handle/2` and load large data at call time instead. The same
  limit applies to every `register_*` function, `register_all/2` and
  `replace_catalog/2`.
  """
  @spec register_tool(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_tool(server, name, definition), to: AttestoMCP.Server

  @doc "Registers a static resource definition."
  @spec register_resource(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_resource(server, uri, definition), to: AttestoMCP.Server

  @doc "Registers a URI-template resource definition."
  @spec register_resource_template(server(), String.t(), definition()) ::
          :ok | {:error, term()}
  defdelegate register_resource_template(server, template, definition), to: AttestoMCP.Server

  @doc """
  Registers a prompt definition, including required and optional arguments.

  The handler input is `%{name: name, arguments: arguments}`. A definition may
  match an argument directly when it declares that argument as required, for
  example:

      handler: fn %{arguments: %{"topic" => topic}}, _context ->
        {:ok, [%{"role" => "user", "content" => %{"type" => "text", "text" => topic}}]}
      end

  Use `Map.get(arguments, "topic")` instead when the argument is optional.
  """
  @spec register_prompt(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_prompt(server, name, definition), to: AttestoMCP.Server

  @doc "Registers a completion handler tied to an explicit prompt/template reference."
  @spec register_completion(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_completion(server, name, definition), to: AttestoMCP.Server

  @doc """
  Atomically registers an MCP App tool and its `ui://` HTML resource.

  Set `:html` to a UTF-8 document with an opening `<html>` tag or to a callback
  such as `fn -> File.read(path) end`. A callback accepts no request arguments
  and returns the document, `{:ok, document}`, or `{:error, reason}`. The
  `{module, function}` and `{module, function, args}` forms follow
  `AttestoMCP.Server.HostCallback`.

  Registration validates a string immediately. For a callback, it checks the
  arity and validates the returned document on each authorized `resources/read`.
  The server supplies the URI, media type, and UI metadata in both cases.
  Hosts may cache the document, so keep caller-specific data in tool results.
  """
  @spec register_app(server(), String.t(), definition(), definition()) ::
          :ok | {:error, term()}
  defdelegate register_app(server, tool_name, tool_definition, app_definition),
    to: AttestoMCP.Server

  @doc "Builds startup registrations with the same HTML options as `register_app/4`."
  @spec app_registrations(String.t(), definition(), definition()) ::
          {:ok, [registration()]} | {:error, term()}
  defdelegate app_registrations(tool_name, tool_definition, app_definition),
    to: AttestoMCP.Server

  @doc """
  Like `app_registrations/3`, but raises on invalid registration input.
  An HTML callback runs only when the resource is read. Its errors follow
  the normal resource handler error path.
  """
  @spec app_registrations!(String.t(), definition(), definition()) :: [registration()]
  defdelegate app_registrations!(tool_name, tool_definition, app_definition),
    to: AttestoMCP.Server

  @doc """
  Marks one `{:tool, name, definition}` registration as callable by MCP Apps
  on the same server connection. The tool has no linked resource.

  Sets `_meta.ui.visibility` to `["app"]` and preserves other metadata.
  Raises `ArgumentError` for a non-tool registration, repeated keyword fields,
  conflicting or invalid `_meta`, or an existing `ui` or `ui/resourceUri` entry.
  The registry still validates the tool when the catalog is installed.

  Clients without MCP Apps support cannot list or call the tool. An app-capable
  host must omit it from the model's tool list. Configure the tool's own
  scopes and authorization callback as usual.
  """
  @spec app_only!({:tool, String.t(), definition()}) :: {:tool, String.t(), map()}
  defdelegate app_only!(registration), to: AttestoMCP.Server

  @doc """
  Returns whether the current client declares support for MCP App HTML.

  Checks the `io.modelcontextprotocol/ui` extension for
  `text/html;profile=mcp-app` in the handler context's client capabilities.
  This uses the same check as tool listing and dispatch. Use it to select
  presentation details while keeping a meaningful text result for every client.
  A capability declaration alone does not authorize a caller.
  """
  @spec apps_supported?(handler_context()) :: boolean()
  defdelegate apps_supported?(context), to: AttestoMCP.Server

  @doc """
  Atomically registers an MCP Skill and its integrity-bound resources.

  Enforces the Skills extension's 512-file and 16 MiB package ceiling. Because
  inline static file contents are stored in the server registry, each resource
  definition is also bounded by `:max_definition_bytes` (default 1,000,000
  bytes) and the complete catalog by `:max_catalog_bytes` (default 8,000,000
  bytes) and 1,000 total registrations; raise those server options or register
  `{:skill, uri, definition}` with named-function resource handlers for larger
  files.
  """
  @spec register_skill(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_skill(server, uri, package), to: AttestoMCP.Server

  @doc "Builds startup registrations for an MCP Skill without mutating a server."
  @spec skill_registrations(String.t(), definition()) ::
          {:ok, [registration()]} | {:error, term()}
  defdelegate skill_registrations(uri, package), to: AttestoMCP.Server

  @doc "Builds startup registrations for an MCP Skill, raising on invalid input."
  @spec skill_registrations!(String.t(), definition()) :: [registration()]
  defdelegate skill_registrations!(uri, package), to: AttestoMCP.Server

  @doc """
  Registers an event type for the MCP Events extension (`2026-07-28` only).

  The first registered event type makes the server advertise
  `io.modelcontextprotocol/events` and answer `events/list`, `events/poll` and
  `events/stream`. The first type that offers `:webhook` adds
  `events/subscribe` and `events/unsubscribe`. The extension is in beta.

      API.register_event(server, "incident.created", %{
        description: "A new incident was opened",
        input_schema: %{
          "type" => "object",
          "properties" => %{"service" => %{"type" => "string"}}
        },
        payload_schema: %{
          "type" => "object",
          "properties" => %{"id" => %{"type" => "string"}},
          "required" => ["id"]
        },
        required_scopes: ["incidents:read"],
        handler: &MyApp.Incidents.events/2
      })

  `:delivery` is `[:poll, :push]` by default and may name any of `:poll`,
  `:push` and `:webhook`. `:webhook` requires the `:event_webhooks` server
  option; see [Webhook delivery](usage.md#webhook-delivery).

  The handler receives the request and the handler context. The request has
  `:arguments`, `:cursor`, `:max_age_ms`, `:max_events`, `:mode` (`:poll`,
  `:push` or `:webhook`) and `:opening`, which is `true` on the run that opens a
  subscription. It returns `{:ok, batch}`:

    * `:events` - up to `:max_events` events after `:cursor`, oldest first. Each
      has `:event_id`, `:timestamp` (a `DateTime` or an ISO 8601 string) and
      `:data`, and may have its own `:cursor` and `:_meta`. Use the source
      system's stable ID as `:event_id`, since clients deduplicate on it. It is
      a string of 1 to 256 bytes. `:data` has to match `:payload_schema`.
    * `:cursor` - the position after those events. Required.
    * `:has_more` - `true` when more events are ready now.
    * `:truncated` - `true` when events after the given cursor were skipped.
    * `:next_poll_ms` - when to ask again; `:event_poll_ms` by default.

  One invalid event refuses the whole batch. The cursor does not move, so the
  subscription stays at that event until the handler returns something valid. The
  `[:attesto_mcp_server, :event, :invalid_result]` telemetry event names the event
  and the reason; see [Serving MCP Events](usage.md#serving-mcp-events).

  A `nil` request cursor means "start from now": return the current cursor and
  no events. For a cursor you cannot use, return the current cursor, no events
  and `truncated: true`.

  Return `{:error, AttestoMCP.Server.Result.error(message, code)}` for a failure
  the client may read. Any other error reason is reported as a generic internal
  error.

  All delivery modes use the same handler. For a push stream or a webhook the
  server runs it every `:next_poll_ms`, and at once after `notify_event/2`. Each
  run on a stream checks the access token, scopes and `:authorize` again. A
  webhook has no token to check, so the `:authorize` callback of
  `:event_webhooks` answers for the principal instead. Check access to the given
  arguments in the handler and return `{:error, :forbidden}` to refuse; on an
  open stream or a webhook this ends the subscription.
  """
  @spec register_event(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_event(server, name, definition), to: AttestoMCP.Server

  @doc """
  Tells the push streams and webhook workers on this node that an event type
  has new events.

  This only makes them run their handler sooner. Other nodes pick the events up
  at their next interval, or sooner if the application calls this function there
  too.
  """
  @spec notify_event(server(), String.t()) :: :ok | {:error, term()}
  defdelegate notify_event(server, name), to: AttestoMCP.Server

  @doc """
  Registers a JSON-RPC request method defined by an MCP extension.

      API.register_method(server, "com.example/reports/export", %{
        extension: "com.example/reports",
        required_scopes: ["reports:read"],
        params_schema: %{
          "type" => "object",
          "properties" => %{"id" => %{"type" => "string"}},
          "required" => ["id"]
        },
        handler: &MyApp.Reports.export/2
      })

  `:extension`, `:required_scopes` and `:handler` are required, and the scope
  list cannot be empty. The server advertises the extension with empty settings;
  configure them under `capabilities: %{"extensions" => ...}`.

  The method name needs at least one `/`, and its first segment cannot be one
  that MCP defines, such as `tools` or `events`. A caller without the scopes gets
  an insufficient-scope error, over HTTP a 403 challenge. `:authorize` can hide
  the method from a caller.

  The handler receives the params without `_meta`, and the handler context. It
  returns `{:ok, map}` or `{:error, reason}`. The method is available on every
  enabled protocol revision.
  """
  @spec register_method(server(), String.t(), definition()) :: :ok | {:error, term()}
  defdelegate register_method(server, method, definition), to: AttestoMCP.Server

  @doc "Registers one primitive of a supported type."
  @spec register(server(), atom(), String.t(), definition()) :: :ok | {:error, term()}
  def register(server, type, identity, definition),
    do: AttestoMCP.Server.register(server, type, identity, definition)

  @doc "Atomically registers a bounded primitive batch with coalesced invalidations."
  @spec register_all(server(), [registration()]) :: :ok | {:error, term()}
  defdelegate register_all(server, registrations), to: AttestoMCP.Server

  @doc "Atomically replaces the complete primitive catalog from one bounded batch."
  @spec replace_catalog(server(), [registration()]) :: :ok | {:error, term()}
  defdelegate replace_catalog(server, registrations), to: AttestoMCP.Server

  @doc "Dispatches one decoded request through the shared protocol core."
  @spec dispatch(server(), request(), handler_context(), keyword()) :: term()
  def dispatch(server, request, context \\ %{}, opts \\ []),
    do: AttestoMCP.Server.dispatch(server, request, context, opts)

  @doc """
  Returns the client's declared settings for an MCP extension as `{:ok, settings}`.

  Uses the negotiated client capabilities for a session-bound request and the
  validated per-request client capabilities for a modern request. Returns
  `:error` when the extension is absent or has no valid settings object. An
  empty settings object declares support. Extension settings are client input.
  """
  @spec client_extension(handler_context(), String.t()) :: {:ok, map()} | :error
  def client_extension(%{client_capabilities: %{"extensions" => extensions}}, id)
      when is_map(extensions) and is_binary(id) do
    case Map.fetch(extensions, id) do
      {:ok, settings} when is_map(settings) -> {:ok, settings}
      _ -> :error
    end
  end

  def client_extension(_context, _id), do: :error

  @doc "Returns the registered primitive snapshot."
  @spec snapshot(server()) :: map()
  def snapshot(server), do: AttestoMCP.Server.snapshot(server)

  @doc "Returns bounded public counters for active work and transport state."
  @spec stats(server()) :: map()
  def stats(server), do: AttestoMCP.Server.stats(server)

  @doc "Returns one bounded page of active legacy session IDs for operator tooling."
  @spec active_session_ids(server(), keyword()) ::
          {:ok, %{session_ids: [String.t()], next_cursor: String.t() | nil}}
          | {:error, :invalid_options | :session_store_unavailable | :unsupported}
  def active_session_ids(server, opts \\ []),
    do: AttestoMCP.Server.active_session_ids(server, opts)

  @doc "Returns normalized startup options used by Plug and stdio adapters."
  @spec options(server()) :: keyword()
  def options(server), do: AttestoMCP.Server.options(server)

  @doc "Creates a principal-binding/tenant-bound legacy session."
  @spec new_session(server(), term(), term(), keyword()) :: {:ok, struct()} | {:error, term()}
  def new_session(server, principal, tenant \\ nil, opts \\ []),
    do: AttestoMCP.Server.new_session(server, principal, tenant, opts)

  @doc "Looks up a session only for its principal binding and tenant."
  @spec get_session(server(), String.t(), term(), term()) :: {:ok, struct()} | {:error, term()}
  def get_session(server, id, principal, tenant \\ nil),
    do: AttestoMCP.Server.get_session(server, id, principal, tenant)

  @doc "Deletes a legacy session and its owned streams."
  @spec delete_session(server(), String.t()) :: :ok | {:error, term()}
  defdelegate delete_session(server, id), to: AttestoMCP.Server

  @doc """
  Queues a filtered modern notification and publishes its legacy event.

  An optional `:authorize` callback is combined with each stream's captured
  delivery authorization for both modern and legacy subscribers. Only a
  literal `true` permits delivery; callback failures suppress it. Its context
  keeps `required_scopes` as the primary all-of clause and adds
  `required_scope_sets` with every accepted clause.
  """
  @spec publish(server(), map(), [publish_option()]) :: :ok | {:error, term()}
  def publish(server, notification, opts \\ []),
    do: AttestoMCP.Server.publish(server, notification, opts)

  @doc "Closes a modern subscription."
  @spec close_subscription(server(), term()) :: :ok | {:error, term()}
  defdelegate close_subscription(server, id), to: AttestoMCP.Server

  @doc "Closes a modern subscription owned by the given sink process."
  @spec close_subscription(server(), term(), pid()) :: :ok | {:error, term()}
  defdelegate close_subscription(server, id, owner), to: AttestoMCP.Server

  @doc "Cancels a modern subscription."
  @spec cancel_subscription(server(), term()) :: :ok | {:error, term()}
  defdelegate cancel_subscription(server, id), to: AttestoMCP.Server

  @doc "Cancels a modern subscription owned by the given sink process."
  @spec cancel_subscription(server(), term(), pid()) :: :ok | {:error, term()}
  defdelegate cancel_subscription(server, id, owner), to: AttestoMCP.Server

  @doc """
  Cancels a request owned by the supplied principal binding.

  When the transport configures `:principal_binding`, pass the derived binding
  rather than the complete loaded principal. Otherwise pass the principal used
  when the request started.
  """
  @spec cancel_request(server(), term(), term()) :: :ok | {:error, term()}
  defdelegate cancel_request(server, principal, request_id), to: AttestoMCP.Server

  @doc """
  Stages a URL elicitation record before returning a mode: "url" input request.
  """
  @spec stage_url_elicitation(server(), map(), String.t(), map(), keyword()) ::
          {:ok, %{id: String.t(), expires_at_ms: non_neg_integer()}} | {:error, term()}
  defdelegate stage_url_elicitation(server, context, action, fields, opts \\ []),
    to: AttestoMCP.Server.UrlElicitation

  @doc """
  Resolves a staged URL elicitation record for the host's approval page.
  Supply `InteractionOwner.from_context/1` from verified browser identity;
  a bare binding matches only records staged without other identity fields.
  """
  @spec resolve_url_elicitation(server(), String.t(), term()) ::
          {:ok, %{action: String.t(), fields: map(), expires_at_ms: non_neg_integer()}}
          | {:error, :not_found | :foreign | :consumed | :expired | :store_unavailable}
  defdelegate resolve_url_elicitation(server, id, principal_binding),
    to: AttestoMCP.Server.UrlElicitation

  @doc """
  Atomically consumes a staged URL elicitation record upon confirmation.
  Supply the independently authenticated, matching `InteractionOwner`.
  """
  @spec consume_url_elicitation(server(), String.t(), term()) ::
          {:ok, %{action: String.t(), fields: map(), expires_at_ms: non_neg_integer()}}
          | {:error, :not_found | :foreign | :consumed | :expired | :store_unavailable}
  defdelegate consume_url_elicitation(server, id, principal_binding),
    to: AttestoMCP.Server.UrlElicitation
end
