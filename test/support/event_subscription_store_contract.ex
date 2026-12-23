defmodule AttestoMCP.Server.EventSubscriptionStoreContract do
  @moduledoc false
  # What every `AttestoMCP.Server.EventSubscriptionStore` must do. The using
  # module provides `store: {module, handle}` in its test context, for the
  # namespace "contract".

  alias AttestoMCP.Server.EventSubscription

  def subscription(overrides \\ %{}) do
    now = System.system_time(:millisecond)

    struct!(
      %EventSubscription{
        namespace: "contract",
        id: "sub_" <> Base.encode16(:crypto.strong_rand_bytes(8)),
        generation: Base.encode16(:crypto.strong_rand_bytes(8)),
        owner: "owner",
        url: "https://a.example/hook",
        name: "event",
        arguments: %{"text" => "a\0b", "level" => 1.5, "nested" => %{"list" => [1, nil, true]}},
        identity: %{"principal" => "p", "scopes" => ["a"]},
        secret: "whsec_one",
        cursor: "c\0" <> "0",
        created_at_ms: now,
        expires_at_ms: now + 60_000,
        verified_at_ms: now
      },
      overrides
    )
  end

  def opts(overrides \\ %{}) do
    Map.merge(
      %{
        now_ms: System.system_time(:millisecond),
        secret_grace_ms: 10_000,
        max_per_owner: 100,
        max_total: 1_000
      },
      overrides
    )
  end

  def claim_opts(owner, overrides \\ %{}) do
    Map.merge(
      %{
        namespace: "contract",
        lease_owner: owner,
        lease_ms: 60_000,
        now_ms: System.system_time(:millisecond),
        names: ["event"],
        limit: 100
      },
      overrides
    )
  end

  defmacro __using__(_opts) do
    quote do
      import AttestoMCP.Server.EventSubscriptionStoreContract

      describe "the store contract" do
        test "a subscription is created, found and returned unchanged", %{store: {mod, store}} do
          sub = subscription(%{replay_from_ms: 5, truncated: true})
          now = System.system_time(:millisecond)
          assert {:ok, ^sub, nil} = mod.subscribe(store, sub, opts())

          assert {:ok,
                  %{subscription: ^sub, verified_at_ms: at, owner_count: 1, total_count: 1}} =
                   mod.lookup(store, "contract", sub.id, "owner", sub.url, now)

          assert at == sub.verified_at_ms

          assert {:ok, %{subscription: nil, verified_at_ms: nil, owner_count: 0, total_count: 1}} =
                   mod.lookup(store, "contract", "other", "someone", sub.url, now)

          assert {:ok, %{subscription: ^sub, verified_at_ms: nil}} =
                   mod.lookup(store, "contract", sub.id, "owner", "https://b.example/", now)

          assert {:ok, [^sub]} = mod.claim(store, claim_opts("one"))
        end

        test "a refresh keeps the position and rotates the secret", %{store: {mod, store}} do
          sub = subscription()
          {:ok, _, nil} = mod.subscribe(store, sub, opts())
          {:ok, [_]} = mod.claim(store, claim_opts("one"))

          changes = %{
            cursor: "c9",
            truncated: true,
            gap: true,
            active: false,
            last_error: "timeout",
            failed_since_ms: 1,
            last_delivery_at_ms: 2,
            replay_from_ms: nil
          }

          lease = %{owner: "one", ms: 60_000}
          assert {:ok, moved} = mod.checkpoint(store, sub, lease, changes)
          assert moved == struct!(sub, changes)

          again =
            subscription(%{
              id: sub.id,
              cursor: "ignored",
              secret: "whsec_two",
              identity: %{"principal" => "p", "scopes" => ["b"]},
              expires_at_ms: sub.expires_at_ms + 5
            })

          opts = opts()
          assert {:ok, refreshed, ^moved} = mod.subscribe(store, again, opts)

          assert refreshed == %{
                   moved
                   | secret: "whsec_two",
                     previous_secret: "whsec_one",
                     previous_secret_expires_at_ms: opts.now_ms + 10_000,
                     identity: again.identity,
                     expires_at_ms: again.expires_at_ms,
                     active: true,
                     truncated: false
                 }

          # The lease holder sees it, and still holds the lease.
          assert {:ok, ^refreshed} = mod.checkpoint(store, sub, lease, %{})
          assert {:ok, []} = mod.claim(store, claim_opts("two"))
        end

        test "a lapsed subscription is created anew", %{store: {mod, store}} do
          past = System.system_time(:millisecond) - 1
          sub = subscription(%{expires_at_ms: past})
          {:ok, _, nil} = mod.subscribe(store, sub, opts(%{now_ms: past - 10}))
          {:ok, [_]} = mod.claim(store, claim_opts("one", %{now_ms: past - 10}))

          anew = subscription(%{id: sub.id, cursor: "c5"})
          assert {:ok, ^anew, nil} = mod.subscribe(store, anew, opts())

          # The worker of the first one cannot write to the second.
          lease = %{owner: "one", ms: 60_000}
          assert {:error, :lease_lost} = mod.checkpoint(store, sub, lease, %{cursor: "old"})
          assert {:error, :lease_lost} = mod.terminate(store, sub, "one")
          assert :ok = mod.release(store, sub, "one")
          assert {:ok, [^anew]} = mod.claim(store, claim_opts("two"))
        end

        test "limits count live subscriptions", %{store: {mod, store}} do
          past = System.system_time(:millisecond) - 1

          {:ok, _, nil} =
            mod.subscribe(store, subscription(%{expires_at_ms: past}), opts(%{now_ms: past - 10}))

          limits = opts(%{max_per_owner: 1, max_total: 2})
          sub = subscription()
          assert {:ok, _, nil} = mod.subscribe(store, sub, limits)
          assert {:error, {:limit, :owner}} = mod.subscribe(store, subscription(), limits)
          assert {:ok, _, %{}} = mod.subscribe(store, sub, limits)
          assert {:ok, _, nil} = mod.subscribe(store, subscription(%{owner: "b"}), limits)

          assert {:error, {:limit, :total}} =
                   mod.subscribe(store, subscription(%{owner: "c"}), limits)
        end

        test "a claim takes only what is free, live and named", %{store: {mod, store}} do
          [a, b] = [subscription(), subscription(%{name: "other"})]
          for sub <- [a, b], do: {:ok, _, nil} = mod.subscribe(store, sub, opts())

          assert {:ok, []} =
                   mod.claim(store, claim_opts("one", %{now_ms: a.expires_at_ms}))

          assert {:ok, []} = mod.claim(store, claim_opts("one", %{names: []}))
          assert {:ok, [^a]} = mod.claim(store, claim_opts("one", %{lease_ms: 100}))
          assert {:ok, []} = mod.claim(store, claim_opts("two"))
          Process.sleep(150)
          assert {:ok, [^a]} = mod.claim(store, claim_opts("two"))
          assert {:error, :lease_lost} = mod.checkpoint(store, a, %{owner: "one", ms: 1}, %{})
          assert :ok = mod.release(store, a, "one")
          assert {:ok, []} = mod.claim(store, claim_opts("one"))
          assert :ok = mod.release(store, a, "two")
          assert {:ok, [^a]} = mod.claim(store, claim_opts("one"))
          assert {:ok, [^b]} = mod.claim(store, claim_opts("one", %{names: ["other"], limit: 1}))
        end

        test "removal", %{store: {mod, store}} do
          [a, b] = [subscription(), subscription()]
          for sub <- [a, b], do: {:ok, _, nil} = mod.subscribe(store, sub, opts())
          {:ok, [_, _]} = mod.claim(store, claim_opts("one"))

          assert :ok = mod.unsubscribe(store, "contract", a.id)
          assert :ok = mod.unsubscribe(store, "contract", a.id)
          assert {:error, :lease_lost} = mod.checkpoint(store, a, %{owner: "one", ms: 1}, %{})
          assert {:error, :lease_lost} = mod.terminate(store, b, "two")
          assert :ok = mod.terminate(store, b, "one")

          c = subscription()
          {:ok, _, nil} = mod.subscribe(store, c, opts())
          assert {:ok, 0} = mod.cleanup_expired(store, c.expires_at_ms - 1)
          assert {:ok, 1} = mod.cleanup_expired(store, c.expires_at_ms)
          assert {:ok, %{total_count: 0}} = mod.lookup(store, "contract", c.id, "", "", 0)
        end
      end
    end
  end
end
