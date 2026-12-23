defmodule AttestoMCP.Server.EventSubscriptionStore.Ecto.CompileSentinel do
  @moduledoc false

  @ecto_available Code.ensure_loaded?(Ecto.Schema) and Code.ensure_loaded?(Ecto.Query) and
                    Code.ensure_loaded?(Ecto.Changeset)

  @doc false
  def __mix_recompile__? do
    @ecto_available != AttestoMCP.Server.EctoAdapter.ecto_available?()
  end
end

if Code.ensure_loaded?(Ecto.Schema) and Code.ensure_loaded?(Ecto.Query) and
     Code.ensure_loaded?(Ecto.Changeset) do
  defmodule AttestoMCP.Server.EventSubscriptionStore.Ecto.Row do
    @moduledoc false

    use Ecto.Schema

    # Arguments and identity are JSON text, and the cursor is bytes, because
    # PostgreSQL's text and jsonb types refuse the NUL character that a valid
    # JSON string can hold.
    @derive {Inspect, only: [:namespace, :id, :generation, :name]}
    @primary_key false
    schema "attesto_mcp_event_subscriptions" do
      field(:namespace, :string, primary_key: true)
      field(:id, :string, primary_key: true)
      field(:generation, :string)
      field(:owner, :string)
      field(:url, :string)
      field(:name, :string)
      field(:arguments, :string)
      field(:identity, :string)
      field(:secret, :binary)
      field(:previous_secret, :binary)
      field(:previous_secret_expires_at_ms, :integer)
      field(:cursor, :binary)
      field(:replay_from_ms, :integer)
      field(:truncated, :boolean)
      field(:gap, :boolean)
      field(:active, :boolean)
      field(:created_at_ms, :integer)
      field(:expires_at_ms, :integer)
      field(:verified_at_ms, :integer)
      field(:last_delivery_at_ms, :integer)
      field(:last_error, :string)
      field(:failed_since_ms, :integer)
      field(:lease_owner, :string)
      field(:lease_expires_at_ms, :integer)

      timestamps(type: :utc_datetime_usec)
    end
  end

  defmodule AttestoMCP.Server.EventSubscriptionStore.Ecto do
    @moduledoc """
    Webhook subscriptions in PostgreSQL.

    Generate the table with
    `mix attesto_mcp_server.gen.migration --event-subscriptions`, then build
    the store once and pass it to the server:

        {:ok, store} =
          AttestoMCP.Server.EventSubscriptionStore.Ecto.new(
            repo: MyApp.Repo,
            namespace: "my-mcp-server",
            encryption_key: Base.decode64!(System.fetch_env!("MCP_WEBHOOK_KEY"))
          )

        event_webhooks: [
          store: {AttestoMCP.Server.EventSubscriptionStore.Ecto, store},
          ...
        ]

    `:namespace` must equal the server's `:session_namespace`, or its default.

    ## Encryption

    Signing secrets are encrypted with AES-256-GCM and bound to their row.
    `:encryption_key` is 32 random bytes, or a list of such keys: the first
    encrypts and every key decrypts. To replace a key, put the new one in
    front on every node, and drop the old one after `:max_ttl_ms`, when each
    subscription has been refreshed or has ended. During a rolling deploy add
    the new key at the end of the list first, so that every node can read it
    before any node writes with it.

    A subscription whose secret no key opens is not delivered. It works again
    when the client refreshes, because a refresh sends the secret.

    Leases are measured on the database clock.
    """

    @behaviour AttestoMCP.Server.EventSubscriptionStore

    import Ecto.Query, only: [from: 2]

    import AttestoMCP.Server.EctoAdapter,
      only: [command_opts: 0, query_opts: 1, safely: 1, transaction: 2]

    alias AttestoMCP.Server.{EctoAdapter, EventSubscription}
    alias AttestoMCP.Server.EventSubscriptionStore.Ecto.Row

    @max_cleanup 1_000
    @max_keys 8
    @option_keys [:repo, :schema_prefix, :namespace]
    @required_repo_functions [
      transaction: 2,
      one: 2,
      all: 2,
      insert: 2,
      update_all: 3,
      delete_all: 2,
      rollback: 1,
      query: 3,
      in_transaction?: 0
    ]
    @copied_fields [
      :namespace,
      :id,
      :generation,
      :owner,
      :url,
      :name,
      :cursor,
      :previous_secret_expires_at_ms,
      :replay_from_ms,
      :truncated,
      :gap,
      :active,
      :created_at_ms,
      :expires_at_ms,
      :verified_at_ms,
      :last_delivery_at_ms,
      :last_error,
      :failed_since_ms
    ]

    @typedoc "A store handle. The encryption keys are held where `inspect/1` does not show them."
    @type store :: %{
            repo: module(),
            namespace: String.t(),
            schema_prefix: String.t() | nil,
            keys: (-> [binary()])
          }

    @doc """
    Builds a stateless store handle.

    Options: `:repo`, `:namespace`, `:encryption_key` and an optional
    `:schema_prefix`.
    """
    @spec new(keyword()) :: {:ok, store()} | {:error, term()}
    def new(opts \\ []) do
      with true <- Keyword.keyword?(opts) || {:error, :invalid_options},
           {key, opts} = Keyword.pop(opts, :encryption_key),
           {:ok, store} <- EctoAdapter.new_store(opts, @option_keys, @required_repo_functions),
           {:ok, keys} <- encryption_keys(key) do
        {:ok, Map.put(store, :keys, fn -> keys end)}
      end
    end

    @doc false
    @spec namespace_matches?(store(), String.t()) :: boolean()
    def namespace_matches?(store, namespace),
      do: EctoAdapter.namespace_matches?(store, namespace, @required_repo_functions)

    @impl true
    def lookup(store, namespace, id, owner, url, now_ms) do
      run(store, namespace, fn %{repo: repo} = config ->
        live = from(s in Row, where: s.namespace == ^namespace and s.expires_at_ms > ^now_ms)
        owned = from(s in live, where: s.owner == ^owner)
        opts = query_opts(config)

        row = repo.one(from(s in live, where: s.id == ^id), opts)
        verified = from(s in owned, where: s.url == ^url, select: max(s.verified_at_ms))

        {:ok,
         %{
           subscription: row && to_subscription(row, config),
           verified_at_ms: repo.one(verified, opts),
           owner_count: repo.one(from(s in owned, select: count(s.id)), opts),
           total_count: repo.one(from(s in live, select: count(s.id)), opts)
         }}
      end)
    end

    @impl true
    def subscribe(store, %EventSubscription{} = incoming, opts) do
      run(store, incoming.namespace, fn %{repo: repo} = config ->
        transaction(repo, fn ->
          with nil <- locked_live_row(config, incoming, opts.now_ms),
               :ok <- lock_namespace(config),
               # Another call may have created it while this one waited.
               nil <- locked_live_row(config, incoming, opts.now_ms) do
            create(config, incoming, opts)
          else
            %Row{} = row -> refresh(config, row, incoming, opts)
            {:error, reason} -> repo.rollback({:error, reason})
          end
        end)
      end)
    end

    @impl true
    def unsubscribe(store, namespace, id) do
      run(store, namespace, fn %{repo: repo} = config ->
        query = from(s in Row, where: s.namespace == ^namespace and s.id == ^id)
        {_count, _rows} = repo.delete_all(query, query_opts(config))
        :ok
      end)
    end

    @impl true
    def claim(store, opts) do
      run(store, opts.namespace, fn %{repo: repo} = config ->
        transaction(repo, fn ->
          query =
            from(s in Row,
              where: s.namespace == ^opts.namespace and s.expires_at_ms > ^opts.now_ms,
              where: s.name in ^opts.names,
              where:
                is_nil(s.lease_expires_at_ms) or
                  s.lease_expires_at_ms <=
                    fragment("(extract(epoch from clock_timestamp()) * 1000)::bigint"),
              order_by: [asc_nulls_first: s.lease_expires_at_ms, asc: s.id],
              limit: ^opts.limit,
              lock: "FOR UPDATE SKIP LOCKED",
              select: s.id
            )

          ids = repo.all(query, query_opts(config))
          lease = %{owner: opts.lease_owner, ms: opts.lease_ms}

          claimed =
            from(s in Row, where: s.namespace == ^opts.namespace and s.id in ^ids, select: s)

          {_count, rows} = repo.update_all(leased(claimed, lease), [], query_opts(config))

          # A row whose secret cannot be opened here keeps the lease until it
          # ends, so the attempt is not repeated in a tight loop.
          {:ok, rows |> Enum.map(&to_subscription(&1, config)) |> Enum.filter(& &1.secret)}
        end)
      end)
    end

    @impl true
    def checkpoint(store, %EventSubscription{} = subscription, lease, changes) do
      run(store, subscription.namespace, fn %{repo: repo} = config ->
        changes = changes |> Map.take(EventSubscription.progress_fields()) |> Map.to_list()
        query = subscription |> held(lease.owner) |> leased(lease)

        case repo.update_all(
               from(s in query, select: s),
               [set: touched(changes)],
               query_opts(config)
             ) do
          {1, [row]} -> openable(to_subscription(row, config))
          {0, _rows} -> {:error, :lease_lost}
        end
      end)
    end

    @impl true
    def release(store, %EventSubscription{} = subscription, lease_owner) do
      run(store, subscription.namespace, fn %{repo: repo} = config ->
        changes = [lease_owner: nil, lease_expires_at_ms: nil]
        repo.update_all(held(subscription, lease_owner), [set: changes], query_opts(config))
        :ok
      end)
    end

    @impl true
    def terminate(store, %EventSubscription{} = subscription, lease_owner) do
      run(store, subscription.namespace, fn %{repo: repo} = config ->
        case repo.delete_all(held(subscription, lease_owner), query_opts(config)) do
          {1, _rows} -> :ok
          {0, _rows} -> {:error, :lease_lost}
        end
      end)
    end

    @impl true
    def cleanup_expired(store, now_ms) do
      run(store, nil, fn %{repo: repo, namespace: namespace} = config ->
        transaction(repo, fn ->
          query =
            from(s in Row,
              where: s.namespace == ^namespace and s.expires_at_ms <= ^now_ms,
              order_by: [asc: s.expires_at_ms, asc: s.id],
              limit: ^@max_cleanup,
              lock: "FOR UPDATE SKIP LOCKED",
              select: s.id
            )

          ids = repo.all(query, query_opts(config))
          expired = from(s in Row, where: s.namespace == ^namespace and s.id in ^ids)
          {count, _rows} = repo.delete_all(expired, query_opts(config))
          {:ok, count}
        end)
      end)
    end

    # -- Subscribe --------------------------------------------------------------

    defp locked_live_row(%{repo: repo} = config, %{namespace: namespace, id: id}, now_ms) do
      query =
        from(s in Row,
          where: s.namespace == ^namespace and s.id == ^id and s.expires_at_ms > ^now_ms,
          lock: "FOR UPDATE"
        )

      repo.one(query, query_opts(config))
    end

    # Creations in one namespace run one after another, so that the limits
    # hold. Refreshes do not take this lock.
    defp lock_namespace(%{repo: repo, namespace: namespace}) do
      <<key::signed-64, _rest::binary>> =
        :crypto.hash(:sha256, "attesto_mcp_event_subscriptions" <> <<0>> <> namespace)

      case repo.query("SELECT pg_advisory_xact_lock($1::bigint)", [key], command_opts()) do
        {:ok, _result} -> :ok
        {:error, _reason} -> {:error, :store_unavailable}
      end
    end

    defp create(%{repo: repo, namespace: namespace} = config, incoming, opts) do
      live = from(s in Row, where: s.namespace == ^namespace and s.expires_at_ms > ^opts.now_ms)
      owned = from(s in live, where: s.owner == ^incoming.owner)
      count = fn query -> repo.one(from(s in query, select: count(s.id)), query_opts(config)) end

      cond do
        count.(owned) >= opts.max_per_owner ->
          repo.rollback({:error, {:limit, :owner}})

        count.(live) >= opts.max_total ->
          repo.rollback({:error, {:limit, :total}})

        true ->
          expired = from(s in Row, where: s.namespace == ^namespace and s.id == ^incoming.id)
          repo.delete_all(expired, query_opts(config))

          case repo.insert(to_row(incoming, config), query_opts(config)) do
            {:ok, _row} -> {:ok, incoming, nil}
            {:error, _changeset} -> repo.rollback({:error, :store_unavailable})
          end
      end
    end

    defp refresh(%{repo: repo, namespace: namespace} = config, row, incoming, opts) do
      live = to_subscription(row, config)
      updated = EventSubscription.refresh(live, incoming, opts.now_ms, opts.secret_grace_ms)
      written = to_row(updated, config)

      changes =
        written
        |> Map.take([
          :secret,
          :previous_secret,
          :previous_secret_expires_at_ms,
          :identity,
          :expires_at_ms,
          :active,
          :truncated
        ])
        |> Map.to_list()

      query = from(s in Row, where: s.namespace == ^namespace and s.id == ^row.id)
      {1, _rows} = repo.update_all(query, [set: touched(changes)], query_opts(config))
      {:ok, updated, live}
    end

    # -- Queries ----------------------------------------------------------------

    defp held(%EventSubscription{} = subscription, lease_owner) do
      from(s in Row,
        where:
          s.namespace == ^subscription.namespace and s.id == ^subscription.id and
            s.generation == ^subscription.generation and s.lease_owner == ^lease_owner
      )
    end

    defp leased(query, lease) do
      from(s in query,
        update: [
          set: [
            lease_owner: ^lease.owner,
            lease_expires_at_ms:
              fragment(
                "(extract(epoch from clock_timestamp()) * 1000)::bigint + ?::bigint",
                ^lease.ms
              )
          ]
        ]
      )
    end

    defp touched(changes), do: Keyword.put(changes, :updated_at, DateTime.utc_now())

    defp run(store, namespace, fun) do
      with {:ok, config} <- EctoAdapter.checked_store(store, @required_repo_functions),
           true <- is_nil(namespace) or namespace == config.namespace do
        safely(fn -> fun.(config) end)
      else
        false -> {:error, :namespace_mismatch}
        {:error, reason} -> {:error, reason}
      end
    end

    # -- Rows -------------------------------------------------------------------

    defp to_row(%EventSubscription{} = subscription, config) do
      Row
      |> struct!(Map.take(subscription, @copied_fields))
      |> Map.merge(%{
        arguments: Jason.encode!(subscription.arguments),
        identity: Jason.encode!(subscription.identity),
        secret: encrypt(subscription.secret, subscription, config),
        previous_secret: encrypt(subscription.previous_secret, subscription, config)
      })
    end

    defp to_subscription(%Row{} = row, config) do
      struct!(
        EventSubscription,
        row
        |> Map.take(@copied_fields)
        |> Map.merge(%{
          arguments: Jason.decode!(row.arguments),
          identity: Jason.decode!(row.identity),
          secret: decrypt(row.secret, row, config),
          previous_secret: decrypt(row.previous_secret, row, config)
        })
      )
    end

    defp openable(%{secret: nil}), do: {:error, :secret_unavailable}
    defp openable(subscription), do: {:ok, subscription}

    # -- Encryption -------------------------------------------------------------

    @cipher_version 1

    defp encryption_keys(key) when is_binary(key), do: encryption_keys([key])

    defp encryption_keys([_ | _] = keys) when length(keys) <= @max_keys do
      if Enum.all?(keys, &(is_binary(&1) and byte_size(&1) == 32)),
        do: {:ok, keys},
        else: {:error, :invalid_encryption_key}
    end

    defp encryption_keys(_key), do: {:error, :invalid_encryption_key}

    defp encrypt(nil, _record, _config), do: nil

    defp encrypt(secret, record, %{keys: keys}) do
      nonce = :crypto.strong_rand_bytes(12)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          hd(keys.()),
          nonce,
          secret,
          associated_data(record),
          true
        )

      <<@cipher_version, nonce::binary, tag::binary, ciphertext::binary>>
    end

    defp decrypt(
           <<@cipher_version, nonce::binary-size(12), tag::binary-size(16), ciphertext::binary>>,
           record,
           %{keys: keys}
         ) do
      Enum.find_value(keys.(), fn key ->
        case :crypto.crypto_one_time_aead(
               :aes_256_gcm,
               key,
               nonce,
               ciphertext,
               associated_data(record),
               tag,
               false
             ) do
          secret when is_binary(secret) -> secret
          :error -> nil
        end
      end)
    end

    defp decrypt(_ciphertext, _record, _config), do: nil

    defp associated_data(%{namespace: namespace, id: id}),
      do: "attesto_mcp_event_subscriptions" <> <<0>> <> namespace <> <<0>> <> id
  end
end
