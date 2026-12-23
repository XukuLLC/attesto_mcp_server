defmodule AttestoMCP.Server.EventSubscriptionStoreTest do
  use ExUnit.Case, async: true
  use AttestoMCP.Server.EventSubscriptionStoreContract

  alias AttestoMCP.Server.EventSubscriptionStore

  setup do
    %{store: {EventSubscriptionStore.ETS, start_supervised!(EventSubscriptionStore.ETS)}}
  end

  test "inspecting a subscription shows no secret, URL or argument" do
    text = inspect(subscription(%{previous_secret: "whsec_old"}), limit: :infinity)
    refute text =~ "whsec_"
    refute text =~ "a.example"
    refute text =~ "nested"
  end

  test "a store that fails is unavailable, and its reason is dropped" do
    defmodule Failing do
      def lookup(_store, :raise), do: raise("whsec_secret")
      def lookup(_store, :exit), do: exit(:whsec_secret)
      def lookup(_store, :other), do: :other
      def lookup(_store, :nothing), do: nil
      def lookup(_store, :error), do: {:error, :reason}
    end

    for how <- [:raise, :exit, :other, :nothing] do
      assert {:error, :store_unavailable} =
               EventSubscriptionStore.call({Failing, nil}, :lookup, [how])
    end

    assert {:error, :reason} = EventSubscriptionStore.call({Failing, nil}, :lookup, [:error])
  end
end
