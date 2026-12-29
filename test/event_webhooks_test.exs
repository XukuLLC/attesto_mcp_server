defmodule AttestoMCP.Server.EventWebhooksTest do
  # The token factory installs its signing key globally.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Attesto.Token
  alias AttestoMCP.Server
  alias AttestoMCP.Server.{API, WebhookReceiver}
  alias AttestoMCP.Server.EventSubscriptionStore.ETS, as: Store

  @modern "2026-07-28"
  @extension "io.modelcontextprotocol/events"
  @scope "incidents.read"
  @read AttestoMCP.Scopes.resources_read()
  @event "incident.created"

  setup do
    {:ok, log} = Agent.start_link(fn -> %{events: [], fail: nil, trim: 0} end)
    start_supervised!({Store, name: __MODULE__.Store})
    %{log: log}
  end

  # -- A replayable source ----------------------------------------------------

  defp append(log, ids, fields \\ %{}) do
    events = Enum.map(ids, &Map.merge(%{event_id: "evt_" <> &1, data: %{"id" => &1}}, fields))
    Agent.update(log, fn state -> update_in(state.events, &(&1 ++ events)) end)
  end

  defp set(log, fields), do: Agent.update(log, &Map.merge(&1, fields))

  def events(request, context, log, parent) do
    send(parent, {:handler, request, context})
    %{events: events, fail: fail, trim: trim} = Agent.get(log, & &1)

    cond do
      fail ->
        {:error, fail}

      request.arguments["service"] == "secret" ->
        {:error, :forbidden}

      is_nil(request.cursor) ->
        {:ok, %{events: [], cursor: "#{length(events)}"}}

      true ->
        wanted = String.to_integer(request.cursor)
        from = max(wanted, trim)
        page = events |> Enum.drop(from) |> Enum.take(request.max_events)
        to = from + length(page)

        {:ok,
         %{
           events:
             page
             |> Enum.with_index(from + 1)
             |> Enum.map(fn {event, position} -> Map.put(event, :cursor, "#{position}") end),
           cursor: "#{to}",
           has_more: to < length(events),
           truncated: from > wanted,
           next_poll_ms: 50
         }}
    end
  end

  # -- Setup ------------------------------------------------------------------

  defp secret, do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  defp recording_authorize do
    test = self()

    fn subscription ->
      send(test, {:authorize, subscription})
      true
    end
  end

  defp receiver(respond \\ WebhookReceiver.verifying(), opts \\ []),
    do: WebhookReceiver.start(respond, opts)

  defp loopback(_host, :inet), do: {:ok, [{127, 0, 0, 1}]}
  defp loopback(_host, :inet6), do: {:error, :nxdomain}

  defp server(context, receiver, webhooks \\ [], opts \\ []) do
    webhooks =
      Keyword.merge(
        [
          store: {Store, __MODULE__.Store},
          authorize: fn _subscription -> true end,
          resolver: &loopback/2,
          allow_loopback: true,
          retry_delays_ms: [20, 20, 20],
          claim_interval_ms: 50,
          min_ttl_ms: 1_000,
          connect_options: [transport_opts: [cacerts: receiver.cacerts]]
        ],
        webhooks
      )

    {definition, opts} = Keyword.pop(opts, :definition, %{})

    {:ok, server} =
      Server.start_link([event_webhooks: webhooks, session_namespace: "webhooks"] ++ opts)

    :ok = API.register_event(server, @event, definition(context.log, definition))
    server
  end

  defp definition(log, overrides) do
    Map.merge(
      %{
        description: "A new incident",
        delivery: [:poll, :push, :webhook],
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "service" => %{"type" => "string", "x-mcp-header" => "Service"},
            "level" => %{"type" => "number"}
          },
          "additionalProperties" => false
        },
        payload_schema: %{"type" => "object"},
        required_scopes: [@scope],
        handler: {__MODULE__, :events, [log, self()]}
      },
      overrides
    )
  end

  defp call(server, method, params, context \\ %{}) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    {_id, response} =
      Server.dispatch(
        server,
        %{kind: :request, id: 1, method: method, params: Map.put(params, "_meta", meta)},
        Map.merge(%{principal: "user", scopes: [@scope]}, context),
        version: @modern
      )

    response
  end

  defp params(receiver, secret, overrides \\ %{}) do
    Map.merge(
      %{
        "name" => @event,
        "arguments" => %{},
        "delivery" => %{"mode" => "webhook", "url" => receiver.url, "secret" => secret},
        "cursor" => nil
      },
      overrides
    )
  end

  defp subscribe(server, receiver, secret, overrides \\ %{}, context \\ %{}),
    do: call(server, "events/subscribe", params(receiver, secret, overrides), context)

  defp subscribe!(server, receiver, secret, overrides \\ %{}, context \\ %{}) do
    assert %{"result" => %{"id" => "sub_" <> _} = result} =
             subscribe(server, receiver, secret, overrides, context)

    result
  end

  defp unsubscribe(server, receiver, overrides \\ %{}, context \\ %{}) do
    params =
      params(receiver, nil, overrides) |> Map.update!("delivery", &Map.delete(&1, "secret"))

    call(server, "events/unsubscribe", params, context)
  end

  defp delivery(timeout \\ 8_000) do
    receive do
      {:webhook, %{json: %{"type" => "verification"}}} -> delivery(timeout)
      {:webhook, request} -> request
    after
      timeout -> flunk("no delivery")
    end
  end

  defp no_delivery(timeout \\ 200) do
    receive do
      {:webhook, %{json: %{"type" => "verification"}}} -> no_delivery(timeout)
      {:webhook, request} -> flunk("unexpected delivery: #{request.body}")
    after
      timeout -> :ok
    end
  end

  defp eventually(fun, attempts \\ 400) do
    cond do
      value = fun.() -> value
      attempts == 0 -> flunk("condition was not met")
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  defp failing(status, headers \\ []) do
    WebhookReceiver.verifying(fn _request -> {status, headers, "secret page"} end)
  end

  # A receiver whose answer to events a test can change.
  defp switchable(initial) do
    {:ok, answer} = Agent.start_link(fn -> initial end)

    respond =
      WebhookReceiver.verifying(fn request ->
        case Agent.get(answer, & &1) do
          fun when is_function(fun, 1) -> fun.(request)
          fixed -> fixed
        end
      end)

    {receiver(respond), &Agent.update(answer, fn _old -> &1 end)}
  end

  # ---------------------------------------------------------------------------

  describe "discovery" do
    test "nothing is advertised without a store", %{log: log} do
      {:ok, server} = Server.start_link([])

      assert {:error, {:invalid_definition, :webhook_store_not_configured}} =
               API.register_event(server, @event, definition(log, %{}))

      :ok = API.register_event(server, @event, definition(log, %{delivery: [:poll, :push]}))
      capabilities = call(server, "server/discover", %{})["result"]["capabilities"]
      assert capabilities["extensions"] == %{@extension => %{}}
      refute Map.has_key?(capabilities, "events")

      for method <- ["events/subscribe", "events/unsubscribe"] do
        assert %{"error" => %{"code" => -32_026, "data" => %{"value" => "webhook"}}} =
                 call(server, method, params(%{url: "https://a.example/"}, secret()))
      end
    end

    test "both capability forms are advertised once a type offers webhook", context do
      server = server(context, receiver(), [], definition: %{delivery: [:poll]})
      capabilities = call(server, "server/discover", %{})["result"]["capabilities"]
      refute Map.has_key?(capabilities, "events")

      :ok = API.register_event(server, "other", definition(context.log, %{}))
      capabilities = call(server, "server/discover", %{})["result"]["capabilities"]
      assert capabilities["events"] == %{}
      assert capabilities["extensions"][@extension] == %{}

      assert %{"events" => events} = call(server, "events/list", %{})["result"]

      assert %{"delivery" => ["poll", "push", "webhook"]} =
               Enum.find(events, &(&1["name"] == "other"))
    end

    test "configuration errors are raised at startup" do
      Process.flag(:trap_exit, true)
      valid = [store: {Store, __MODULE__.Store}, authorize: fn _ -> true end]

      for bad <- [
            [store: nil],
            [store: {String, nil}],
            [authorize: nil],
            [unknown: 1],
            [webhook_id: :other],
            [grant_id_claim: ""],
            [grant_id_claim: :grant],
            [allowed_urls: []],
            [allowed_urls: ["http://a.example/"]],
            [verified_urls: ["https://a.example/a/../b"]],
            [retry_delays_ms: [1, 2, 3, 4, 5]],
            [retry_delays_ms: [900_000]],
            [allowed_cidrs: ["0.0.0.0/0"]],
            [lease_ms: 10_000],
            [ttl_ms: 7_200_000]
          ] do
        assert {:error, {%ArgumentError{}, _stack}} =
                 Server.start_link(event_webhooks: Keyword.merge(valid, bad)),
               "accepted #{inspect(bad)}"
      end
    end
  end

  describe "events/subscribe" do
    test "verifies the endpoint, then delivers signed events", context do
      receiver = receiver()
      server = server(context, receiver)
      secret = secret()
      append(context.log, ["old"])

      result = subscribe!(server, receiver, secret)
      assert %{"resultType" => "complete", "cursor" => "1", "truncated" => false} = result
      refute Map.has_key?(result, "deliveryStatus")
      {:ok, expires, 0} = DateTime.from_iso8601(result["refreshBefore"])
      assert_in_delta DateTime.diff(expires, DateTime.utc_now()), 3_600, 5

      assert_receive {:webhook, %{json: %{"type" => "verification"}} = check}
      assert check.headers["x-mcp-subscription-id"] == result["id"]
      assert "msg_verification_" <> _ = check.headers["webhook-id"]
      assert WebhookReceiver.verified_by(check, [secret, secret()]) == [secret]

      append(context.log, ["a"])
      :ok = API.notify_event(server, @event)
      request = delivery()

      assert request.line == "POST /hooks/abc HTTP/1.1"
      assert request.headers["host"] == "hooks.example.test:#{receiver.port}"
      assert request.headers["content-type"] == "application/json"
      assert request.headers["x-mcp-subscription-id"] == result["id"]
      assert request.headers["webhook-id"] == "evt_a"
      assert WebhookReceiver.verified_by(request, [secret, secret()]) == [secret]

      sent_at = String.to_integer(request.headers["webhook-timestamp"])
      assert_in_delta sent_at, System.system_time(:second), 2

      assert %{
               "eventId" => "evt_a",
               "name" => @event,
               "timestamp" => _,
               "data" => %{"id" => "a"},
               "cursor" => "2"
             } = request.json

      no_delivery()
    end

    test "webhook_id: :random uses an unrelated identifier", context do
      receiver = receiver()
      server = server(context, receiver, webhook_id: :random)
      subscribe!(server, receiver, secret())
      append(context.log, ["a/b"])
      assert %{json: %{"eventId" => "evt_a/b"}, headers: %{"webhook-id" => id}} = delivery()
      assert id =~ ~r/\Amsg_[A-Za-z0-9_-]{32}\z/
    end

    test "an event id that cannot be a webhook-id is skipped and reported", context do
      receiver = receiver()
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      append(context.log, ["a/b"])
      assert %{json: %{"type" => "gap", "cursor" => "1"}} = delivery()
      assert %{"truncated" => true, "cursor" => "1"} = subscribe!(server, receiver, secret())
    end

    test "refuses invalid requests without contacting anyone", context do
      receiver = receiver()

      server =
        server(context, receiver,
          allowed_urls: ["https://hooks.example.test:#{receiver.port}/hooks/"]
        )

      good = %{"mode" => "webhook", "url" => receiver.url, "secret" => secret()}
      base = "hooks.example.test:#{receiver.port}"

      for {change, code} <- [
            {%{"url" => "http://#{base}/hooks/abc"}, -32_602},
            {%{"url" => "https://user:pw@#{base}/hooks/abc"}, -32_602},
            {%{"url" => "https://#{base}/hooks/abc#x"}, -32_602},
            {%{"url" => "https://#{base}/hooks/a\r\nb"}, -32_602},
            {%{"url" => "/hooks"}, -32_602},
            {%{"url" => nil}, -32_602},
            {%{"url" => "https://#{base}/elsewhere"}, -32_602},
            {%{"url" => "https://#{base}/hooks/%2e%2e/elsewhere"}, -32_602},
            {%{"url" => "https://#{base}/hooks/../elsewhere"}, -32_602},
            {%{"url" => "https://#{base}.evil.example/hooks/abc"}, -32_602},
            {%{"secret" => nil}, -32_602},
            {%{"secret" => "short"}, -32_602},
            {%{"secret" => "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(23))}, -32_602},
            {%{"secret" => "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(65))}, -32_602},
            {%{"secret" => "whsec_not base64"}, -32_602},
            {%{"mode" => "push"}, -32_026},
            {%{"mode" => nil}, -32_602}
          ] do
        assert %{"error" => %{"code" => ^code}} =
                 subscribe(server, receiver, nil, %{"delivery" => Map.merge(good, change)}),
               "accepted #{inspect(change)}"
      end

      for change <- [
            %{"ttlMs" => "1"},
            %{"cursor" => 1},
            %{"arguments" => %{"other" => 1}},
            %{"delivery" => "x"}
          ] do
        assert %{"error" => %{"code" => -32_602}} = subscribe(server, receiver, secret(), change)
      end

      assert %{"error" => %{"code" => -32_023}} =
               subscribe(server, receiver, secret(), %{"name" => "unknown"})

      refute_received {:webhook, _request}
    end

    test "an unauthenticated caller is refused", context do
      receiver = receiver()
      server = server(context, receiver)

      for caller <- [
            %{principal: nil},
            %{principal: "anonymous"},
            %{principal: "user", principal_binding: nil},
            %{principal: "stdio", credentials: :environment}
          ] do
        assert %{"error" => %{"code" => -32_024}} =
                 subscribe(server, receiver, secret(), %{}, caller)

        assert %{"error" => %{"code" => -32_024}} = unsubscribe(server, receiver, %{}, caller)
      end
    end

    test "authorization is asked of the event, the handler and the host", context do
      receiver = receiver()
      test = self()

      authorize = fn subscription ->
        send(test, {:authorize, subscription})
        subscription.arguments["service"] != "refused"
      end

      server = server(context, receiver, authorize: authorize)

      assert %{"error" => %{"code" => -32_023}} =
               subscribe(server, receiver, secret(), %{}, %{scopes: []})

      for service <- ["secret", "refused"] do
        assert %{"error" => %{"code" => -32_024}} =
                 subscribe(server, receiver, secret(), %{"arguments" => %{"service" => service}})
      end

      refute_received {:webhook, _request}
      assert_received {:authorize, asked}
      assert %{id: "sub_" <> _, name: @event, principal: "user", scopes: [@scope]} = asked
      refute Enum.any?(Map.values(asked), &(is_binary(&1) and &1 =~ "whsec_"))
    end

    test "`:authorize` gets the token's jti and the grant claim named by grant_id_claim",
         context do
      receiver = receiver()
      authorize = recording_authorize()

      server =
        server(context, receiver,
          authorize: authorize,
          grant_id_claim: "grant",
          authorize_interval_ms: 60_000
        )

      caller = fn jti ->
        %{
          principal: "a",
          attesto_mcp_claims: %{"sub" => "a", "jti" => jti, "grant" => "family-1"}
        }
      end

      subscribe!(server, receiver, secret(), %{}, caller.("token-1"))
      assert_receive {:authorize, %{jti: "token-1", grant_id: "family-1"}}
      eventually(fn -> match?({%{identity: %{"jti" => "token-1"}}, _}, stored()) end)

      # A refresh with a new token replaces both, and the worker asks the host
      # again at once instead of at the next interval.
      flush()
      subscribe!(server, receiver, secret(), %{}, caller.("token-2"))
      assert_receive {:authorize, %{jti: "token-2", grant_id: "family-1"}}
      assert_receive {:authorize, %{jti: "token-2"}}, 2_000
      assert {%{identity: %{"jti" => "token-2", "grant_id" => "family-1"}}, _} = stored()

      append(context.log, ["a"])
      assert %{"eventId" => "evt_a"} = delivery().json
      assert_receive {:handler, %{mode: :webhook}, %{jti: "token-2", grant_id: "family-1"}}
    end

    test "without grant_id_claim, or without claims, the grant id comes from the context",
         context do
      receiver = receiver()
      authorize = recording_authorize()
      server = server(context, receiver, authorize: authorize)

      subscribe!(server, receiver, secret(), %{}, %{
        principal: "a",
        attesto_mcp_claims: %{"sub" => "a", "jti" => "token-1", "grant" => "family-1"}
      })

      assert_receive {:authorize, %{jti: "token-1", grant_id: nil}}

      subscribe!(server, receiver, secret(), %{}, %{principal: "b", jti: "j", grant_id: "g"})
      assert_receive {:authorize, %{principal: "b", jti: "j", grant_id: "g"}}

      subscribe!(server, receiver, secret(), %{}, %{
        principal: "c",
        attesto_mcp_claims: %{"sub" => "c", "jti" => 7}
      })

      assert_receive {:authorize, %{principal: "c", jti: nil, grant_id: nil}}
    end

    test "a subscription stored without jti and grant id still delivers", context do
      receiver = receiver()
      one = server(context, receiver)

      subscribe!(one, receiver, secret(), %{}, %{
        principal: "a",
        attesto_mcp_claims: %{"sub" => "a", "jti" => "token-1"}
      })

      GenServer.stop(one)
      eventually(fn -> match?({_, nil}, stored()) end)

      # The identity a 3.21 node wrote.
      :sys.replace_state(__MODULE__.Store, fn state ->
        Map.new(state, fn {key, {subscription, lease}} ->
          identity = Map.drop(subscription.identity, ["jti", "grant_id"])
          {key, {%{subscription | identity: identity}, lease}}
        end)
      end)

      authorize = recording_authorize()
      _two = server(context, receiver, authorize: authorize, grant_id_claim: "grant")
      append(context.log, ["a"])
      assert %{"eventId" => "evt_a"} = delivery().json
      assert_received {:authorize, %{principal: "a", jti: nil, grant_id: nil}}
    end

    test "the granted lifetime is bounded and never null", context do
      receiver = receiver()

      server =
        server(context, receiver, min_ttl_ms: 60_000, ttl_ms: 120_000, max_ttl_ms: 600_000)

      for {params, seconds} <- [
            {%{}, 120},
            {%{"ttlMs" => nil}, 600},
            {%{"ttlMs" => 1}, 60},
            {%{"ttlMs" => -5}, 60},
            {%{"ttlMs" => 300_000}, 300},
            {%{"ttlMs" => 86_400_000}, 600}
          ] do
        %{"refreshBefore" => at} = subscribe!(server, receiver, secret(), params)
        {:ok, at, 0} = DateTime.from_iso8601(at)
        assert_in_delta DateTime.diff(at, DateTime.utc_now()), seconds, 3
      end
    end

    test "limits are per principal and per server", context do
      receiver = receiver()
      server = server(context, receiver, max_per_principal: 2, max_subscriptions: 3)
      service = &%{"arguments" => %{"service" => &1}}

      subscribe!(server, receiver, secret(), service.("a"))
      subscribe!(server, receiver, secret(), service.("b"))

      assert %{
               "error" => %{
                 "code" => -32_025,
                 "data" => %{"limit" => "subscriptions", "max" => 2}
               }
             } = subscribe(server, receiver, secret(), service.("c"))

      # A refresh is not a new subscription.
      subscribe!(server, receiver, secret(), service.("a"))
      subscribe!(server, receiver, secret(), service.("a"), %{principal: "other"})

      assert %{"error" => %{"code" => -32_025, "data" => %{"limit" => "serverSubscriptions"}}} =
               subscribe(server, receiver, secret(), service.("b"), %{principal: "other"})
    end

    test "an id is stable, and arguments compare as JSON", context do
      receiver = receiver()
      server = server(context, receiver)

      one =
        subscribe!(server, receiver, secret(), %{"arguments" => %{"service" => "a", "level" => 1}})

      two =
        subscribe!(server, receiver, secret(), %{
          "arguments" => %{"level" => 1.0, "service" => "a"}
        })

      three =
        subscribe!(server, receiver, secret(), %{
          "arguments" => %{"level" => 1.5, "service" => "a"}
        })

      assert one["id"] == two["id"]
      assert one["id"] != three["id"]
    end

    test "a stored position is replayed, within maxAgeMs", context do
      receiver = receiver()
      server = server(context, receiver)
      append(context.log, ["a", "b"])

      assert %{"cursor" => "0"} =
               subscribe!(server, receiver, secret(), %{"cursor" => "0", "maxAgeMs" => 60_000})

      ids = for _ <- 1..2, do: delivery().json["eventId"]
      assert Enum.sort(ids) == ["evt_a", "evt_b"]

      requests = handler_requests_to("2")
      assert %{mode: :webhook, cursor: "0", max_age_ms: 60_000, opening: true} = hd(requests)
      refute Enum.any?(tl(requests), & &1.opening)
      assert %{cursor: "0", max_age_ms: age} = Enum.at(requests, 1)
      assert age in 60_000..62_000
      assert %{cursor: "2", max_age_ms: nil} = List.last(requests)
    end

    test "a truncated start is reported once", context do
      receiver = receiver()
      server = server(context, receiver)
      append(context.log, ["a", "b"])
      set(context.log, %{trim: 1})

      assert %{"truncated" => true, "cursor" => "0"} =
               subscribe!(server, receiver, secret(), %{"cursor" => "0"})

      assert %{json: %{"eventId" => "evt_b"}} = delivery()
      no_delivery()

      # Events that vanish later are a gap of their own.
      append(context.log, ["c", "d"])
      set(context.log, %{trim: 100})
      assert %{json: %{"type" => "gap"}} = gap = delivery()
      assert "msg_gap_" <> _ = gap.headers["webhook-id"]
    end
  end

  # The handler's requests up to the first one from `cursor`.
  defp handler_requests_to(cursor) do
    receive do
      {:handler, %{cursor: ^cursor} = request, _context} -> [request]
      {:handler, request, _context} -> [request | handler_requests_to(cursor)]
    after
      8_000 -> flunk("the handler was never asked for events after #{cursor}")
    end
  end

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end

  describe "endpoint verification" do
    test "a check that is not echoed creates nothing", context do
      for {respond, reason} <- [
            {fn _ -> {200, [], ""} end, "challenge_failed"},
            {fn _ -> {200, [], ~s({"challenge":"wrong"})} end, "challenge_failed"},
            {fn _ -> {200, [], ~s({"challenge":null})} end, "challenge_failed"},
            {fn _ -> {404, [], ""} end, "http_4xx"},
            {fn _ -> {302, [{"location", "https://hooks.example.test/"}], ""} end, "http_4xx"},
            {fn _ -> {500, [], ""} end, "http_5xx"},
            {fn _ -> :hang end, "timeout"}
          ] do
        receiver = receiver(respond)
        server = server(context, receiver, delivery_timeout_ms: 300)
        response = subscribe(server, receiver, secret())
        assert %{"error" => %{"code" => -32_027, "data" => %{"reason" => ^reason}}} = response
        assert Map.keys(response["error"]["data"]) == ["reason"]
        assert_received {:webhook, %{json: %{"type" => "verification"}}}
        refute_received {:webhook, _second}
        GenServer.stop(server)
      end

      assert {:ok, %{total_count: 0}} =
               Store.lookup(__MODULE__.Store, "webhooks", "x", "x", "x", 0)
    end

    test "transport failures are categories", context do
      receiver = receiver()

      server = server(context, receiver, connect_options: [])

      assert %{"error" => %{"data" => %{"reason" => "tls_error"}}} =
               subscribe(server, receiver, secret())

      closed = %{receiver | url: "https://hooks.example.test:1/"}

      assert %{"error" => %{"data" => %{"reason" => "connection_refused"}}} =
               subscribe(server, closed, secret())

      other_name = %{receiver | url: "https://other.example.test:#{receiver.port}/"}
      trusting = server(context, receiver)

      assert %{"error" => %{"data" => %{"reason" => "tls_error"}}} =
               subscribe(trusting, other_name, secret())
    end

    test "is cached for the principal and URL, and for no one else", context do
      receiver = receiver()
      server = server(context, receiver)
      checks = fn -> Enum.count(flush(), &match?({:webhook, _}, &1)) end

      subscribe!(server, receiver, secret())
      assert checks.() == 1
      subscribe!(server, receiver, secret())
      subscribe!(server, receiver, secret(), %{"arguments" => %{"service" => "a"}})
      assert checks.() == 0
      subscribe!(server, receiver, secret(), %{}, %{principal: "other"})
      assert checks.() == 1
      subscribe!(server, %{receiver | url: receiver.url <> "/2"}, secret())
      assert checks.() == 1
    end

    test "the cache ends", context do
      receiver = receiver()
      server = server(context, receiver, verification_ttl_ms: 1)
      subscribe!(server, receiver, secret())
      Process.sleep(5)
      subscribe!(server, receiver, secret(), %{"arguments" => %{"service" => "a"}})
      assert Enum.count(flush(), &match?({:webhook, _}, &1)) == 2
    end

    test "a verified_urls prefix needs no check", context do
      receiver = receiver(fn _request -> {200, [], ""} end)
      prefix = "https://hooks.example.test:#{receiver.port}/hooks"
      server = server(context, receiver, verified_urls: [prefix])
      subscribe!(server, receiver, secret())
      refute_received {:webhook, _request}

      sibling = %{receiver | url: prefix <> "-other/abc"}
      assert %{"error" => %{"code" => -32_027}} = subscribe(server, sibling, secret())
    end

    test "checks are rate limited by destination host", context do
      receiver = receiver(fn _request -> {200, [], ""} end)
      limits = %{webhook_verifications: %{burst: 2, window_ms: 60_000}}
      server = server(context, receiver, [], rate_limits: limits)

      for principal <- ["a", "b"] do
        assert %{"error" => %{"code" => -32_027}} =
                 subscribe(server, receiver, secret(), %{}, %{principal: principal})
      end

      assert %{"error" => %{"code" => -32_025, "data" => %{"limit" => "endpointVerifications"}}} =
               subscribe(server, receiver, secret(), %{}, %{principal: "c"})

      assert length(Enum.filter(flush(), &match?({:webhook, _}, &1))) == 2
    end
  end

  describe "addresses" do
    # What the IANA registries name, and a public address as a control.
    @refused [
      {127, 0, 0, 1},
      {169, 254, 169, 254},
      {10, 1, 2, 3},
      {172, 16, 0, 1},
      {192, 168, 1, 1},
      {100, 64, 0, 1},
      {0, 0, 0, 0},
      {192, 0, 2, 1},
      {198, 18, 0, 1},
      {198, 51, 100, 1},
      {203, 0, 113, 1},
      {224, 0, 0, 1},
      {255, 255, 255, 255},
      {0, 0, 0, 0, 0, 0, 0, 1},
      {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
      {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
      {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A01, 0x0203},
      {0x2002, 0x0A01, 0x0203, 0, 0, 0, 0, 1},
      {0xFC00, 0, 0, 0, 0, 0, 0, 1},
      {0xFD12, 0, 0, 0, 0, 0, 0, 1},
      {0xFE80, 0, 0, 0, 0, 0, 0, 1},
      {0xFF02, 0, 0, 0, 0, 0, 0, 1},
      {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
      {0, 0, 0, 0, 0, 0, 0, 0}
    ]

    test "a public name for a private address is not contacted", context do
      receiver = receiver()

      for address <- @refused do
        family = if tuple_size(address) == 4, do: :inet, else: :inet6
        # One public answer beside it does not help.
        resolver = fn _host, asked ->
          cond do
            asked == family -> {:ok, [address]}
            asked == :inet -> {:ok, [{93, 184, 215, 14}]}
            true -> {:error, :nxdomain}
          end
        end

        server = server(context, receiver, resolver: resolver, allow_loopback: false)

        assert %{"error" => %{"data" => %{"reason" => "connection_refused"}}} =
                 subscribe(server, receiver, secret()),
               "contacted #{inspect(address)}"

        GenServer.stop(server)
      end

      refute_received {:webhook, _request}
    end

    test "literal addresses are refused in every spelling", context do
      receiver = receiver()
      server = server(context, receiver, resolver: nil, allow_loopback: false)

      for host <- [
            "127.0.0.1",
            "[::1]",
            "[::ffff:127.0.0.1]",
            "169.254.169.254",
            "localhost",
            "2130706433",
            "0x7f.1"
          ] do
        url = "https://#{host}:#{receiver.port}/"
        response = subscribe(server, %{receiver | url: url}, secret())
        assert response["error"]["code"] in [-32_027, -32_602], "contacted #{host}"
      end

      refute_received {:webhook, _request}
    end

    test "the address is checked again for every delivery", context do
      receiver = receiver()
      {:ok, dns} = Agent.start_link(fn -> {127, 0, 0, 1} end)

      resolver = fn
        _host, :inet -> {:ok, [Agent.get(dns, & &1)]}
        _host, :inet6 -> {:error, :nxdomain}
      end

      server = server(context, receiver, resolver: resolver)
      subscribe!(server, receiver, secret())
      Agent.update(dns, fn _ -> {169, 254, 169, 254} end)
      append(context.log, ["a"])
      no_delivery(400)

      # The attempts are used up, which the refresh reports.
      status =
        eventually(fn ->
          result = subscribe!(server, receiver, secret())
          if result["truncated"], do: result["deliveryStatus"]
        end)

      assert %{"active" => true, "lastError" => "connection_refused", "failedSince" => _} = status
    end

    test "a redirect is a failure and is not followed", context do
      {receiver, answer} = switchable({200, [], ""})
      target = receiver()
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      answer.({307, [{"location", target.url}], ""})
      append(context.log, ["a"])
      urls = for _ <- 1..4, do: delivery().headers["host"]
      assert Enum.uniq(urls) == ["hooks.example.test:#{receiver.port}"]
      no_delivery()
    end
  end

  describe "retries" do
    test "keep the id and body and sign again with a fresh timestamp", context do
      receiver = receiver(failing(503))
      server = server(context, receiver, retry_delays_ms: [1_100, 20])
      secret = secret()
      subscribe!(server, receiver, secret)
      append(context.log, ["a"])

      attempts = for _ <- 1..3, do: delivery(3_000)
      assert [body] = attempts |> Enum.map(& &1.body) |> Enum.uniq()
      assert Jason.decode!(body)["eventId"] == "evt_a"
      assert Enum.all?(attempts, &(&1.headers["webhook-id"] == "evt_a"))
      assert Enum.all?(attempts, &(WebhookReceiver.verified_by(&1, [secret]) == [secret]))
      [first, second | _] = Enum.map(attempts, & &1.headers["webhook-timestamp"])
      assert String.to_integer(second) > String.to_integer(first)

      # Two delays are three attempts.
      no_delivery(400)
    end

    test "410 and 413 are not retried, and only 413 is a gap", context do
      {receiver, answer} = switchable({410, [], ""})
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      append(context.log, ["a"])
      assert delivery().json["eventId"] == "evt_a"
      no_delivery()
      assert %{"truncated" => false, "cursor" => "1"} = subscribe!(server, receiver, secret())

      answer.(fn
        %{json: %{"type" => _}} -> {200, [], ""}
        _event -> {413, [], ""}
      end)

      append(context.log, ["b"])
      assert delivery().json["eventId"] == "evt_b"
      assert %{"type" => "gap", "cursor" => "2"} = delivery().json
      no_delivery()

      assert %{"truncated" => true, "cursor" => "2", "deliveryStatus" => %{"active" => true}} =
               subscribe!(server, receiver, secret())

      # The subscription is unaffected.
      answer.({200, [], ""})
      append(context.log, ["c"])
      assert delivery().json["eventId"] == "evt_c"
    end

    test "Retry-After delays the next attempt", context do
      {receiver, answer} = switchable({429, [{"retry-after", "1"}], ""})
      server = server(context, receiver, retry_delays_ms: [20, 1_500])
      subscribe!(server, receiver, secret())
      append(context.log, ["a"])
      first = delivery()
      answer.({200, [], ""})
      second = delivery(3_000)
      assert second.at - first.at >= 990
    end

    test "abandoned events are a gap once delivery works again", context do
      {receiver, answer} = switchable({500, [], ""})
      server = server(context, receiver)
      secret = secret()
      subscribe!(server, receiver, secret)
      append(context.log, ["a"])
      for _ <- 1..4, do: assert(delivery().json["eventId"] == "evt_a")
      no_delivery()

      answer.({200, [], ""})
      append(context.log, ["b"])
      assert %{"eventId" => "evt_b", "cursor" => "2"} = delivery().json
      gap = delivery()
      assert %{"type" => "gap", "cursor" => cursor} = gap.json
      assert cursor in ["1", "2"]
      assert WebhookReceiver.verified_by(gap, [secret]) == [secret]
      no_delivery()

      assert %{"truncated" => true, "cursor" => "2", "deliveryStatus" => status} =
               subscribe!(server, receiver, secret)

      assert %{"active" => true, "lastError" => nil, "lastDeliveryAt" => at} = status
      assert {:ok, _, 0} = DateTime.from_iso8601(at)
      assert %{"truncated" => false} = subscribe!(server, receiver, secret)
    end

    test "an event over 256 KiB is not sent", context do
      receiver = receiver()
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      append(context.log, ["a"], %{data: %{"text" => String.duplicate("x", 256 * 1_024)}})
      assert %{"type" => "gap", "cursor" => "1"} = delivery().json
    end

    test "sustained failure suspends, and a refresh resumes what was waiting", context do
      {receiver, answer} = switchable({500, [], ""})
      server = server(context, receiver, retry_delays_ms: [1, 1, 600_000])
      subscribe!(server, receiver, secret())
      append(context.log, Enum.map(1..60, &"#{&1}"))

      eventually(fn ->
        {subscription, _lease_owner} = stored()
        subscription.active == false
      end)

      # Those already on their way still arrive.
      Process.sleep(500)
      attempts = Enum.count(flush(), &match?({:webhook, %{json: %{"eventId" => _}}}, &1))
      assert attempts in 100..120
      no_delivery()

      answer.({200, [], ""})
      %{"deliveryStatus" => status} = subscribe!(server, receiver, secret())
      assert %{"active" => false, "lastError" => "http_5xx", "failedSince" => _} = status

      delivered = for _ <- 1..60, do: delivery().json["eventId"]
      assert length(Enum.uniq(delivered)) == 60
      no_delivery()
      assert %{"cursor" => "60", "truncated" => false} = subscribe!(server, receiver, secret())
    end
  end

  # The only subscription in the store, and who leases it.
  defp stored do
    [{_key, {subscription, lease}}] = Enum.to_list(:sys.get_state(__MODULE__.Store))
    {subscription, lease && elem(lease, 0)}
  end

  describe "the payload cursor" do
    test "never passes an event that is not acknowledged", context do
      {receiver, answer} = switchable({200, [], ""})
      server = server(context, receiver, retry_delays_ms: [600, 20, 20])
      subscribe!(server, receiver, secret())

      # The first of three fails, so the two after it are acknowledged first.
      answer.(fn
        %{json: %{"eventId" => "evt_a"}} -> {500, [], ""}
        _other -> {200, [], ""}
      end)

      append(context.log, ["a", "b", "c"])
      first = for _ <- 1..3, into: %{}, do: delivery() |> then(&{&1.json["eventId"], &1.json})
      assert first["evt_a"]["cursor"] == "1"
      assert first["evt_b"]["cursor"] == "0"
      assert first["evt_c"]["cursor"] == "0"
      assert %{"cursor" => "0"} = subscribe!(server, receiver, secret())

      append(context.log, ["d"])
      assert %{"eventId" => "evt_d", "cursor" => "0"} = delivery().json

      answer.({200, [], ""})
      assert %{"eventId" => "evt_a", "cursor" => "1"} = delivery().json
      eventually(fn -> subscribe!(server, receiver, secret())["cursor"] == "4" end)
      append(context.log, ["e"])
      assert %{"eventId" => "evt_e", "cursor" => "5"} = delivery().json
      no_delivery()
    end
  end

  describe "secret rotation" do
    test "signs with both secrets for the grace period, then with the new one", context do
      receiver = receiver()
      server = server(context, receiver, secret_grace_ms: 600)
      [old, new, other] = [secret(), secret(), secret()]
      all = [old, new, other]
      subscribe!(server, receiver, old)
      append(context.log, ["a"])
      assert WebhookReceiver.verified_by(delivery(), all) == [old]

      subscribe!(server, receiver, new)
      append(context.log, ["b"])
      assert WebhookReceiver.verified_by(delivery(), all) == [old, new]
      # A refresh with the same secret does not extend the period.
      Process.sleep(300)
      subscribe!(server, receiver, new)
      Process.sleep(350)
      append(context.log, ["c"])
      assert WebhookReceiver.verified_by(delivery(), all) == [new]
    end

    test "a retry is signed with the secret that is current then", context do
      {receiver, answer} = switchable({500, [], ""})
      server = server(context, receiver, retry_delays_ms: [300], secret_grace_ms: 1)
      [old, new] = [secret(), secret()]
      subscribe!(server, receiver, old)
      append(context.log, ["a"])
      assert WebhookReceiver.verified_by(delivery(), [old, new]) == [old]
      answer.({200, [], ""})
      subscribe!(server, receiver, new)
      assert WebhookReceiver.verified_by(delivery(), [old, new]) == [new]
    end
  end

  describe "the end of a subscription" do
    test "events/unsubscribe stops deliveries and can be repeated", context do
      receiver = receiver(failing(500))
      server = server(context, receiver, retry_delays_ms: [200, 200, 200])
      subscribe!(server, receiver, secret())
      append(context.log, ["a"])
      delivery()

      assert unsubscribe(server, receiver)["result"]["resultType"] == "complete"
      no_delivery(400)
      assert unsubscribe(server, receiver)["result"]["resultType"] == "complete"
      append(context.log, ["b"])
      no_delivery()

      # The same key starts again from now.
      assert %{"cursor" => "2"} = subscribe!(server, receiver, secret())
    end

    test "unsubscribing works for a type that is gone, and checks its input", context do
      receiver = receiver()
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      assert %{"result" => _} = unsubscribe(server, receiver, %{}, %{scopes: []})
      assert %{} == :sys.get_state(__MODULE__.Store)

      for bad <- [%{"name" => nil}, %{"arguments" => []}, %{"delivery" => %{"url" => "x"}}] do
        assert %{"error" => %{"code" => -32_602}} = unsubscribe(server, receiver, bad)
      end
    end

    test "expiry stops deliveries without an envelope", context do
      receiver = receiver()
      server = server(context, receiver, min_ttl_ms: 2_000)
      subscribe!(server, receiver, secret(), %{"ttlMs" => 2_000})
      append(context.log, ["a"])
      assert %{"eventId" => "evt_a"} = delivery().json
      Process.sleep(2_100)
      append(context.log, ["b"])
      no_delivery(300)

      # The client's persisted cursor recovers what it missed.
      subscribe!(server, receiver, secret(), %{"cursor" => "1"})
      assert %{"eventId" => "evt_b"} = delivery().json
    end

    test "a refusal by the host ends it with a terminated envelope", context do
      {:ok, allowed} = Agent.start_link(fn -> true end)
      receiver = receiver()

      server =
        server(context, receiver,
          authorize: fn _subscription -> Agent.get(allowed, & &1) end,
          authorize_interval_ms: 100
        )

      secret = secret()
      %{"id" => id} = subscribe!(server, receiver, secret)
      append(context.log, ["a"])
      delivery()

      Agent.update(allowed, fn _ -> false end)
      request = delivery()

      assert request.json == %{
               "type" => "terminated",
               "error" => %{
                 "code" => -32_024,
                 "message" => "Forbidden",
                 "data" => %{"reason" => "Access revoked"}
               }
             }

      assert "msg_terminated_" <> _ = request.headers["webhook-id"]
      assert request.headers["x-mcp-subscription-id"] == id
      assert WebhookReceiver.verified_by(request, [secret]) == [secret]
      assert %{} == :sys.get_state(__MODULE__.Store)

      append(context.log, ["b"])
      no_delivery()
      assert %{"error" => %{"code" => -32_024}} = subscribe(server, receiver, secret)
    end

    test "a refusal by the handler, and a removed type, end it too", context do
      receiver = receiver()
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      set(context.log, %{fail: :forbidden})
      assert %{"type" => "terminated", "error" => %{"code" => -32_024}} = delivery().json

      set(context.log, %{fail: nil})
      subscribe!(server, receiver, secret())
      eventually(fn -> match?({_, owner} when is_binary(owner), stored()) end)
      flush()
      assert_receive {:handler, _request, _context}, 1_000
      :ok = API.replace_catalog(server, [])
      assert %{"type" => "terminated", "error" => %{"code" => -32_023}} = delivery().json
      assert %{} == :sys.get_state(__MODULE__.Store)
    end

    test "the envelope is retried like an event", context do
      {receiver, answer} = switchable({200, [], ""})
      server = server(context, receiver)
      subscribe!(server, receiver, secret())
      answer.({503, [], ""})
      set(context.log, %{fail: :forbidden})
      requests = for _ <- 1..4, do: delivery()
      assert [%{"type" => "terminated"}] = requests |> Enum.map(& &1.json) |> Enum.uniq()
      assert [_id] = requests |> Enum.map(& &1.headers["webhook-id"]) |> Enum.uniq()
      no_delivery()
    end

    test "a host callback that fails holds deliveries back and ends nothing", context do
      {:ok, answer} = Agent.start_link(fn -> true end)
      receiver = receiver()

      authorize = fn _subscription ->
        case Agent.get(answer, & &1) do
          :raise -> raise "database is down"
          other -> other
        end
      end

      server = server(context, receiver, authorize: authorize, authorize_interval_ms: 100)
      subscribe!(server, receiver, secret())
      Agent.update(answer, fn _ -> :raise end)
      Process.sleep(300)
      append(context.log, ["a"])
      no_delivery(300)
      assert {%{active: true}, _owner} = stored()

      assert %{"error" => %{"code" => -32_603}} = subscribe(server, receiver, secret())
      Agent.update(answer, fn _ -> {:ok, %{scopes: [@scope], role: :reader}} end)
      assert %{"eventId" => "evt_a"} = delivery(8_000).json
      contexts = for {:handler, _request, context} <- flush(), do: context
      assert %{role: :reader, principal: "user"} = List.last(contexts)
    end
  end

  describe "isolation" do
    test "principals and tenants do not share or reach each other's subscriptions", context do
      receiver = receiver()
      server = server(context, receiver)
      append(context.log, ["old"])

      callers = [
        %{principal: "a"},
        %{principal: "b"},
        %{principal: "a", tenant: "t"},
        %{principal: "a", attesto_mcp_claims: %{"iss" => "https://other.example", "sub" => "a"}}
      ]

      secrets = Enum.map(callers, fn _caller -> secret() end)

      ids =
        for {caller, secret} <- Enum.zip(callers, secrets),
            do: subscribe!(server, receiver, secret, %{}, caller)["id"]

      assert length(Enum.uniq(ids)) == 4

      append(context.log, ["x"])
      requests = for _ <- 1..4, do: delivery()

      # Each is signed with its own subscriber's secret and no other.
      for {id, secret} <- Enum.zip(ids, secrets) do
        request = Enum.find(requests, &(&1.headers["x-mcp-subscription-id"] == id))
        assert WebhookReceiver.verified_by(request, secrets) == [secret]
      end

      # One caller unsubscribing, or naming another's id, changes nothing else.
      unsubscribe(server, receiver, %{"id" => hd(ids)}, %{principal: "b"})
      append(context.log, ["y"])
      left = for _ <- 1..3, do: delivery().headers["x-mcp-subscription-id"]
      assert Enum.sort(left) == Enum.sort(List.delete_at(ids, 1))
      no_delivery()
    end

    test "an OAuth client that registers again keeps its user's subscription", context do
      receiver = receiver()
      server = server(context, receiver)
      claims = &%{principal: "a", attesto_mcp_claims: %{"sub" => "a", "client_id" => &1}}
      one = subscribe!(server, receiver, secret(), %{}, claims.("client-1"))
      two = subscribe!(server, receiver, secret(), %{}, claims.("client-2"))
      assert one["id"] == two["id"]
    end
  end

  describe "more than one node" do
    test "one lease holder delivers, and another takes over from the watermark", context do
      receiver = receiver()
      webhooks = [lease_ms: 2_500, delivery_timeout_ms: 2_000]
      one = server(context, receiver, webhooks)
      two = server(context, receiver, webhooks)
      secret = secret()
      subscribe!(one, receiver, secret)

      append(context.log, Enum.map(1..20, &"#{&1}"))
      ids = for _ <- 1..20, do: delivery().json["eventId"]
      assert length(Enum.uniq(ids)) == 20
      no_delivery()

      {_subscription, owner} = stored()
      holder = Enum.find([one, two], &(lease_owner(&1) == owner))
      other = if holder == one, do: two, else: one

      # A crash gives up nothing, so the lease has to end first.
      Process.unlink(holder)
      dispatcher = :sys.get_state(holder).event_webhooks.dispatcher
      workers = :sys.get_state(dispatcher).workers
      Enum.each([dispatcher, workers], &Process.unlink/1)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(workers),
          do: Process.exit(pid, :kill)

      Process.exit(dispatcher, :kill)
      append(context.log, ["after"])
      assert %{"eventId" => "evt_after", "cursor" => "21"} = delivery(8_000).json
      assert {_subscription, new_owner} = stored()
      assert new_owner == lease_owner(other)
      no_delivery()

      # A refresh or an unsubscribe on a node without the worker counts at once.
      append(context.log, ["last"])
      delivery()
      Agent.update(context.log, & &1)
      unsubscribe(other, receiver)
      append(context.log, ["never"])
      no_delivery(400)
    end

    test "a clean stop hands over at once", context do
      receiver = receiver()
      webhooks = [lease_ms: 60_000]
      one = server(context, receiver, webhooks)
      subscribe!(one, receiver, secret())
      eventually(fn -> match?({_, owner} when is_binary(owner), stored()) end)
      GenServer.stop(one)
      eventually(fn -> match?({_, nil}, stored()) end)

      _two = server(context, receiver, webhooks)
      append(context.log, ["a"])
      assert %{"eventId" => "evt_a"} = delivery().json
    end

    test "a stop during a claim leaves no lease behind", context do
      receiver = receiver()

      for _ <- 1..15 do
        one = server(context, receiver, lease_ms: 60_000)
        subscribe!(one, receiver, secret())
        GenServer.stop(one)
        eventually(fn -> match?({_, nil}, stored()) end)
      end
    end

    test "a node without the event type leaves the subscription alone", context do
      receiver = receiver()
      one = server(context, receiver)
      subscribe!(one, receiver, secret())
      GenServer.stop(one)

      {:ok, _bare} =
        Server.start_link(
          session_namespace: "webhooks",
          event_webhooks: [
            store: {Store, __MODULE__.Store},
            authorize: fn _ -> true end,
            claim_interval_ms: 20
          ]
        )

      Process.sleep(200)
      assert {_subscription, nil} = stored()
    end
  end

  defp lease_owner(server),
    do: :sys.get_state(:sys.get_state(server).event_webhooks.dispatcher).lease_owner

  describe "over HTTP" do
    setup context do
      receiver = receiver()
      server = server(context, receiver)
      config = AttestoMCP.Test.Factory.config()
      plug = plug(server, config)
      token = AttestoMCP.Test.Factory.access_token(config, scopes: [@read, @scope])
      %{receiver: receiver, server: server, plug: plug, config: config, token: token}
    end

    test "subscribe and unsubscribe check the mirrored headers", context do
      secret = secret()
      params = params(context.receiver, secret, %{"arguments" => %{"service" => "api"}})
      headers = [{"mcp-name", @event}, {"mcp-param-service", "api"}]

      for {method, params} <- [
            {"events/subscribe", params},
            {"events/unsubscribe", params}
          ] do
        assert {400, %{"error" => %{"code" => -32_020}}} = post(context, method, params, [])

        assert {400, %{"error" => %{"code" => -32_020}}} =
                 post(context, method, params, [{"mcp-name", @event}, {"mcp-param-service", "x"}])

        assert {200, %{"result" => %{"resultType" => "complete"}}} =
                 post(context, method, params, headers)
      end
    end

    test "deliveries go on with the principal of the token", context do
      params = params(context.receiver, secret())
      assert {200, _} = post(context, "events/subscribe", params, [{"mcp-name", @event}])
      append(context.log, ["a"])
      assert %{"eventId" => "evt_a"} = delivery().json
      contexts = for {:handler, _request, handler_context} <- flush(), do: handler_context
      assert [principal] = contexts |> Enum.map(& &1.principal) |> Enum.uniq()
      assert is_binary(principal)
      assert %{scopes: scopes} = List.last(contexts)
      assert @scope in scopes
    end

    test "`:authorize` gets the jti of the access token", context do
      authorize = recording_authorize()
      server = server(context, context.receiver, authorize: authorize)

      plug = plug(server, context.config)
      {:ok, claims} = Token.peek_signed_claims(context.config, context.token)
      params = params(context.receiver, secret())

      assert {200, _} =
               post(%{context | plug: plug}, "events/subscribe", params, [{"mcp-name", @event}])

      assert_received {:authorize, %{jti: jti, grant_id: nil}}
      assert is_binary(jti) and jti == claims["jti"]
    end

    test "a token without the scope is refused", context do
      token = AttestoMCP.Test.Factory.access_token(context.config, scopes: [@scope])
      params = params(context.receiver, secret())

      assert {403, _} =
               post(%{context | token: token}, "events/subscribe", params, [{"mcp-name", @event}])
    end
  end

  defp plug(server, config) do
    AttestoMCP.Server.Plug.init(
      server: server,
      path: "/mcp",
      auth: [config: config, resource: "https://mcp.example.com/mcp"]
    )
  end

  defp post(context, method, params, headers) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: method,
        params: Map.put(params, "_meta", meta)
      })

    conn =
      conn(:post, "/mcp", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("authorization", "Bearer " <> context.token)
      |> put_req_header("mcp-protocol-version", @modern)
      |> put_req_header("mcp-method", method)

    conn =
      Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)

    conn = AttestoMCP.Server.Plug.call(conn, context.plug)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  describe "what is kept out of logs and telemetry" do
    test "secrets, bodies and URLs", context do
      {receiver, answer} = switchable({500, [], "secret page"})
      test = self()

      :telemetry.attach_many(
        __MODULE__,
        for(
          name <- [:subscription, :verification, :delivery],
          do: [:attesto_mcp_server, :event_webhook, name]
        ),
        fn event, measurements, metadata, _config ->
          send(test, {:telemetry, List.last(event), measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(__MODULE__) end)
      secret = secret()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          server = server(context, receiver)
          subscribe!(server, receiver, secret)
          append(context.log, ["confidential"])
          for _ <- 1..4, do: delivery()
          answer.({200, [], ""})
          append(context.log, ["b"])
          for _ <- 1..2, do: delivery()

          Process.sleep(200)

          # A crash report of a worker that holds all of it.
          dispatcher = :sys.get_state(server).event_webhooks.dispatcher

          [{_, worker, _, _}] =
            DynamicSupervisor.which_children(:sys.get_state(dispatcher).workers)

          monitor = Process.monitor(worker)
          send(worker, {:overdue, :not_a_reference})
          :sys.replace_state(worker, &Map.delete(&1, :store_retry_at))
          send(worker, :refreshed)
          assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 8_000
        end)

      assert log =~ "sub_"

      events =
        for {:telemetry, name, measurements, metadata} <- flush(),
            do: {name, measurements, metadata}

      for text <- [log, inspect(events, limit: :infinity, printable_limit: :infinity)] do
        refute text =~ "whsec_"
        refute text =~ "confidential"
        refute text =~ "hooks.example.test"
        refute text =~ "/hooks/abc"
      end

      outcomes =
        Enum.frequencies_by(events, fn {name, _, metadata} ->
          {name, metadata[:kind], metadata.outcome, metadata[:reason]}
        end)

      assert outcomes[{:subscription, nil, :created, nil}] == 1
      assert outcomes[{:verification, nil, :ok, nil}] == 1
      assert outcomes[{:delivery, :event, :failed, :http_5xx}] == 3
      assert outcomes[{:delivery, :event, :abandoned, :http_5xx}] == 1
      assert outcomes[{:delivery, :event, :acknowledged, nil}] == 1
      assert outcomes[{:delivery, :gap, :acknowledged, nil}] == 1
      assert Enum.all?(events, fn {_, _, metadata} -> metadata.primitive_identity == @event end)
    end
  end
end
