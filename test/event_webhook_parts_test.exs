defmodule AttestoMCP.Server.EventWebhookPartsTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server.EventWebhooks.{CallbackURL, Queue, Signature}

  describe "signatures" do
    test "match the example published with Standard Webhooks" do
      # https://github.com/standard-webhooks/standard-webhooks, reference library tests.
      assert Signature.sign(
               ["whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"],
               "msg_p5jXN8AQM9LWM0D4loKWxJek",
               1_614_265_330,
               ~s({"test": 2432232314})
             ) == "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="
    end

    test "secrets are whsec_ and 24 to 64 bytes of base64" do
      for size <- [24, 25, 26, 64] do
        key = :crypto.strong_rand_bytes(size)
        assert {:ok, ^key} = Signature.key("whsec_" <> Base.encode64(key))
        assert {:ok, ^key} = Signature.key("whsec_" <> Base.encode64(key, padding: false))
      end

      for bad <- [
            nil,
            "",
            "whsec_",
            Base.encode64(:crypto.strong_rand_bytes(32)),
            "whsk_" <> Base.encode64(:crypto.strong_rand_bytes(32)),
            "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(23)),
            "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(65)),
            "whsec_" <> String.duplicate("!", 32)
          ] do
        assert Signature.key(bad) == :error
      end
    end
  end

  describe "callback URL prefixes" do
    test "match one origin at a path segment boundary" do
      prefixes = ["https://a.example/hooks", "https://b.example:8443/x/", "https://c.example"]

      for url <- [
            "https://a.example/hooks",
            "https://a.example/hooks/1?x=../2",
            "https://A.example:443/hooks/1",
            "https://b.example:8443/x/1",
            "https://c.example",
            "https://c.example/any"
          ],
          do: assert(CallbackURL.under?(url, prefixes), url)

      for url <- [
            "https://a.example/hooks-other",
            "https://a.example/",
            "https://a.example:444/hooks",
            "https://a.example.evil.example/hooks",
            "https://a.example@evil.example/hooks",
            "https://a.example/hooks/../admin",
            "https://a.example/hooks/%2E%2e/admin",
            "https://a.example/hooks/..%2fadmin",
            "https://a.example/hooks/..\\admin",
            "https://b.example/x/1",
            "https://b.example:8443/x",
            "http://c.example/any"
          ],
          do: refute(CallbackURL.under?(url, prefixes), url)
    end
  end

  describe "the watermark" do
    test "for every order of settlement, it never passes an unsettled event" do
      positions = [1, 2, 3, 4]

      for order <- permutations(positions), hidden <- [[], [2], [1, 4]] do
        queue =
          Enum.reduce(positions, Queue.new("0"), fn n, queue ->
            Queue.push(queue, if(n not in hidden, do: "#{n}"), %{n: n})
          end)

        queue = Queue.mark(queue, "4")

        Enum.reduce(order, {queue, []}, fn n, {queue, settled} ->
          unsettled = positions -- settled

          for {ref, %{n: m}} <- Queue.pending(queue) do
            cursor = String.to_integer(Queue.payload_cursor(queue, ref))
            # Acknowledging `m` settles it, so its own position is allowed.
            assert Enum.all?(unsettled -- [m], &(&1 > cursor))
          end

          {ref, _item} = Enum.find(Queue.pending(queue), fn {_ref, item} -> item.n == n end)
          queue = Queue.settle(queue, ref)
          settled = [n | settled]
          watermark = String.to_integer(queue.watermark)
          assert Enum.all?(positions -- settled, &(&1 > watermark))
          {queue, settled}
        end)
        |> then(fn {queue, _settled} ->
          assert queue.watermark == "4"
          assert queue.entries == []
        end)
      end
    end

    test "quiet batches do not pile up behind an unsettled event" do
      queue = Queue.new("0") |> Queue.push("1", %{})
      queue = Enum.reduce(2..50, queue, &Queue.mark(&2, "#{&1}"))
      assert length(queue.entries) == 2
      assert queue.watermark == "0"
      [{ref, _}] = Queue.pending(queue)
      assert Queue.settle(queue, ref).watermark == "50"
    end
  end

  defp permutations([]), do: [[]]
  defp permutations(list), do: for(x <- list, rest <- permutations(list -- [x]), do: [x | rest])
end
