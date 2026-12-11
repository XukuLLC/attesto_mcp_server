defmodule AttestoMCP.Server.SessionStore.ETS do
  @moduledoc "Private in-memory session store used by default."
  use GenServer

  @behaviour AttestoMCP.Server.SessionStore
  alias AttestoMCP.Server.Session
  @max_list 1_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def save(store, key, record), do: GenServer.call(store, {:save, key, record})

  @impl true
  def save_below_principal_limit(store, key, record, limit),
    do: GenServer.call(store, {:save_below_principal_limit, key, record, limit})

  @impl true
  def load(store, key), do: GenServer.call(store, {:load, key})

  @impl true
  def delete(store, key), do: GenServer.call(store, {:delete, key})

  @impl true
  def list_active(store), do: GenServer.call(store, :list_active)

  @impl true
  def count_active(store), do: GenServer.call(store, :count_active)

  @impl true
  def count_active(store, namespace),
    do: GenServer.call(store, {:count_active, namespace})

  @impl true
  def count_active_for_principal(store, principal),
    do: GenServer.call(store, {:count_active_for_principal, principal})

  @impl true
  def count_active_for_principal(store, namespace, principal),
    do: GenServer.call(store, {:count_active_for_principal, namespace, principal})

  @impl true
  def list_active_keys(store, namespace, cursor, limit) do
    if valid_page_part?(namespace) and (is_nil(cursor) or valid_page_part?(cursor)) and
         is_integer(limit) and limit in 1..@max_list do
      GenServer.call(store, {:list_active_keys, namespace, cursor, limit})
    else
      {:error, :invalid_page}
    end
  end

  @impl true
  def update_ttl(store, key, now), do: GenServer.call(store, {:update_ttl, key, now})

  @impl true
  def update(store, key, fun), do: GenServer.call(store, {:update, key, fun})

  @impl true
  def cleanup_expired(store), do: GenServer.call(store, :cleanup_expired)

  @impl true
  def init(_opts),
    do: {:ok, %{records: %{}, cleanup_queue: :queue.new(), queued: MapSet.new()}}

  @impl true
  def handle_call({:save, key, record}, _from, state) do
    state = enqueue_new_key(state, key)
    {:reply, :ok, put_in(state, [:records, key], record)}
  end

  def handle_call(
        {:save_below_principal_limit, {namespace, _id} = key, record, limit},
        _from,
        state
      )
      when is_binary(namespace) and is_map(record) and is_integer(limit) and limit > 0 do
    now = System.system_time(:millisecond)
    principal = record["principal"]

    count =
      Enum.count(state.records, fn
        {{^namespace, _existing_id}, existing} ->
          existing["principal"] == principal and not expired?(existing, now)

        _entry ->
          false
      end)

    cond do
      not is_binary(principal) ->
        {:reply, {:error, :invalid_record}, state}

      count >= limit ->
        {:reply, :limit_reached, state}

      true ->
        state = enqueue_new_key(state, key)
        {:reply, :ok, put_in(state, [:records, key], record)}
    end
  end

  def handle_call({:save_below_principal_limit, _key, _record, _limit}, _from, state),
    do: {:reply, {:error, :invalid_record}, state}

  def handle_call({:load, key}, _from, state) do
    reply =
      case state.records,
        do: (
          %{^key => record} ->
            case Session.record_version_status(record) do
              :invalid -> :not_found
              _ -> {:ok, record}
            end

          _ ->
            :not_found
        )

    state =
      if reply == :not_found and Map.has_key?(state.records, key) and
           Session.record_version_status(state.records[key]) == :invalid do
        delete_record(state, key)
      else
        state
      end

    {:reply, reply, state}
  end

  def handle_call({:delete, key}, _from, state) do
    state = %{
      state
      | records: Map.delete(state.records, key),
        cleanup_queue: :queue.delete(key, state.cleanup_queue),
        queued: MapSet.delete(state.queued, key)
    }

    {:reply, :ok, state}
  end

  def handle_call(:list_active, _from, state) do
    now = System.system_time(:millisecond)
    {_expired, state} = cleanup_records(state, now, @max_list, [])

    records =
      state.records
      |> Enum.take(@max_list)
      |> Enum.reject(fn {_key, record} -> expired?(record, now) end)

    {:reply, {:ok, records}, state}
  end

  def handle_call(:count_active, _from, state) do
    now = System.system_time(:millisecond)
    count = count_active_records(state.records, :all, :all, now)
    {:reply, {:ok, count}, state}
  end

  def handle_call({:count_active, namespace}, _from, state) do
    now = System.system_time(:millisecond)
    count = count_active_records(state.records, namespace, :all, now)
    {:reply, {:ok, count}, state}
  end

  def handle_call({:count_active_for_principal, principal}, _from, state) do
    case Session.encode_binding_for_store(principal) do
      {:ok, encoded_principal} ->
        now = System.system_time(:millisecond)
        count = count_active_records(state.records, :all, encoded_principal, now)
        {:reply, {:ok, count}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:count_active_for_principal, namespace, principal}, _from, state) do
    case Session.encode_binding_for_store(principal) do
      {:ok, encoded_principal} ->
        now = System.system_time(:millisecond)
        count = count_active_records(state.records, namespace, encoded_principal, now)
        {:reply, {:ok, count}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:list_active_keys, namespace, cursor, limit}, _from, state) do
    now = System.system_time(:millisecond)

    page =
      state.records
      |> Enum.flat_map(fn
        {{^namespace, id} = key, record} when is_binary(id) ->
          if valid_page_part?(id) and not expired?(record, now), do: [key], else: []

        _entry ->
          []
      end)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.drop_while(fn {_namespace, id} -> is_binary(cursor) and id <= cursor end)
      |> Enum.take(limit + 1)

    keys = Enum.take(page, limit)
    next_cursor = if length(page) > limit, do: keys |> List.last() |> elem(1)

    {:reply, {:ok, %{keys: keys, next_cursor: next_cursor}}, state}
  end

  def handle_call({:update_ttl, key, now}, _from, state) do
    update_record(state, key, fn record ->
      case Session.record_version_status(record) do
        :future ->
          # A node that cannot decode this record must neither rewrite nor
          # delete it during a touch. Return the opaque record so callers can
          # distinguish preservation from an absent row.
          :preserve

        :invalid ->
          # Invalid version markers are corrupt, not opaque future records.
          # Remove them as one atomic store operation.
          :delete

        :current ->
          # The expiry decision must include time spent waiting in the GenServer
          # mailbox. Otherwise a delayed refresh could revive an already-expired
          # session. A refresh can arrive out of order across callers, so never
          # move last_seen backwards.
          effective_now = max(now, System.system_time(:millisecond))

          cond do
            expired?(record, effective_now) ->
              :delete

            Session.decodable_bindings?(record) ->
              {:ok, Map.put(record, "last_seen_ms", max(record["last_seen_ms"], now))}

            true ->
              # Preserve records whose bindings this node cannot decode without
              # deleting or rewriting them; they expire on their own TTL.
              :preserve
          end
      end
    end)
  end

  def handle_call({:update, key, fun}, _from, state) do
    update_record(state, key, fn record ->
      case Session.record_version_status(record) do
        :future -> :preserve
        :invalid -> :delete
        :current -> fun.(record)
      end
    end)
  end

  def handle_call(:cleanup_expired, _from, state) do
    now = System.system_time(:millisecond)
    {expired, state} = cleanup_records(state, now, @max_list, [])
    {:reply, {:ok, Enum.reverse(expired)}, state}
  end

  defp count_active_records(records, namespace, principal, now) do
    Enum.count(records, fn {key, record} ->
      namespace_matches?(key, namespace) and principal_matches?(record, principal) and
        not expired?(record, now)
    end)
  end

  defp namespace_matches?(_key, :all), do: true
  defp namespace_matches?({namespace, _id}, namespace), do: true
  defp namespace_matches?(_key, _namespace), do: false

  defp principal_matches?(_record, :all), do: true
  defp principal_matches?(record, principal), do: record["principal"] == principal

  defp enqueue_new_key(state, key) do
    if MapSet.member?(state.queued, key) do
      state
    else
      %{
        state
        | cleanup_queue: :queue.in(key, state.cleanup_queue),
          queued: MapSet.put(state.queued, key)
      }
    end
  end

  defp delete_record(state, key) do
    %{
      state
      | records: Map.delete(state.records, key),
        cleanup_queue: :queue.delete(key, state.cleanup_queue),
        queued: MapSet.delete(state.queued, key)
    }
  end

  defp cleanup_records(state, _now, 0, expired), do: {expired, state}

  defp cleanup_records(state, now, remaining, expired) do
    case :queue.out(state.cleanup_queue) do
      {:empty, _queue} ->
        {expired, state}

      {{:value, key}, queue} ->
        state = %{state | cleanup_queue: queue}

        case state.records do
          %{^key => record} ->
            if expired?(record, now) do
              state = %{
                state
                | records: Map.delete(state.records, key),
                  queued: MapSet.delete(state.queued, key)
              }

              cleanup_records(state, now, remaining - 1, [key | expired])
            else
              state = %{state | cleanup_queue: :queue.in(key, state.cleanup_queue)}
              cleanup_records(state, now, remaining - 1, expired)
            end

          _ ->
            state = %{state | queued: MapSet.delete(state.queued, key)}
            cleanup_records(state, now, remaining - 1, expired)
        end
    end
  end

  defp update_record(state, key, fun) do
    case state.records do
      %{^key => record} ->
        try do
          case fun.(record) do
            {:ok, updated} when is_map(updated) ->
              {:reply, {:ok, updated}, put_in(state, [:records, key], updated)}

            :delete ->
              state = %{
                state
                | records: Map.delete(state.records, key),
                  cleanup_queue: :queue.delete(key, state.cleanup_queue),
                  queued: MapSet.delete(state.queued, key)
              }

              {:reply, :not_found, state}

            :preserve ->
              {:reply, {:ok, record}, state}

            {:error, reason} ->
              {:reply, {:error, reason}, state}

            _other ->
              {:reply, {:error, :invalid_update}, state}
          end
        catch
          _kind, _reason -> {:reply, {:error, :update_failed}, state}
        end

      _ ->
        {:reply, :not_found, state}
    end
  end

  defp expired?(record, now) do
    case Session.record_version_status(record) do
      :future ->
        false

      :invalid ->
        true

      :current ->
        created = record["created_at_ms"]
        seen = record["last_seen_ms"]
        absolute = record["absolute_timeout_ms"]
        idle = record["idle_timeout_ms"]

        not (is_integer(created) and is_integer(seen) and is_integer(absolute) and
               is_integer(idle)) or now - created > absolute or now - seen > idle
    end
  end

  defp valid_page_part?(value) do
    is_binary(value) and byte_size(value) in 1..256 and String.valid?(value) and
      :binary.match(value, <<0>>) == :nomatch
  end
end
