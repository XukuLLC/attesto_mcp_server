defmodule AttestoMCP.Server.EventSubscriptionStore.EctoTest do
  @moduledoc false
  # Runs against the generated migration, in a schema of its own.
  use ExUnit.Case, async: false
  use AttestoMCP.Server.EventSubscriptionStoreContract

  import ExUnit.CaptureIO

  alias AttestoMCP.Server
  alias AttestoMCP.Server.{API, WebhookReceiver}
  alias AttestoMCP.Server.EventSubscriptionStore.Ecto, as: Store

  @moduletag :ecto

  defmodule Repo do
    @moduledoc false
    use Ecto.Repo,
      otp_app: :attesto_mcp_server_event_subscription_test,
      adapter: Ecto.Adapters.Postgres
  end

  @prefix "mcp_event_subscriptions_test"
  @table ~s("#{@prefix}"."attesto_mcp_event_subscriptions")
  @key :binary.copy(<<7>>, 32)

  setup_all do
    Application.put_env(:attesto_mcp_server_event_subscription_test, Repo,
      username: System.get_env("POSTGRES_USER", "postgres"),
      password: System.get_env("POSTGRES_PASSWORD", "postgres"),
      hostname: System.get_env("POSTGRES_HOST", "localhost"),
      port: String.to_integer(System.get_env("POSTGRES_PORT", "5432")),
      database: System.get_env("POSTGRES_DB", "attesto_mcp_server_test"),
      pool_size: 20,
      log: false
    )

    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    _ = Repo.__adapter__().storage_up(Repo.config())
    start_supervised!(Repo)

    path = Path.join(System.tmp_dir!(), "mcp-events-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(path) end)
    Repo.query!(~s(DROP SCHEMA IF EXISTS "#{@prefix}" CASCADE))
    Repo.query!(~s(CREATE SCHEMA "#{@prefix}"))

    capture_io(fn ->
      Mix.Tasks.AttestoMcpServer.Gen.Migration.run(
        ["--repo", inspect(Repo), "--migrations-path", path] ++
          ["--schema-prefix", @prefix, "--event-subscriptions"]
      )
    end)

    Ecto.Migrator.run(Repo, path, :up, all: true, prefix: @prefix, log: false)
    :ok
  end

  setup do
    Repo.query!("TRUNCATE #{@table}")
    %{store: {Store, store()}}
  end

  defp store(overrides \\ []) do
    {:ok, store} =
      [repo: Repo, namespace: "contract", schema_prefix: @prefix, encryption_key: @key]
      |> Keyword.merge(overrides)
      |> Store.new()

    store
  end

  test "new/1 validates its options and hides the key" do
    valid = [repo: Repo, namespace: "n", encryption_key: @key]
    assert {:ok, store} = Store.new(valid)
    refute inspect(store, limit: :infinity) =~ inspect(@key)

    for {bad, reason} <- [
          {[encryption_key: nil], :invalid_encryption_key},
          {[encryption_key: "short"], :invalid_encryption_key},
          {[encryption_key: []], :invalid_encryption_key},
          {[encryption_key: [@key, "short"]], :invalid_encryption_key},
          {[repo: String], :invalid_repo},
          {[namespace: ""], :invalid_namespace},
          {[other: 1], :invalid_options}
        ] do
      assert {:error, ^reason} = Store.new(Keyword.merge(valid, bad))
    end

    assert {:error, :namespace_mismatch} = Store.unsubscribe(store, "other", "id")
  end

  test "secrets are encrypted, bound to their row, and keys can be replaced" do
    store = store()
    [a, b] = [subscription(%{secret: "whsec_a"}), subscription(%{secret: "whsec_b"})]
    for sub <- [a, b], do: {:ok, _, nil} = Store.subscribe(store, sub, opts())

    %{rows: [[row]]} = Repo.query!("SELECT string_agg(t::text, ',') FROM #{@table} t")
    refute row =~ "whsec_"
    refute row =~ Base.encode16("whsec_", case: :lower)

    new_key = :crypto.strong_rand_bytes(32)
    both = store(encryption_key: [new_key, @key])
    assert {:ok, %{subscription: %{secret: "whsec_a"}}} = found(both, a)

    # A refresh writes with the new key.
    {:ok, _, %{secret: "whsec_a"}} = Store.subscribe(both, a, opts())
    only_new = store(encryption_key: new_key)
    assert {:ok, %{subscription: %{secret: "whsec_a"}}} = found(only_new, a)

    # The other cannot be opened, so it is not handed to a worker, and a
    # refresh repairs it.
    assert {:ok, [%{secret: "whsec_a"}]} = Store.claim(only_new, claim_opts("one"))

    assert {:error, :secret_unavailable} =
             Store.checkpoint(only_new, b, %{owner: "one", ms: 1}, %{})

    assert {:ok, %{secret: "whsec_c"}, _} =
             Store.subscribe(only_new, %{b | secret: "whsec_c"}, opts())

    assert {:ok, %{subscription: %{secret: "whsec_c"}}} = found(only_new, b)

    # A ciphertext moved to another row does not open there.
    Repo.query!(
      "UPDATE #{@table} SET secret = (SELECT secret FROM #{@table} WHERE id = $1) WHERE id = $2",
      [a.id, b.id]
    )

    assert {:ok, %{subscription: %{secret: nil}}} = found(only_new, b)
  end

  defp found(store, sub),
    do:
      Store.lookup(
        store,
        "contract",
        sub.id,
        sub.owner,
        sub.url,
        System.system_time(:millisecond)
      )

  test "many claimants share out subscriptions without overlap" do
    store = store()
    ids = for _ <- 1..40, do: elem(Store.subscribe(store, subscription(), opts()), 1).id

    claimed =
      1..16
      |> Task.async_stream(
        fn n ->
          {:ok, subs} = Store.claim(store, claim_opts("node-#{n}", %{limit: 5}))
          Enum.map(subs, & &1.id)
        end,
        max_concurrency: 16
      )
      |> Enum.flat_map(fn {:ok, ids} -> ids end)

    assert claimed == Enum.uniq(claimed)
    {:ok, rest} = Store.claim(store, claim_opts("last"))
    assert Enum.sort(claimed ++ Enum.map(rest, & &1.id)) == Enum.sort(ids)
  end

  test "limits and identity hold under concurrent subscribes" do
    store = store()
    same = subscription()

    results =
      1..20
      |> Task.async_stream(
        fn
          n when rem(n, 2) == 0 ->
            again = %{same | generation: "g#{n}"}
            Store.subscribe(store, again, opts(%{max_per_owner: 5}))

          _odd ->
            Store.subscribe(store, subscription(), opts(%{max_per_owner: 5}))
        end,
        max_concurrency: 20
      )
      |> Enum.map(fn {:ok, result} -> result end)

    now = System.system_time(:millisecond)
    assert {:ok, %{owner_count: 5}} = Store.lookup(store, "contract", same.id, "owner", "", now)
    refute Enum.any?(results, &match?({:error, :store_unavailable}, &1))
    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{@table} WHERE id = $1", [same.id])
    assert count <= 1
  end

  test "an unreachable database is an error, not a crash" do
    store = store()
    Repo.query!(~s(ALTER TABLE #{@table} RENAME TO renamed))

    try do
      assert {:error, :store_unavailable} = Store.claim(store, claim_opts("one"))
      assert {:error, :store_unavailable} = Store.subscribe(store, subscription(), opts())
    after
      Repo.query!(~s(ALTER TABLE "#{@prefix}".renamed RENAME TO attesto_mcp_event_subscriptions))
    end
  end

  # -- Two servers on one database ----------------------------------------------

  def events(request, _context, log) do
    all = Agent.get(log, & &1)
    from = if request.cursor, do: String.to_integer(request.cursor), else: length(all)
    page = Enum.drop(all, from)

    events =
      for {id, n} <- Enum.with_index(page, from + 1),
          do: %{event_id: id, data: %{}, cursor: "#{n}"}

    {:ok, %{events: events, cursor: "#{length(all)}", next_poll_ms: 30}}
  end

  test "two nodes: one delivers, the other takes over after the lease" do
    {:ok, log} = Agent.start_link(fn -> [] end)
    receiver = WebhookReceiver.start(WebhookReceiver.verifying())
    secret = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

    [one, two] =
      for _ <- 1..2 do
        {:ok, server} =
          Server.start_link(
            session_namespace: "contract",
            event_webhooks: [
              store: {Store, store()},
              authorize: fn _ -> true end,
              allow_loopback: true,
              resolver: fn _, family ->
                if family == :inet, do: {:ok, [{127, 0, 0, 1}]}, else: {:error, :nxdomain}
              end,
              connect_options: [transport_opts: [cacerts: receiver.cacerts]],
              claim_interval_ms: 30,
              delivery_timeout_ms: 3_000,
              lease_ms: 3_500
            ]
          )

        :ok =
          API.register_event(server, "event", %{
            delivery: [:webhook],
            required_scopes: ["s"],
            handler: {__MODULE__, :events, [log]}
          })

        server
      end

    params = %{
      "name" => "event",
      "delivery" => %{"mode" => "webhook", "url" => receiver.url, "secret" => secret},
      "_meta" => %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    }

    dispatch = fn server, method ->
      request = %{kind: :request, id: 1, method: method, params: params}

      {1, %{"result" => result}} =
        Server.dispatch(server, request, %{principal: "u", scopes: ["s"]}, version: "2026-07-28")

      result
    end

    # Both see the subscribe as one subscription.
    assert dispatch.(one, "events/subscribe")["id"] == dispatch.(two, "events/subscribe")["id"]
    assert_receive {:webhook, %{json: %{"type" => "verification"}}}

    first = Enum.map(1..30, &"e#{&1}")
    Agent.update(log, &(&1 ++ first))
    assert Enum.sort(receive_ids(30)) == Enum.sort(first)
    refute_receive {:webhook, _}, 300

    %{rows: [[holder_id]]} = Repo.query!("SELECT lease_owner FROM #{@table}")
    holder = Enum.find([one, two], &(lease_owner(&1) == holder_id))
    other = if holder == one, do: two, else: one

    # The holder freezes, as a paused node does: its worker, and the dispatcher
    # that would otherwise compete for the lease when it ends.
    dispatcher = :sys.get_state(holder).event_webhooks.dispatcher
    [{_, worker, _, _}] = DynamicSupervisor.which_children(:sys.get_state(dispatcher).workers)
    :erlang.suspend_process(worker)
    :erlang.suspend_process(dispatcher)
    Agent.update(log, &(&1 ++ ["after"]))
    assert receive_ids(1) == ["after"]
    assert %{rows: [[new_id]]} = Repo.query!("SELECT lease_owner FROM #{@table}")
    assert new_id == lease_owner(other)

    # It wakes up and finds that the lease is not its own.
    ref = Process.monitor(worker)
    Agent.update(log, &(&1 ++ ["later"]))
    :erlang.resume_process(worker)
    :erlang.resume_process(dispatcher)
    assert receive_ids(1) == ["later"]
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000
    refute_receive {:webhook, _}, 300

    # An unsubscribe on the node that does not deliver.
    dispatch.(holder, "events/unsubscribe")
    Agent.update(log, &(&1 ++ ["never"]))
    refute_receive {:webhook, _}, 500
  end

  defp lease_owner(server),
    do: :sys.get_state(:sys.get_state(server).event_webhooks.dispatcher).lease_owner

  defp receive_ids(count) do
    for _ <- 1..count do
      assert_receive {:webhook, %{json: %{"eventId" => id}}}, 10_000
      id
    end
  end
end
