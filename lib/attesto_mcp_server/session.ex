defmodule AttestoMCP.Server.Session do
  @moduledoc """
  Bounded session records for session-bound MCP revisions, with principal
  binding and expiry.

  Durable adapters store the versioned JSON-compatible value returned by
  `to_record/1`. Live stream references are intentionally excluded and must be
  reopened after a server or node restart. Unknown record fields are ignored;
  malformed or oversized current-version records fail closed. Higher integer
  format versions remain opaque and are preserved by the bundled stores.

  The `principal` field stores an identity binding, not necessarily the richer
  principal value exposed to request handlers. Plain-data bindings (binaries,
  numbers, atoms, proper lists, tuples, and plain maps without an atom
  `:__struct__` key) are encoded directly as bounded Erlang terms so records
  stay byte-compatible across nodes. Any binding that contains a struct (or
  collides with the canonical envelope) is converted at the boundary into a
  struct-free canonical plain-data map (`%{"$attesto_binding_v1" => ...}`)
  where structs become `{"s", module_name, fields_map}`, plain maps become
  `{"m", entries_map}`, tuples become `{"t", elements_list}`, and atoms become
  `{"a", atom_name}` while binaries, numbers, and proper lists keep their
  value types. Equality (`==`) on the converted form matches equality of the
  originals for every portable Elixir term kind.

  Restoring a binding validates the bounded external-term subset before calling
  `:erlang.binary_to_term/2`, rejects every map with an atom `:__struct__` key
  (no struct is ever materialised from persisted bytes), and never creates
  atoms from persisted data. A node that cannot safely decode an atom-bearing
  binding without creating an atom reports `:binding_unavailable`, and a node
  that encounters a legacy struct-bearing or unsupported binding reports
  `:invalid_binding`; in both cases, the server treats the session as not found
  for that request and leaves the durable record untouched until it expires on
  its own TTL.
  """

  alias AttestoMCP.Server.InteractionOwner

  @record_version 1
  @canonical_envelope_key "$attesto_binding_v1"
  @interaction_owner_module Atom.to_string(InteractionOwner)
  # Leave ample headroom below PostgreSQL's signed BIGINT ceiling for the
  # current epoch-millisecond timestamp when deriving expiry columns.
  @max_timeout_ms 9_000_000_000_000_000_000
  @max_binding_bytes 65_536
  @max_record_bytes 1_000_000
  @max_binding_scan_budget 10_000
  @legacy_versions ["2025-11-25", "2025-06-18"]
  @log_levels ["debug", "info", "notice", "warning", "error", "critical", "alert", "emergency"]
  @max_resource_subscriptions 128
  @max_resource_uri_bytes 4_096

  defstruct [
    :id,
    :principal,
    :tenant,
    :version,
    :initialized,
    :created_at,
    :last_seen,
    :absolute_timeout,
    :idle_timeout,
    :streams,
    :client_capabilities,
    :resource_subscriptions,
    :logging_level,
    :__stored_bindings__
  ]

  def new(principal, tenant, opts \\ []) do
    now = System.system_time(:millisecond)

    %__MODULE__{
      id: random_id(),
      principal: principal,
      tenant: tenant,
      version: nil,
      initialized: false,
      created_at: now,
      last_seen: now,
      absolute_timeout: Keyword.get(opts, :absolute_timeout) || 86_400_000,
      idle_timeout: Keyword.get(opts, :idle_timeout) || 1_800_000,
      streams: %{},
      client_capabilities: %{},
      resource_subscriptions: %{},
      logging_level: nil
    }
  end

  def valid?(%__MODULE__{} = session, now \\ System.system_time(:millisecond)) do
    now - session.created_at <= session.absolute_timeout and
      now - session.last_seen <= session.idle_timeout
  end

  @doc "Returns the largest session timeout accepted by all session stores."
  @spec max_timeout_ms() :: pos_integer()
  def max_timeout_ms, do: @max_timeout_ms

  @doc false
  @spec max_resource_uri_bytes() :: pos_integer()
  def max_resource_uri_bytes, do: @max_resource_uri_bytes

  @doc "Returns true when `id` matches the 32-character unpadded base64url session ID format."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(<<_::binary-size(32)>> = id), do: valid_base64url_bytes?(id)
  def valid_id?(_id), do: false

  defp valid_base64url_bytes?(<<>>), do: true

  defp valid_base64url_bytes?(<<byte, rest::binary>>)
       when byte in ?A..?Z or byte in ?a..?z or byte in ?0..?9 or byte in [?-, ?_],
       do: valid_base64url_bytes?(rest)

  defp valid_base64url_bytes?(_rest), do: false

  @doc "Checks the common positive, signed-BIGINT-safe session timeout range."
  @spec valid_timeout?(term()) :: boolean()
  def valid_timeout?(value), do: is_integer(value) and value in 1..@max_timeout_ms

  @doc false
  @spec record_version_status(term()) :: :current | :future | :invalid
  def record_version_status(%{"format_version" => version})
      when is_integer(version) and version > @record_version,
      do: :future

  def record_version_status(%{"format_version" => @record_version}), do: :current
  def record_version_status(_record), do: :invalid

  def touch(%__MODULE__{} = session) do
    %{session | last_seen: max(session.last_seen, System.system_time(:millisecond))}
  end

  @doc false
  @spec nil_principal?(term()) :: boolean()
  def nil_principal?(nil), do: true
  def nil_principal?(%InteractionOwner{principal_binding: nil}), do: true
  def nil_principal?(_principal), do: false

  def same_principal?(%__MODULE__{} = session, actual) do
    not session_nil_principal?(session) and not nil_principal?(actual) and
      compare_binding(session_wire_binding(session, :principal), actual)
  end

  def same_tenant?(%__MODULE__{} = session, actual) do
    compare_binding(session_wire_binding(session, :tenant), actual)
  end

  defp session_nil_principal?(%__MODULE__{
         principal: principal,
         __stored_bindings__: {stored_principal, _stored_tenant}
       })
       when principal === stored_principal do
    nil_principal?(principal) or canonical_nil_interaction_owner?(principal)
  end

  defp session_nil_principal?(%__MODULE__{principal: principal}),
    do: nil_principal?(principal)

  defp canonical_nil_interaction_owner?(%{
         @canonical_envelope_key =>
           {"s", @interaction_owner_module, %{{"a", "principal_binding"} => {"a", "nil"}}}
       }),
       do: true

  defp canonical_nil_interaction_owner?(_principal), do: false

  @doc false
  @spec validate_binding(term()) :: :ok | {:error, :binding_too_large | :nonportable_binding}
  def validate_binding(binding) do
    case encode_binding(binding) do
      {:ok, _encoded} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec encode_binding_for_store(term()) ::
          {:ok, String.t()} | {:error, :binding_too_large | :nonportable_binding}
  def encode_binding_for_store(binding), do: encode_binding(binding)

  @doc false
  @spec decode_binding_from_store(term()) ::
          {:ok, term()} | {:error, :binding_unavailable | :invalid_binding}
  def decode_binding_from_store(value), do: decode_binding(value)

  @doc false
  @spec decodable_bindings?(term()) :: boolean()
  def decodable_bindings?(%{"principal" => principal, "tenant" => tenant}) do
    match?({:ok, _}, decode_binding(principal)) and match?({:ok, _}, decode_binding(tenant))
  end

  def decodable_bindings?(_record), do: false

  @doc "Serializes persistent session state without live processes or callbacks."
  @spec to_record(t()) :: {:ok, map()} | {:error, term()}
  def to_record(%__MODULE__{} = session) do
    with true <- valid_timeout?(session.absolute_timeout),
         true <- valid_timeout?(session.idle_timeout),
         {:ok, principal} <- encode_session_binding(session, :principal),
         {:ok, tenant} <- encode_session_binding(session, :tenant) do
      record = %{
        "format_version" => @record_version,
        "id" => session.id,
        "principal" => principal,
        "tenant" => tenant,
        "protocol_version" => session.version,
        "initialized" => session.initialized,
        "created_at_ms" => session.created_at,
        "last_seen_ms" => session.last_seen,
        "absolute_timeout_ms" => session.absolute_timeout,
        "idle_timeout_ms" => session.idle_timeout,
        "client_capabilities" => session.client_capabilities,
        "resource_subscriptions" => session.resource_subscriptions,
        "logging_level" => session.logging_level
      }

      case Jason.encode(record) do
        {:ok, encoded} when byte_size(encoded) <= @max_record_bytes -> {:ok, record}
        _ -> {:error, :record_too_large}
      end
    else
      false -> {:error, :invalid_session_timeout}
      error -> error
    end
  end

  @doc "Restores a durable session record with empty live-stream state."
  @spec from_record(map()) :: {:ok, t()} | {:error, term()}
  def from_record(record) when is_map(record) do
    case record_version_status(record) do
      :current ->
        with :ok <- validate_record_size(record),
             :ok <- validate_record_fields(record),
             {:ok, principal} <- decode_binding(record["principal"]),
             {:ok, tenant} <- decode_binding(record["tenant"]) do
          {:ok,
           %__MODULE__{
             id: record["id"],
             principal: principal,
             tenant: tenant,
             version: record["protocol_version"],
             initialized: record["initialized"],
             created_at: record["created_at_ms"],
             last_seen: record["last_seen_ms"],
             absolute_timeout: record["absolute_timeout_ms"],
             idle_timeout: record["idle_timeout_ms"],
             streams: %{},
             client_capabilities: record["client_capabilities"],
             resource_subscriptions: record["resource_subscriptions"],
             logging_level: record["logging_level"],
             __stored_bindings__: {principal, tenant}
           }}
        end

      :future ->
        {:error, :unknown_record_version}

      :invalid ->
        {:error, :invalid_record}
    end
  end

  def from_record(_record), do: {:error, :invalid_record}

  @type t :: %__MODULE__{}

  defp validate_record_fields(record) do
    valid? =
      is_binary(record["id"]) and byte_size(record["id"]) in 1..256 and
        String.valid?(record["id"]) and
        record["protocol_version"] in [nil | @legacy_versions] and
        is_boolean(record["initialized"]) and valid_nonnegative?(record["created_at_ms"]) and
        valid_nonnegative?(record["last_seen_ms"]) and
        record["last_seen_ms"] >= record["created_at_ms"] and
        valid_timeout?(record["absolute_timeout_ms"]) and
        valid_timeout?(record["idle_timeout_ms"]) and
        is_map(record["client_capabilities"]) and
        valid_resource_subscriptions?(record["resource_subscriptions"]) and
        (is_nil(record["logging_level"]) or record["logging_level"] in @log_levels)

    if valid?, do: :ok, else: {:error, :invalid_record}
  end

  defp valid_nonnegative?(value), do: is_integer(value) and value >= 0

  defp validate_record_size(record) do
    case Jason.encode(record) do
      {:ok, encoded} when byte_size(encoded) <= @max_record_bytes -> :ok
      _ -> {:error, :invalid_record}
    end
  end

  defp valid_resource_subscriptions?(subscriptions) when is_map(subscriptions) do
    map_size(subscriptions) <= @max_resource_subscriptions and
      Enum.all?(subscriptions, fn {uri, subscribed?} ->
        is_binary(uri) and byte_size(uri) in 1..@max_resource_uri_bytes and String.valid?(uri) and
          subscribed? == true
      end)
  end

  defp valid_resource_subscriptions?(_subscriptions), do: false

  defp encode_session_binding(
         %__MODULE__{
           principal: principal,
           __stored_bindings__: {stored_principal, _stored_tenant}
         },
         :principal
       )
       when principal === stored_principal do
    encode_wire_binding(principal)
  end

  defp encode_session_binding(%__MODULE__{principal: principal}, :principal),
    do: encode_binding(principal)

  defp encode_session_binding(
         %__MODULE__{tenant: tenant, __stored_bindings__: {_stored_principal, stored_tenant}},
         :tenant
       )
       when tenant === stored_tenant do
    encode_wire_binding(tenant)
  end

  defp encode_session_binding(%__MODULE__{tenant: tenant}, :tenant),
    do: encode_binding(tenant)

  defp session_wire_binding(
         %__MODULE__{
           principal: principal,
           __stored_bindings__: {stored_principal, _stored_tenant}
         },
         :principal
       )
       when principal === stored_principal do
    if portable_wire_term?(principal), do: {:ok, principal}, else: :error
  end

  defp session_wire_binding(%__MODULE__{principal: principal}, :principal),
    do: prepare_binding(principal)

  defp session_wire_binding(
         %__MODULE__{tenant: tenant, __stored_bindings__: {_stored_principal, stored_tenant}},
         :tenant
       )
       when tenant === stored_tenant do
    if portable_wire_term?(tenant), do: {:ok, tenant}, else: :error
  end

  defp session_wire_binding(%__MODULE__{tenant: tenant}, :tenant),
    do: prepare_binding(tenant)

  defp compare_binding({:ok, expected}, actual) do
    case prepare_binding(actual) do
      {:ok, actual_wire} -> expected == actual_wire
      :error -> false
    end
  end

  defp compare_binding(:error, _actual), do: false

  defp encode_binding(term) do
    case prepare_binding(term) do
      {:ok, wire_term} -> encode_wire_binding(wire_term)
      :error -> {:error, :nonportable_binding}
    end
  rescue
    _ -> {:error, :nonportable_binding}
  end

  defp encode_wire_binding(term) do
    if portable_wire_term?(term) do
      encoded = :erlang.term_to_binary(term, [:deterministic])

      if byte_size(encoded) <= @max_binding_bytes,
        do: {:ok, Base.url_encode64(encoded, padding: false)},
        else: {:error, :binding_too_large}
    else
      {:error, :nonportable_binding}
    end
  rescue
    _ -> {:error, :nonportable_binding}
  end

  defp decode_binding(value) when is_binary(value) do
    with true <- byte_size(value) <= div(@max_binding_bytes * 4 + 2, 3),
         {:ok, binary} <- Base.url_decode64(value, padding: false),
         true <- byte_size(binary) <= @max_binding_bytes,
         false <- compressed_external_term?(binary) do
      case safe_decode_binding(binary) do
        {:ok, term} -> {:ok, term}
        {:error, :binding_unavailable} -> {:error, :binding_unavailable}
        {:error, :invalid_binding} -> {:error, :invalid_binding}
      end
    else
      _ -> {:error, :invalid_binding}
    end
  rescue
    _ -> {:error, :invalid_binding}
  end

  defp decode_binding(_value), do: {:error, :invalid_binding}

  defp compressed_external_term?(<<131, 80, _rest::binary>>), do: true
  defp compressed_external_term?(_binary), do: false

  defp safe_decode_binding(binary) do
    case scan_binding(binary) do
      :known ->
        decode_scanned_binding(binary)

      :unavailable ->
        {:error, :binding_unavailable}

      :invalid ->
        {:error, :invalid_binding}
    end
  end

  defp decode_scanned_binding(binary) do
    try do
      term = :erlang.binary_to_term(binary, [:safe])

      if portable_wire_term?(term), do: {:ok, term}, else: {:error, :invalid_binding}
    rescue
      _exception -> {:error, :invalid_binding}
    catch
      _kind, _reason -> {:error, :invalid_binding}
    end
  end

  # Validate the bounded, struct-free subset of ETF before calling
  # `binary_to_term(..., [:safe])` so disallowed tags (including executable
  # funs, pids, ports, refs, and any map with an atom `:__struct__` key) never
  # reach term decoding, while still distinguishing valid plain-data terms whose
  # atoms are not loaded on this node. The scanner uses
  # `binary_to_existing_atom/2`; it never creates atoms from persisted data.
  defp scan_binding(<<131, rest::binary>>) do
    case scan_portable_term(rest, 0, @max_binding_scan_budget) do
      {:ok, <<>>, status, _budget} -> status
      _ -> :invalid
    end
  end

  defp scan_binding(_binary), do: :invalid

  defp scan_portable_term(_binary, depth, _budget) when depth > 32,
    do: :invalid

  defp scan_portable_term(_binary, _depth, budget) when budget <= 0,
    do: :invalid

  defp scan_portable_term(<<97, _value, rest::binary>>, _depth, budget),
    do: {:ok, rest, :known, budget - 1}

  defp scan_portable_term(<<98, _value::binary-size(4), rest::binary>>, _depth, budget),
    do: {:ok, rest, :known, budget - 1}

  defp scan_portable_term(<<70, value::binary-size(8), rest::binary>>, _depth, budget) do
    if valid_float_external_term?(70, value),
      do: {:ok, rest, :known, budget - 1},
      else: :invalid
  end

  defp scan_portable_term(<<99, value::binary-size(31), rest::binary>>, _depth, budget) do
    if valid_float_external_term?(99, value),
      do: {:ok, rest, :known, budget - 1},
      else: :invalid
  end

  defp scan_portable_term(<<110, size, sign, rest::binary>>, _depth, budget)
       when sign in 0..1 and size <= byte_size(rest) do
    <<_digits::binary-size(^size), tail::binary>> = rest
    {:ok, tail, :known, budget - 1}
  end

  defp scan_portable_term(<<111, size::unsigned-big-32, sign, rest::binary>>, _depth, budget)
       when sign in 0..1 and size <= byte_size(rest) do
    <<_digits::binary-size(^size), tail::binary>> = rest
    {:ok, tail, :known, budget - 1}
  end

  defp scan_portable_term(<<109, size::unsigned-big-32, rest::binary>>, _depth, budget)
       when size <= byte_size(rest) do
    <<_value::binary-size(^size), tail::binary>> = rest
    {:ok, tail, :known, budget - 1}
  end

  defp scan_portable_term(<<77, size::unsigned-big-32, bits, rest::binary>>, _depth, budget)
       when bits == 8 and size > 0 and size <= byte_size(rest) do
    <<_value::binary-size(^size), tail::binary>> = rest
    {:ok, tail, :known, budget - 1}
  end

  defp scan_portable_term(<<107, size::unsigned-big-16, rest::binary>>, depth, budget)
       when size <= byte_size(rest) and size + 1 <= budget and (size == 0 or depth < 32) do
    <<_value::binary-size(^size), tail::binary>> = rest
    {:ok, tail, :known, budget - size - 1}
  end

  defp scan_portable_term(<<106, rest::binary>>, _depth, budget),
    do: {:ok, rest, :known, budget - 1}

  defp scan_portable_term(<<100, size::unsigned-big-16, rest::binary>>, _depth, budget)
       when size <= byte_size(rest) do
    <<value::binary-size(^size), tail::binary>> = rest
    scan_atom(value, :latin1, tail, budget - 1)
  end

  defp scan_portable_term(<<115, size, rest::binary>>, _depth, budget)
       when size <= byte_size(rest) do
    <<value::binary-size(^size), tail::binary>> = rest
    scan_atom(value, :latin1, tail, budget - 1)
  end

  defp scan_portable_term(<<118, size::unsigned-big-16, rest::binary>>, _depth, budget)
       when size <= byte_size(rest) do
    <<value::binary-size(^size), tail::binary>> = rest
    scan_atom(value, :utf8, tail, budget - 1)
  end

  defp scan_portable_term(<<119, size, rest::binary>>, _depth, budget)
       when size <= byte_size(rest) do
    <<value::binary-size(^size), tail::binary>> = rest
    scan_atom(value, :utf8, tail, budget - 1)
  end

  defp scan_portable_term(<<104, size, rest::binary>>, depth, budget),
    do: scan_terms(rest, size, depth + 1, budget - 1, :known)

  defp scan_portable_term(<<105, size::unsigned-big-32, rest::binary>>, depth, budget)
       when size <= byte_size(rest) do
    scan_terms(rest, size, depth + 1, budget - 1, :known)
  end

  defp scan_portable_term(<<108, size::unsigned-big-32, rest::binary>>, depth, budget)
       when size <= byte_size(rest) do
    with {:ok, tail, status, budget} <-
           scan_terms(rest, size, depth + 1, budget - 1, :known),
         <<106, remaining::binary>> <- tail do
      {:ok, remaining, status, budget}
    else
      _ -> :invalid
    end
  end

  defp scan_portable_term(<<116, size::unsigned-big-32, rest::binary>>, depth, budget)
       when size <= div(byte_size(rest), 2) do
    scan_map_entries(rest, size, depth + 1, budget - 1, :known)
  end

  defp scan_portable_term(_binary, _depth, _budget), do: :invalid

  defp scan_map_entries(rest, 0, _depth, budget, status),
    do: {:ok, rest, status, budget}

  defp scan_map_entries(rest, count, depth, budget, status) when count > 0 do
    case peek_atom_name(rest) do
      {:ok, "__struct__"} ->
        :invalid

      _ ->
        with {:ok, after_key, key_status, budget_after_key} <-
               scan_portable_term(rest, depth, budget),
             {:ok, after_val, val_status, budget_after_val} <-
               scan_portable_term(after_key, depth, budget_after_key) do
          scan_map_entries(
            after_val,
            count - 1,
            depth,
            budget_after_val,
            status |> merge_atom_status(key_status) |> merge_atom_status(val_status)
          )
        else
          _ -> :invalid
        end
    end
  end

  defp peek_atom_name(<<100, size::unsigned-big-16, rest::binary>>)
       when size <= byte_size(rest) do
    <<value::binary-size(^size), _tail::binary>> = rest
    {:ok, value}
  end

  defp peek_atom_name(<<115, size, rest::binary>>) when size <= byte_size(rest) do
    <<value::binary-size(^size), _tail::binary>> = rest
    {:ok, value}
  end

  defp peek_atom_name(<<118, size::unsigned-big-16, rest::binary>>)
       when size <= byte_size(rest) do
    <<value::binary-size(^size), _tail::binary>> = rest
    {:ok, value}
  end

  defp peek_atom_name(<<119, size, rest::binary>>) when size <= byte_size(rest) do
    <<value::binary-size(^size), _tail::binary>> = rest
    {:ok, value}
  end

  defp peek_atom_name(_binary), do: :none

  defp scan_terms(rest, 0, _depth, budget, status),
    do: {:ok, rest, status, budget}

  defp scan_terms(rest, count, depth, budget, status) when count > 0 do
    case scan_portable_term(rest, depth, budget) do
      {:ok, remaining, child_status, child_budget} ->
        scan_terms(
          remaining,
          count - 1,
          depth,
          child_budget,
          merge_atom_status(status, child_status)
        )

      :invalid ->
        :invalid
    end
  end

  defp scan_atom(value, encoding, rest, budget) do
    if valid_atom_bytes?(value, encoding) do
      status = if existing_atom?(value, encoding), do: :known, else: :unavailable
      {:ok, rest, status, budget}
    else
      :invalid
    end
  end

  defp valid_float_external_term?(tag, value) when tag in [70, 99] do
    case :erlang.binary_to_term(<<131, tag, value::binary>>, [:safe]) do
      decoded when is_float(decoded) -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    _kind, _reason -> false
  end

  defp valid_atom_bytes?(value, encoding) do
    converted = :unicode.characters_to_binary(value, encoding, :utf8)
    is_binary(converted) and String.valid?(converted) and String.length(converted) <= 255
  rescue
    _ -> false
  end

  defp existing_atom?(value, encoding) do
    _ = :erlang.binary_to_existing_atom(value, encoding)
    true
  rescue
    _ -> false
  catch
    _kind, _reason -> false
  end

  defp merge_atom_status(:unavailable, _other), do: :unavailable
  defp merge_atom_status(_other, :unavailable), do: :unavailable
  defp merge_atom_status(_left, _right), do: :known

  defp prepare_binding(term) do
    case inspect_input_term(term, 0, @max_binding_scan_budget) do
      {:ok, _remaining, true} ->
        wrap_canonical_binding(term)

      {:ok, _remaining, false} ->
        if canonical_envelope?(term),
          do: wrap_canonical_binding(term),
          else: {:ok, term}

      :error ->
        :error
    end
  end

  defp wrap_canonical_binding(term) do
    # Outer envelope map + "$attesto_binding_v1" key consume 2 nodes and 1 level.
    case canonicalize(term, 1, @max_binding_scan_budget - 2) do
      {:ok, canonical, _remaining} ->
        wire = %{@canonical_envelope_key => canonical}
        if portable_wire_term?(wire), do: {:ok, wire}, else: :error

      :error ->
        :error
    end
  end

  defp canonical_envelope?(%{@canonical_envelope_key => _value} = map) when map_size(map) == 1,
    do: true

  defp canonical_envelope?(_term), do: false

  defp inspect_input_term(_term, depth, _remaining) when depth > 32, do: :error
  defp inspect_input_term(_term, _depth, remaining) when remaining <= 0, do: :error

  defp inspect_input_term(term, _depth, remaining)
       when is_binary(term) or is_atom(term) or is_number(term),
       do: {:ok, remaining - 1, false}

  defp inspect_input_term(term, depth, remaining) when is_list(term) do
    inspect_input_list(term, depth, remaining - 1, false)
  end

  defp inspect_input_term(term, depth, remaining) when is_tuple(term) do
    inspect_input_list(Tuple.to_list(term), depth, remaining - 1, false)
  end

  defp inspect_input_term(term, depth, remaining) when is_map(term) do
    has_struct_key? = is_map_key(term, :__struct__)

    term
    |> :maps.to_list()
    |> Enum.flat_map(fn {key, value} -> [key, value] end)
    |> inspect_input_list(depth, remaining - 1, has_struct_key?)
  end

  defp inspect_input_term(_term, _depth, _remaining), do: :error

  defp inspect_input_list([], _depth, remaining, has_struct_key?),
    do: {:ok, remaining, has_struct_key?}

  defp inspect_input_list([head | tail], depth, remaining, has_struct_key?) do
    case inspect_input_term(head, depth + 1, remaining) do
      {:ok, next_remaining, child_struct_key?} ->
        inspect_input_list(tail, depth, next_remaining, has_struct_key? or child_struct_key?)

      :error ->
        :error
    end
  end

  defp inspect_input_list(_improper_tail, _depth, _remaining, _has_struct_key?), do: :error

  defp canonicalize(_term, depth, _budget) when depth > 32, do: :error
  defp canonicalize(_term, _depth, budget) when budget <= 0, do: :error

  defp canonicalize(term, _depth, budget) when is_binary(term) or is_number(term),
    do: {:ok, term, budget - 1}

  defp canonicalize(term, depth, budget) when is_atom(term) do
    if depth + 1 <= 32 and budget >= 3 do
      {:ok, {"a", Atom.to_string(term)}, budget - 3}
    else
      :error
    end
  end

  defp canonicalize(term, depth, budget) when is_list(term) do
    canonicalize_list(term, depth + 1, budget - 1, [])
  end

  defp canonicalize(term, depth, budget) when is_tuple(term) do
    if depth + 1 <= 32 and budget >= 3 do
      case canonicalize_list(Tuple.to_list(term), depth + 2, budget - 3, []) do
        {:ok, elements, remaining} -> {:ok, {"t", elements}, remaining}
        :error -> :error
      end
    else
      :error
    end
  end

  defp canonicalize(term, depth, budget) when is_struct(term) do
    if depth + 1 <= 32 and budget >= 4 do
      module_name = Atom.to_string(term.__struct__)

      case canonicalize_map_entries(Map.delete(term, :__struct__), depth + 2, budget - 4) do
        {:ok, fields, remaining} -> {:ok, {"s", module_name, fields}, remaining}
        :error -> :error
      end
    else
      :error
    end
  end

  defp canonicalize(term, depth, budget) when is_map(term) do
    if depth + 1 <= 32 and budget >= 3 do
      case canonicalize_map_entries(term, depth + 2, budget - 3) do
        {:ok, entries, remaining} -> {:ok, {"m", entries}, remaining}
        :error -> :error
      end
    else
      :error
    end
  end

  defp canonicalize(_term, _depth, _budget), do: :error

  defp canonicalize_list([], _depth, budget, acc), do: {:ok, Enum.reverse(acc), budget}

  defp canonicalize_list([head | tail], depth, budget, acc) do
    case canonicalize(head, depth, budget) do
      {:ok, converted, next_budget} ->
        canonicalize_list(tail, depth, next_budget, [converted | acc])

      :error ->
        :error
    end
  end

  defp canonicalize_list(_improper_tail, _depth, _budget, _acc), do: :error

  defp canonicalize_map_entries(map, depth, budget) do
    map
    |> :maps.to_list()
    |> Enum.reduce_while({:ok, %{}, budget}, fn {key, value}, {:ok, acc, rem_budget} ->
      with {:ok, converted_key, after_key} <- canonicalize(key, depth, rem_budget),
           {:ok, converted_val, after_val} <- canonicalize(value, depth, after_key) do
        {:cont, {:ok, Map.put(acc, converted_key, converted_val), after_val}}
      else
        :error -> {:halt, :error}
      end
    end)
  end

  defp portable_wire_term?(term),
    do: match?({:ok, _remaining}, portable_wire_term(term, 0, @max_binding_scan_budget))

  defp portable_wire_term(_term, depth, _remaining) when depth > 32, do: :error
  defp portable_wire_term(_term, _depth, remaining) when remaining <= 0, do: :error

  defp portable_wire_term(term, _depth, remaining)
       when is_binary(term) or is_atom(term) or is_number(term),
       do: {:ok, remaining - 1}

  defp portable_wire_term(term, depth, remaining) when is_list(term) do
    portable_wire_list(term, depth, remaining - 1)
  end

  defp portable_wire_term(term, depth, remaining) when is_tuple(term) do
    portable_wire_list(Tuple.to_list(term), depth, remaining - 1)
  end

  defp portable_wire_term(term, depth, remaining) when is_map(term) do
    if is_map_key(term, :__struct__) do
      :error
    else
      term
      |> :maps.to_list()
      |> Enum.flat_map(fn {key, value} -> [key, value] end)
      |> portable_wire_list(depth, remaining - 1)
    end
  end

  defp portable_wire_term(_term, _depth, _remaining), do: :error

  defp portable_wire_list([], _depth, remaining), do: {:ok, remaining}

  defp portable_wire_list([head | tail], depth, remaining) do
    case portable_wire_term(head, depth + 1, remaining) do
      {:ok, next_remaining} -> portable_wire_list(tail, depth, next_remaining)
      :error -> :error
    end
  end

  defp portable_wire_list(_improper_tail, _depth, _remaining), do: :error

  defp random_id do
    :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
  end
end
