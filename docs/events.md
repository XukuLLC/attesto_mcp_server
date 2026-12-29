# MCP Events

[MCP Events](https://github.com/modelcontextprotocol/ext-events) lets a client
learn about changes in your application, such as a new incident, by polling,
over an open stream, or by receiving a webhook. The extension is in beta and may
still change. The server implements it for `2026-07-28`. Poll and push work
without configuration; [webhook delivery](#webhook-delivery) is off until you
configure it.

## Registering an event type

Register an event type to turn the extension on:

```elixir
:ok = API.register_event(server, "incident.created", %{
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
```

## The handler

One handler serves every mode. It returns the events after a cursor:

```elixir
def events(%{arguments: arguments} = request, context) do
  if MyApp.Policy.can_watch?(context.principal, arguments["service"]),
    do: {:ok, batch(request)},
    else: {:error, :forbidden}
end

defp batch(%{cursor: nil}), do: %{events: [], cursor: latest_position()}

defp batch(%{arguments: arguments, cursor: cursor, max_events: limit}) do
  {rows, more?} = incidents_after(cursor, arguments["service"], limit)

  %{
    events: Enum.map(rows, &%{
      event_id: &1.id,
      timestamp: &1.inserted_at,
      cursor: position(&1),
      data: %{id: &1.id}
    }),
    cursor: next_position(rows, cursor),
    has_more: more?
  }
end
```

- The server keeps no event history. The source must be able to read events
  after a cursor. An increasing database key alone is not a safe cursor when
  several transactions write; see [below](#cursors-from-a-database-table).
- Every result needs a cursor, though the protocol allows `null` for sources
  that cannot replay. If your source keeps its events only in memory, return a
  position in that memory, and treat positions from before a restart as cursors
  you cannot use.
- A `nil` cursor means "start from now". Return the current position and no
  events. Check access first: this is how most subscriptions start.
- The request also has `:max_age_ms` (or `nil`) and `:mode`. When
  `:max_age_ms` or your own retention skips events, return `truncated: true`.
  `:mode` is `:poll`, `:push` or `:webhook`.
- Clients can send any string as a cursor. For one you cannot use, because it is
  malformed or is ahead of your data after a restore, return the current position
  with no events and `truncated: true`. The client then knows it may have missed
  events and continues from there. Do not return an error, and do not read on
  from a position that is ahead: new events up to it would be skipped silently.
- `{:error, :forbidden}` refuses the subscription. For any other failure the
  client may read, return `{:error, AttestoMCP.Server.Result.error("Incident
  feed is offline", "feed_offline")}`. Every other reason, including
  `{:error, "text"}`, becomes a generic internal error so that private details
  do not leak. An error on an open stream is sent to the client and the handler
  runs again. A webhook client is not told; the run is repeated.
- Use the source's stable ID as `:event_id`. Delivery is at least once, and
  clients deduplicate on it. Give each event its own `:cursor` when you can, so
  a client that disconnects in the middle of a batch repeats fewer events.
- A run returns at most 100 events. An `:event_id` is at most 256 bytes, and a
  cursor at most 4,096.

### Invalid results

The server checks every batch, and one invalid event refuses
all of it, because skipping the event would lose it without anyone knowing. The
cursor does not move, so the next run meets the same event: polls keep failing, a
push stream sends an error every five seconds, and a webhook delivers nothing
more. Attach a handler to the telemetry event that says which event it was:

```elixir
:telemetry.attach(
  "mcp-invalid-events",
  [:attesto_mcp_server, :event, :invalid_result],
  fn _event, _measurements, metadata, _config ->
    metadata = Map.take(metadata, [:primitive_identity, :reason, :event_id, :detail])
    Logger.error("invalid MCP event: " <> inspect(metadata))
  end,
  nil
)
```

`:primitive_identity` is the event type. `:reason` is one of
`:event_id_invalid`, `:event_timestamp_invalid`, `:event_cursor_invalid`,
`:event_meta_invalid`, `:event_data_invalid`, `:payload_schema_mismatch` and
`:event_invalid` for one event, and `:batch_invalid`, `:events_invalid`,
`:too_many_events`, `:events_without_cursor`, `:batch_cursor_invalid`,
`:truncated_invalid`, `:has_more_invalid` and `:next_poll_ms_invalid` for the
batch. `:event_id` is the ID your handler gave the event, and for
`:payload_schema_mismatch` `:detail` lists the failing fields without their
values, such as `/id: type`. Correct the data or the schema, or leave the event
out and return `truncated: true` so that clients know.

### Auditing subscriptions

`:opening` in the request is `true` on the run that
opens a subscription, and `false` on the later runs of that stream or webhook:

```elixir
def events(%{opening: true} = request, context) do
  MyApp.Audit.subscribed(context.principal, request.arguments, request.mode)
  # ...
end
```

- A push client opens a new stream whenever it reconnects, at least every
  `subscription_timeout`. With a `nil` cursor it starts a subscription; with a
  saved cursor it resumes one.
- For a webhook, refreshing an existing subscription does not run the handler
  with `:opening`. The run comes before the endpoint is checked, so the
  subscription can still be refused after it.
- A poll is `:opening` only when its cursor is `nil`. The server keeps no state
  between polls, so it cannot tell a client that resumes from a saved cursor
  from one that never stopped.

For exactly one entry per subscription, insert the entry under a unique key,
such as the principal, event type and arguments, and ignore conflicts.

### Cursors from a database table

A sequence gives out keys in the order of the inserts, not of the commits. If
transaction A takes id 1 and transaction B takes id 2 and commits first, a reader
sees 2, moves its cursor past it, and never sees 1.

Make the order of the ids the order of the commits by letting one writer at a
time through, from before the insert until its commit:

```elixir
Repo.transaction(fn ->
  # ... other work, so the lock is held briefly ...
  Repo.query!("SELECT pg_advisory_xact_lock(hashtext('incident_events'))")
  Repo.insert!(%IncidentEvent{incident_id: incident.id})
end)
```

PostgreSQL releases the lock after the commit is visible. Every writer to the
table has to take it before the id is assigned, and the sequence must keep its
default `CACHE 1`.

If writers cannot wait for each other, store the writing transaction in a column
`xid xid8 NOT NULL DEFAULT pg_current_xact_id()`, order by `(xid, id)`, use both
as the cursor, and read only rows with
`xid < pg_snapshot_xmin(pg_current_snapshot())`. The cost is delay: a writing
transaction left open in any database on the PostgreSQL server holds back every
event after it.

The cursor and its checks for the first pattern:

```elixir
defp batch(%{cursor: nil}), do: %{events: [], cursor: to_string(latest_id())}

defp batch(%{cursor: cursor} = request) do
  latest = latest_id()

  case Integer.parse(cursor) do
    {id, ""} when id >= 0 and id <= latest -> read_after(id, request)
    _ -> %{events: [], cursor: to_string(latest), truncated: true}
  end
end

defp latest_id, do: Repo.aggregate(IncidentEvent, :max, :id) || 0
```

If you delete old rows, keep the newest one so that `latest_id/0` does not go
back to 0, and return `truncated: true` for a cursor older than the oldest row
you deleted.

## Push delivery

For an open `events/stream` the server runs the handler every
`:next_poll_ms` from its last result, or every `event_poll_ms` (default
`5_000`). To deliver sooner, call `API.notify_event(server, "incident.created")`
after the change commits. The call wakes streams on the current node only. In a
cluster, call it on each node, for example from a Phoenix PubSub subscriber, or
let the interval pick the change up.

Streams send a heartbeat after `event_heartbeat_ms` (default `30_000`) without
other traffic. A client can ask for an interval between 5 and 60 seconds. A
handler run must finish within the heartbeat interval, and may get only half of
it; a slower run is stopped, reported to the client and tried again.
`subscription_timeout` limits how long one stream stays open, and the client
then reconnects from its cursor.

## Authorization

`events/*` methods require `resources_read` over HTTP unless
`scope_map` or `scope_policy` says otherwise, plus the event type's own scopes
and `:authorize`. An event type the caller cannot use is missing from
`events/list` and otherwise looks unregistered. Every run on a stream checks
the access token, the scopes, `:authorize` and the handler's own check again. If
access is lost, the subscription ends with `Forbidden`. If the token no longer
verifies, for example because it expired, the stream closes and the client
reconnects with a new token. As with `subscriptions/listen`, this check uses
Attesto's own token verification and the `:principal` callback, not a custom
`:verify`. Revocation that only `:verify` knows about applies when the client
next connects, so refuse it in the handler or shorten `subscription_timeout` if
that is too late.

Open streams do not count toward `max_concurrency`, but each handler run does.
Opening a stream uses the `:subscriptions` rate limit and polling uses
`:calls`. There is no limit on how many streams a caller can hold open, so set
the `:subscriptions` limit and `event_poll_ms` with the cost of your handler in
mind.

`notifications/events/list_changed` is not sent.

## Webhook delivery

With webhooks a client calls `events/subscribe` with an HTTPS URL and a signing
secret, and the server posts each event there until the subscription expires.
The client refreshes the subscription by sending the same call again.

Add Mint and a store, pass `:event_webhooks` to the server, and offer `:webhook`
on the event types that may use it:

```elixir
# mix.exs
{:mint, ">= 1.12.2 and < 2.0.0"}
```

```elixir
{:ok, store} =
  AttestoMCP.Server.EventSubscriptionStore.Ecto.new(
    repo: MyApp.Repo,
    namespace: "my-app-mcp",
    encryption_key: Base.decode64!(System.fetch_env!("MCP_WEBHOOK_KEY"))
  )

{AttestoMCP.Server,
 session_namespace: "my-app-mcp",
 event_webhooks: [
   store: {AttestoMCP.Server.EventSubscriptionStore.Ecto, store},
   authorize: &MyApp.Policy.webhook_access/1
 ]}

API.register_event(server, "incident.created", %{
  delivery: [:poll, :push, :webhook],
  required_scopes: ["incidents:read"],
  handler: &MyApp.Incidents.events/2
})
```

Create the table with
`mix attesto_mcp_server.gen.migration --repo MyApp.Repo --event-subscriptions`.
The encryption key is 32 random bytes and protects the clients' signing secrets
in the database. To replace it, pass `[new_key, old_key]` until every
subscription has been refreshed or has expired. `namespace` must equal
`session_namespace`.

`AttestoMCP.Server.EventSubscriptionStore.ETS` keeps subscriptions in memory for
one node: start it with `start_link/1` and pass its pid or name as the handle. A
restart loses them, so it limits a subscription to one hour. Other databases can
implement the `AttestoMCP.Server.EventSubscriptionStore` behaviour.

### Webhook authorization

A webhook outlives the access token that created it, so you
have to say whether the principal may still receive events. `:authorize` gets a
map with `:id`, `:name`, `:arguments`, `:principal`, `:tenant`, `:issuer`,
`:subject`, `:client_id`, `:scopes`, `:jti` and `:grant_id`, and returns:

| Result | Effect |
| --- | --- |
| `true` or `:ok` | Deliver. |
| `{:ok, map}` | Deliver, and merge the map into the handler context. Return `:scopes` here if they can change. |
| `false` or `{:error, :forbidden}` | Access is revoked. The client gets a signed `terminated` message and the subscription is deleted. |
| Anything else, or an exception | Unknown. Nothing is delivered, and the server asks again in 5 seconds. |

It runs when a client subscribes and at most every `authorize_interval_ms`
(default one minute) while the subscription is active. The event type's scopes
and `:authorize`, and the handler's own check, apply on each handler run as for
the other modes. Check the current state of the user and the grant in this
callback. A callback that always returns `true` keeps delivering to a disabled
user until the subscription expires.

`:jti` is the `jti` of the access token that created the subscription or last
refreshed it, so you can ask your revocation store about it. With
attesto_phoenix 6.2 or later that is `code_store.access_token_revoked?(jti)`,
which also answers for tokens whose authorization code or refresh family was
revoked.
`:grant_id` is the value of the access-token claim that `grant_id_claim` names,
for a host that revokes by grant: set it to the same claim as attesto_phoenix's
`:authorization_grant_id_claim`. Both are `nil` when the token has no such
claim, and for subscriptions that an earlier release stored, until the client
refreshes them. A refresh replaces both, and the server asks `:authorize` again
at once.

`events/subscribe` and `events/unsubscribe` need an authenticated principal, so
stdio callers are refused.

### Accepted URLs

Callback URLs come from clients. Each must use
`https`, have no user info or fragment, and resolve only to public addresses.
The server connects to the address it checked, does not follow redirects, and
checks again on every attempt. Before the first delivery it posts a signed
challenge that the endpoint must echo, unless the URL is under one of your
`verified_urls`. A successful check is remembered for that principal and URL for
`verification_ttl_ms`. Set `allowed_urls` to accept only URLs under the given
prefixes. A refused address is reported to the client as `connection_refused`,
the same as a closed port.

### Delivery

Each event is one `POST` signed as described by
[Standard Webhooks](https://www.standardwebhooks.com). A `2xx` answer
acknowledges it. `410` abandons that event, `413` abandons it and is reported as
a gap, and anything else is retried after `retry_delays_ms` with the same
`webhook-id` and body and a fresh timestamp and signature. After the last retry
the event is abandoned. The client learns that events were lost from a signed
`gap` message once delivery works again, and from `truncated` when it refreshes.
If deliveries keep failing, the server suspends the subscription until the
client refreshes it.

Delivery is at least once and not ordered. The `cursor` in each body never passes
an event that is still unacknowledged, so a client can store it and resume from
it. After a node stops, another continues from the last such cursor and can
repeat events.

By default `webhook-id` is the event's `eventId`, because receivers in use
compare the two. An `:event_id` that has characters other than letters, digits,
`_` and `-`, or more than 256 of them, cannot be sent this way: the event is
skipped and reported as a gap. Set `webhook_id: :random` if your event IDs look
like that and your clients accept it.

When a client changes its secret, deliveries carry signatures from both secrets
for `secret_grace_ms`.

### Options

`store` and `authorize` are required.

| Option | Default | Meaning |
| --- | --- | --- |
| `max_ttl_ms`, `min_ttl_ms` | one day, 5 minutes | Limits on the lifetime a client asks for. The maximum is one hour with the ETS store. |
| `ttl_ms` | `max_ttl_ms` | Lifetime when the client does not ask. |
| `max_per_principal`, `max_subscriptions` | `100`, `10_000` | Live subscriptions per principal and in the store. |
| `allowed_urls`, `verified_urls` | none | URL prefixes; see [accepted URLs](#accepted-urls). |
| `verification_ttl_ms` | one day | How long a verified endpoint is remembered. |
| `authorize_interval_ms` | `60_000` | Time between `:authorize` calls. |
| `grant_id_claim` | none | The access-token claim whose value `:authorize` gets as `:grant_id`. |
| `retry_delays_ms` | `[5_000, 30_000, 120_000, 480_000]` | One to four delays, 750 seconds in total. Up to 20% is added at random. |
| `delivery_timeout_ms` | `10_000` | Limit for one attempt. |
| `secret_grace_ms` | `900_000` | How long an old secret also signs. |
| `webhook_id` | `:event_id` | Or `:random`. |
| `claim_interval_ms`, `lease_ms` | `5_000`, `45_000` | How often a node looks for subscriptions without a worker, and how long a worker's claim lasts without renewal. |
| `connect_options` | `[]` | Mint options, for example your own CA certificates. |
| `allow_loopback`, `allowed_cidrs`, `resolver` | off | Exceptions to the address check, for tests and private networks. |

### Running several nodes

One node at a time delivers a subscription. If it stops cleanly
another takes over at its next claim, otherwise when the lease ends. A node only
takes subscriptions whose event type it has registered. `API.notify_event/2`
wakes the workers on the current node, so call it on every node or let the
interval pick the change up. Handler runs count toward `max_concurrency` and the
principal's concurrency limit. Endpoint checks have their own rate limit,
`webhook_verifications`, per destination host.
