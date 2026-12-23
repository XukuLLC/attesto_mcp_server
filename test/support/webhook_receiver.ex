defmodule AttestoMCP.Server.WebhookReceiver do
  @moduledoc false
  # A TLS webhook endpoint for tests. It parses requests itself and verifies
  # signatures from the Standard Webhooks text, without the server's own code.
  #
  # Every request is sent to the owner as `{:webhook, request}` and answered by
  # `respond.(request)`, which returns `{status, headers, body}` or `:hang`.

  def start(respond, opts \\ []) do
    owner = self()
    host = Keyword.get(opts, :host, "hooks.example.test")
    %{server_config: server, client_config: client} = certificates(host)

    {:ok, listener} =
      :ssl.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1},
        cert: server[:cert],
        key: server[:key],
        cacerts: server[:cacerts],
        log_level: :none
      ])

    {:ok, {_address, port}} = :ssl.sockname(listener)

    pid =
      ExUnit.Callbacks.start_supervised!({Task, fn -> accept(listener, owner, respond) end},
        id: make_ref()
      )

    %{
      pid: pid,
      port: port,
      url: "https://#{host}:#{port}/hooks/abc",
      cacerts: client[:cacerts]
    }
  end

  @doc "Answers endpoint checks, and everything else with `respond`."
  def verifying(respond \\ fn _request -> {200, [], ""} end) do
    fn
      %{json: %{"type" => "verification", "challenge" => challenge}} ->
        {200, [], Jason.encode!(%{"challenge" => challenge})}

      request ->
        respond.(request)
    end
  end

  @doc "The secrets among `secrets` whose signature is on the request."
  def verified_by(request, secrets) do
    headers = request.headers
    signatures = String.split(headers["webhook-signature"], " ")
    signed = "#{headers["webhook-id"]}.#{headers["webhook-timestamp"]}.#{request.body}"

    Enum.filter(secrets, fn "whsec_" <> encoded ->
      mac = :crypto.mac(:hmac, :sha256, Base.decode64!(encoded), signed)
      ("v1," <> Base.encode64(mac)) in signatures
    end)
  end

  defp accept(listener, owner, respond) do
    {:ok, transport} = :ssl.transport_accept(listener)

    pid =
      spawn(fn ->
        receive do
          :go -> serve(transport, owner, respond)
        end
      end)

    :ok = :ssl.controlling_process(transport, pid)
    send(pid, :go)
    accept(listener, owner, respond)
  end

  defp serve(transport, owner, respond) do
    with {:ok, socket} <- :ssl.handshake(transport, 5_000),
         {:ok, request} <- read(socket, "") do
      # Settled first, so a test that changes the answer once it has seen a
      # request cannot change the answer to that request.
      answer = respond.(request)
      send(owner, {:webhook, request})

      case answer do
        :hang ->
          Process.sleep(:infinity)

        {status, headers, body} ->
          lines = Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)

          :ssl.send(socket, [
            "HTTP/1.1 #{status} Status\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n",
            lines,
            "\r\n",
            body
          ])

          :ssl.close(socket)
      end
    end
  end

  defp read(socket, data) do
    with [head, body] <- String.split(data, "\r\n\r\n", parts: 2),
         [request_line | lines] = String.split(head, "\r\n"),
         headers = Map.new(lines, &header/1),
         true <- byte_size(body) >= String.to_integer(headers["content-length"] || "0") do
      json =
        case Jason.decode(body) do
          {:ok, json} -> json
          _ -> nil
        end

      {:ok,
       %{
         line: request_line,
         headers: headers,
         body: body,
         json: json,
         at: System.monotonic_time(:millisecond)
       }}
    else
      _incomplete ->
        with {:ok, more} <- :ssl.recv(socket, 0, 5_000), do: read(socket, data <> more)
    end
  end

  defp header(line) do
    [name, value] = String.split(line, ":", parts: 2)
    {String.downcase(name), String.trim(value)}
  end

  defp certificates(host) do
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    extension = {:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(host)]}

    :public_key.pkix_test_data(%{
      server_chain: %{root: key, intermediates: [], peer: [{:extensions, [extension]} | key]},
      client_chain: %{root: key, intermediates: [], peer: key}
    })
  end
end
