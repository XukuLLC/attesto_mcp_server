defmodule AttestoMCP.Server.Telemetry do
  @moduledoc """
  Telemetry helpers for protocol, auth, handler, and transport events.

  The `[:attesto_mcp_server, :auth, :authenticate]` span wraps every HTTP
  authentication: `:start`, then `:stop` with the elapsed `:duration`, an
  `:outcome` from a bounded set, the refusal's HTTP `:status`, and the
  authenticated `:binding` (`:bearer`, `:dpop`, or `:mtls`). The outcomes are
  `:ok`, `:missing_credentials`, `:invalid_token`, `:token_expired`,
  `:token_not_yet_valid`, `:invalid_audience`, `:invalid_issuer`,
  `:sender_constraint_mismatch`, `:invalid_dpop_proof`, `:dpop_replay`,
  `:dpop_nonce_required`, `:step_up_required`, `:policy_rejected`,
  `:insufficient_scope`, `:unauthenticated`, `:verifier_unavailable`,
  `:principal_unavailable`, `:verifier_failure`, `:principal_binding_failure`,
  and `:other`. Tokens,
  claims, principals, and error descriptions are never attached. The span
  covers credential verification, assign canonicalization, and the principal
  binding; mount authorization and route scopes keep their own events.

  The `[:attesto_mcp_server, :auth, :refusal]` event reports HTTP resource-server
  refusals with `%{count: 1}` and metadata carrying `:category`
  (`:invalid_credentials`, `:insufficient_scope`, or `:mount_policy`) and
  `:transport` (`:http`). When the refusal maps to the bounded diagnostic set,
  `:reason` is one of `:missing`, `:malformed`, `:expired`,
  `:audience_mismatch`, `:issuer_mismatch`, `:revoked`, `:signature_invalid`,
  or `:insufficient_scope`. `:client_id` and `:token_age_seconds` are attached
  only when cryptographic signature verification succeeded and a later claim,
  revocation, or scope check failed, and only when the verified token supplies
  a safe single-line `client_id` (at most 256 bytes) or a valid non-negative
  `iat`. Token contents, secrets, arbitrary claims, raw exceptions, and stack
  traces are never attached. Do not use `:client_id` as a metric label.
  A sanitized `client_id` is safe as structured telemetry metadata but is not
  quoted or escaped for a textual log format; handlers must escape it for their
  output sink.

  Both refusal and policy-failure events retain the mount's trusted
  `telemetry_metadata`, allowing a host with multiple MCP mounts to attribute
  the event without adding unbounded request data.

  The `[:attesto_mcp_server, :auth, :policy_failure]` event reports an invalid
  revocation result, a caught host-policy callback failure, or an HTTP verifier
  failure without including the callback reason, token claims, or principal.

  Rescued principal-policy exceptions add only their module as `:exception`.
  Throws and exits retain their existing metadata. Transient storage exceptions
  instead emit `[:attesto_mcp_server, :auth, :principal_unavailable]` with
  `%{count: 1}` and metadata `%{category: :principal_policy, error: :exception,
  exception: module}`. Both events inherit the authentication span's trusted
  `telemetry_metadata`. No exception messages or reason terms are emitted.

  The `[:attesto_mcp_server, :session_store, :failure]` event reports a
  session-store operation that failed or a corrupt persisted row discarded by
  the bundled Ecto adapter. Its failure-specific metadata contains only the
  bounded operation atom in `:source` and a neutral `:unavailable` or
  `:corrupt_discarded` outcome.

  The `[:attesto_mcp_server, :client_ip, :exception]` event reports an invalid
  return or caught failure from an explicitly configured client-address
  callback. It contains only the HTTP transport and a neutral outcome; callback
  values and failure details are not attached.

  The `[:attesto_mcp_server, :session_store, :cleanup]` heartbeat emits a
  `:start` event for every periodic expiry pass and a `:stop` event after the
  cleanup operation. The stop measurements contain a non-negative elapsed
  `:duration` for the store call, bounded return normalization, failure
  reporting, and namespace filtering, plus the bounded `:count` of sessions
  reaped for this server namespace. Start-event dispatch, local stream closing,
  and clustered close broadcast are excluded. Stop metadata reports `:success`
  or `:unavailable`. The cleanup implementation never adds session keys,
  records, principals, tenants, or adapter error details; explicitly configured
  trusted `telemetry_metadata` remains attached. A failed pass still emits the
  existing `session_store/failure` event.

  The `[:attesto_mcp_server, :url_elicitation_store, :cleanup]` heartbeat emits
  a `:start` event for every periodic expiry pass and a `:stop` event after the
  cleanup operation. The stop measurements contain a non-negative elapsed
  `:duration` for the store call, bounded return normalization, and failure
  reporting, plus the bounded `:count` of URL elicitations reaped for this
  server namespace. Stop metadata reports `:success` or `:unavailable`. The
  cleanup implementation never adds elicitation IDs, action names, staged fields,
  subject hashes, or adapter error details; explicitly configured trusted
  `telemetry_metadata` remains attached. A failed pass still emits the
  `[:attesto_mcp_server, :url_elicitation_store, :failure]` event.

  The `[:attesto_mcp_server, :url_elicitation_store, :failure]` event reports a
  URL-elicitation-store operation that failed. Its failure-specific metadata
  contains only the bounded operation atom in `:source` and a neutral
  `:unavailable` outcome.

  The `[:attesto_mcp_server, :event, :invalid_result]` event reports an MCP Events
  handler result that the server refused, which the client sees as an internal
  error. Metadata has the event type as `:primitive_identity`, the `:method`, and
  a `:reason`. When one event caused it, `:event_id` is the ID the handler gave
  it, cut to 256 characters, or `nil` when it gave none or one that is not a
  string. For `:payload_schema_mismatch`, `:detail` lists the failing
  fields and schema keywords, without values, for example `/id: type`.

  When `:exception_reporter` is configured as `{module, function, extra_args}`,
  `invoke_reporter/2` invokes `apply(module, function, [report | extra_args])`:
  the per-call `report` map first, then the configured `extra_args`.
  """

  alias AttestoMCP.Server.AuthRefusal

  @prefix [:attesto_mcp_server]
  @trusted_metadata_process_key {__MODULE__, :trusted_metadata}
  @allowed_metadata ~w(
    version protocol_version method transport status outcome duration count
    correlation_id category reason error kind source server primitive_type
    primitive_identity binding exception client_id token_age_seconds
  )a
  @reserved_metadata MapSet.new(@allowed_metadata ++ [:telemetry_metadata])
  @max_trusted_entries 16
  @max_trusted_key_bytes 64
  @max_trusted_value_bytes 256
  @known_methods MapSet.new([
                   "GET",
                   "POST",
                   "DELETE",
                   "ping",
                   "server/discover",
                   "initialize",
                   "notifications/initialized",
                   "notifications/cancelled",
                   "tools/list",
                   "tools/call",
                   "resources/list",
                   "resources/read",
                   "resources/templates/list",
                   "resources/subscribe",
                   "resources/unsubscribe",
                   "prompts/list",
                   "prompts/get",
                   "skills/list",
                   "skills/get",
                   "events/list",
                   "events/poll",
                   "events/stream",
                   "events/subscribe",
                   "events/unsubscribe",
                   "completion/complete",
                   "subscriptions/listen",
                   "logging/setLevel",
                   "catalog",
                   "legacy",
                   "handler",
                   "request_state_store"
                 ])

  @doc "Emits a safe event after removing credential and private payload fields."
  @spec execute(atom() | [atom()], map(), map()) :: :ok
  def execute(event, measurements \\ %{}, metadata \\ %{}) do
    :telemetry.execute(@prefix ++ List.wrap(event), measurements, safe_metadata(metadata))
  end

  @doc false
  # `:event_id` and `:detail` are added here and not to the allowed metadata,
  # whose keys hosts cannot use in their own `:telemetry_metadata`.
  def invalid_event_result(name, context, failure) do
    metadata =
      safe_metadata(%{
        method: protocol_method(Map.get(context, :method)),
        transport: Map.get(context, :transport, :core),
        correlation_id: correlation(Map.get(context, :request_id)),
        primitive_type: :event,
        primitive_identity: name,
        reason: failure.reason,
        telemetry_metadata: Map.get(context, :telemetry_metadata)
      })

    extra =
      failure
      |> Map.take([:event_id, :detail])
      |> Map.new(fn {key, value} -> {key, bounded_text(value)} end)

    :telemetry.execute(
      @prefix ++ [:event, :invalid_result],
      %{count: 1},
      Map.merge(metadata, extra)
    )
  end

  defp bounded_text(value) when is_binary(value),
    do: if(String.valid?(value), do: safe(value), else: nil)

  defp bounded_text(_value), do: nil

  @doc "Emits start/stop (or exception) events around a callback."
  @spec span(atom() | [atom()], map(), (-> {term(), map()}), keyword()) :: term()
  def span(event, metadata, fun, opts \\ []) do
    with_trusted_metadata(Map.get(metadata, :telemetry_metadata), fn ->
      do_span(event, metadata, fun, opts)
    end)
  end

  @doc false
  @spec with_trusted_metadata(map() | nil, (-> result)) :: result when result: var
  def with_trusted_metadata(metadata, fun) when is_function(fun, 0) do
    inherited = current_trusted_metadata()
    scoped = Map.merge(inherited, trusted_metadata(metadata))
    previous = Process.put(@trusted_metadata_process_key, scoped)

    try do
      fun.()
    after
      restore_trusted_metadata(previous)
    end
  end

  defp do_span(event, metadata, fun, opts) do
    event = List.wrap(event)
    started = System.monotonic_time()
    execute(event ++ [:start], %{system_time: System.system_time()}, metadata)

    try do
      {result, extra} = fun.()
      duration = System.monotonic_time() - started
      execute(event ++ [:stop], %{duration: duration}, Map.merge(metadata, safe_metadata(extra)))
      result
    catch
      kind, reason ->
        duration = System.monotonic_time() - started
        stacktrace = __STACKTRACE__
        source = List.first(event)

        execute(
          event ++ [:exception],
          %{duration: duration},
          metadata
          |> Map.put(:error, :exception)
          |> Map.put(:kind, kind)
          |> Map.put(:source, source)
        )

        reporter = Keyword.get(opts, :exception_reporter)

        if not is_nil(reporter) and not already_reported_exception?(kind, reason) do
          report_exception(
            reporter,
            source,
            kind,
            reason,
            stacktrace,
            metadata
          )

          mark_exception_reported(kind, reason)
        end

        :erlang.raise(kind, reason, stacktrace)
    end
  end

  @reported_exception_key {__MODULE__, :reported_exception}

  @doc false
  @spec clear_reported_exception() :: :ok
  def clear_reported_exception do
    Process.delete(@reported_exception_key)
    :ok
  end

  @doc false
  @spec consume_exception_reported?(atom(), term()) :: boolean()
  def consume_exception_reported?(kind, reason) do
    case Process.delete(@reported_exception_key) do
      {^kind, ^reason} -> true
      _ -> false
    end
  end

  defp already_reported_exception?(kind, reason) do
    Process.get(@reported_exception_key) == {kind, reason}
  end

  defp mark_exception_reported(kind, reason) do
    Process.put(@reported_exception_key, {kind, reason})
    :ok
  end

  @doc "Invokes an explicitly trusted host exception reporter without changing request behavior."
  @spec report_exception(term(), atom() | nil, atom(), term(), list(), map()) :: :ok
  def report_exception(nil, _source, _kind, _reason, _stacktrace, _metadata), do: :ok

  def report_exception(reporter, source, kind, reason, stacktrace, metadata) do
    report = %{
      source: source,
      kind: kind,
      reason: reason,
      stacktrace: stacktrace,
      metadata: safe_metadata(metadata)
    }

    try do
      invoke_reporter(reporter, report)
      :ok
    catch
      _kind, _reason ->
        execute(
          [:exception_reporter, :failure],
          %{count: 1},
          metadata
          |> Map.put(:source, source)
          |> Map.put(:outcome, :reporter_failure)
        )

        :ok
    end
  end

  @doc "Validates bounded host metadata that may be attached to every server event."
  @spec validate_trusted_metadata!(map() | nil) :: :ok
  def validate_trusted_metadata!(nil), do: :ok

  def validate_trusted_metadata!(metadata) when is_map(metadata) do
    valid? =
      map_size(metadata) <= @max_trusted_entries and
        Enum.all?(metadata, fn {key, value} ->
          valid_trusted_key?(key) and not reserved_metadata_key?(key) and
            valid_trusted_value?(value)
        end)

    if valid?,
      do: :ok,
      else:
        raise(
          ArgumentError,
          ":telemetry_metadata must contain at most 16 bounded scalar entries and no reserved keys"
        )
  end

  def validate_trusted_metadata!(_metadata) do
    raise ArgumentError, ":telemetry_metadata must be a map"
  end

  @doc false
  @spec protocol_method(term()) :: String.t() | :unknown
  def protocol_method(method) when is_binary(method) do
    if MapSet.member?(@known_methods, method), do: method, else: :unknown
  end

  def protocol_method(_method), do: :unknown

  @doc false
  @spec correlation(term()) :: String.t() | nil
  def correlation(id) when is_binary(id), do: "string:" <> id
  def correlation(id) when is_integer(id), do: "integer:" <> Integer.to_string(id)
  def correlation(_id), do: nil

  defp safe_metadata(metadata) when is_map(metadata) do
    safe =
      metadata
      |> Map.take(@allowed_metadata)
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        case safe_entry(key, value) do
          {:ok, safe_value} -> Map.put(acc, key, safe_value)
          :drop -> acc
        end
      end)

    trusted =
      current_trusted_metadata()
      |> Map.merge(trusted_metadata(Map.get(metadata, :telemetry_metadata)))

    Map.merge(trusted, safe)
  end

  defp safe_metadata(_), do: %{}

  defp safe_entry(:reason, value)
       when is_atom(value) and not is_boolean(value) and not is_nil(value),
       do: {:ok, value}

  defp safe_entry(:reason, _value), do: :drop

  defp safe_entry(:client_id, value) do
    case AuthRefusal.sanitize_client_id(value) do
      {:ok, client_id} -> {:ok, client_id}
      :error -> :drop
    end
  end

  defp safe_entry(:token_age_seconds, value) when is_integer(value) and value >= 0,
    do: {:ok, value}

  defp safe_entry(:token_age_seconds, _value), do: :drop

  defp safe_entry(key, value), do: {:ok, safe_field(key, value)}

  defp safe_field(:correlation_id, value) when is_binary(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp safe_field(:category, value) when is_atom(value), do: value
  defp safe_field(:error, value) when is_atom(value), do: value
  defp safe_field(:exception, value) when is_atom(value), do: value
  defp safe_field(:exception, _value), do: nil
  defp safe_field(:kind, value) when is_atom(value), do: value
  defp safe_field(:source, value) when is_atom(value), do: value
  defp safe_field(:server, value) when is_atom(value), do: value
  defp safe_field(:binding, value) when value in [:bearer, :dpop, :mtls], do: value
  defp safe_field(:binding, _value), do: nil

  defp safe_field(:primitive_type, value)
       when value in [:tool, :prompt, :resource, :template, :completion],
       do: value

  defp safe_field(:primitive_identity, value) when is_binary(value),
    do: safe(value)

  defp safe_field(_key, value), do: safe(value)

  defp safe(value) when is_binary(value) and byte_size(value) > 256,
    do: String.slice(value, 0, 256)

  defp safe(value) when is_binary(value), do: value

  defp safe(value) when is_atom(value) or is_number(value) or is_boolean(value) or is_nil(value),
    do: value

  defp safe(value) when is_list(value), do: Enum.map(value, &safe/1)

  defp safe(value) when is_map(value),
    do: Map.take(value, [:method, :transport, :protocol_version, :status, :outcome])

  defp safe(_), do: :opaque

  defp trusted_metadata(metadata)
       when is_map(metadata) and map_size(metadata) <= @max_trusted_entries do
    Enum.reduce(metadata, %{}, fn {key, value}, acc ->
      if valid_trusted_key?(key) and not reserved_metadata_key?(key) and
           valid_trusted_value?(value),
         do: Map.put(acc, key, value),
         else: acc
    end)
  end

  defp trusted_metadata(_metadata), do: %{}

  defp current_trusted_metadata do
    @trusted_metadata_process_key
    |> Process.get()
    |> trusted_metadata()
  end

  defp restore_trusted_metadata(nil), do: Process.delete(@trusted_metadata_process_key)

  defp restore_trusted_metadata(previous),
    do: Process.put(@trusted_metadata_process_key, previous)

  defp valid_trusted_key?(key) when is_atom(key),
    do: byte_size(Atom.to_string(key)) in 1..@max_trusted_key_bytes

  defp valid_trusted_key?(key) when is_binary(key),
    do: byte_size(key) in 1..@max_trusted_key_bytes and String.valid?(key)

  defp valid_trusted_key?(_key), do: false

  defp reserved_metadata_key?(key) when is_binary(key) do
    Enum.any?(@reserved_metadata, &(Atom.to_string(&1) == key))
  end

  defp reserved_metadata_key?(key), do: MapSet.member?(@reserved_metadata, key)

  defp valid_trusted_value?(value)
       when is_atom(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: true

  defp valid_trusted_value?(value) when is_binary(value),
    do: byte_size(value) <= @max_trusted_value_bytes and String.valid?(value)

  defp valid_trusted_value?(_value), do: false

  defp invoke_reporter(reporter, report) when is_function(reporter, 1), do: reporter.(report)

  defp invoke_reporter({module, function}, report)
       when is_atom(module) and is_atom(function),
       do: apply(module, function, [report])

  defp invoke_reporter({module, function, extra_args}, report)
       when is_atom(module) and is_atom(function) and is_list(extra_args),
       do: apply(module, function, [report | extra_args])

  defp invoke_reporter(_reporter, _report), do: :ok
end
