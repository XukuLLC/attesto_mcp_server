defmodule AttestoMCP.Server.EventWebhooks.Client do
  @moduledoc false
  # Sends one signed webhook message. Deliveries and endpoint checks take this
  # path and no other: the address is checked and pinned for this request,
  # redirects are not followed, and nothing of the response leaves this module
  # except its status, its body for the endpoint check, and `Retry-After`.

  alias Attesto.{OutboundTarget, PinnedHTTP}
  alias AttestoMCP.Server.EventWebhooks.Signature

  # Reading stops here. The rest of a longer response is not an error, since an
  # endpoint's 2xx counts whatever page it returns with it.
  @max_response_bytes 4_096
  @max_body_bytes 256 * 1_024

  @type message :: %{
          url: String.t(),
          webhook_id: String.t(),
          subscription_id: String.t(),
          body: binary(),
          secrets: [String.t()]
        }

  @type failure :: :connection_refused | :timeout | :tls_error

  @doc "The largest body the server sends."
  def max_body_bytes, do: @max_body_bytes

  @doc "Whether the optional HTTP client is installed."
  def available?, do: Code.ensure_loaded?(Mint.HTTP)

  @doc """
  Sends `message` with a fresh timestamp and signature.

  Runs in the calling process. The deadline covers the request, but not a
  hanging DNS resolver, so callers also bound the process.
  """
  @spec post(message(), map()) ::
          {:ok,
           %{status: non_neg_integer(), body: binary(), retry_after_ms: nil | non_neg_integer()}}
          | {:error, failure()}
  def post(message, config) do
    deadline = System.monotonic_time(:millisecond) + config.delivery_timeout_ms

    with {:ok, target} <- screen(message.url, config) do
      case PinnedHTTP.passive_request(target,
             method: "POST",
             headers: headers(message),
             body: message.body,
             deadline: deadline,
             max_attempts: length(target.addresses),
             connect_options: config.connect_options,
             on_head: &%{status: &1, headers: &2, body: ""},
             on_data: &read_body/2
           ) do
        {:ok, response} ->
          {:ok,
           %{
             status: response.status,
             body: response.body,
             retry_after_ms: retry_after_ms(response.headers)
           }}

        {:error, {_sent, cause}} ->
          {:error, failure(cause)}
      end
    end
  end

  defp read_body(data, response) do
    body = response.body <> data

    if byte_size(body) > @max_response_bytes,
      do: {:halt, %{response | body: binary_part(body, 0, @max_response_bytes)}},
      else: {:cont, %{response | body: body}}
  end

  defp screen(url, config) do
    case OutboundTarget.screen(url, config.target_options) do
      {:ok, target} -> {:ok, target}
      # A client cannot tell a refused address from a closed port.
      {:error, _reason} -> {:error, :connection_refused}
    end
  end

  defp headers(message) do
    timestamp = System.system_time(:second)

    [
      {"content-type", "application/json"},
      {"user-agent", "attesto_mcp_server"},
      {"webhook-id", message.webhook_id},
      {"webhook-timestamp", Integer.to_string(timestamp)},
      {"webhook-signature",
       Signature.sign(message.secrets, message.webhook_id, timestamp, message.body)},
      {"x-mcp-subscription-id", message.subscription_id}
    ]
  end

  defp failure(:deadline_exceeded), do: :timeout
  defp failure({:transport, :timeout}), do: :timeout
  defp failure({:transport, {:tls_alert, _alert}}), do: :tls_error
  defp failure({:transport, {:bad_cert, _reason}}), do: :tls_error
  defp failure({:transport, {:options, _reason}}), do: :tls_error
  defp failure({:transport, cause}) when is_tuple(cause), do: failure(cause)
  defp failure(_cause), do: :connection_refused

  # Only the delay form. The date form is rare, and a missing value leaves the
  # ordinary backoff in place.
  defp retry_after_ms(headers) do
    with {_name, value} <- Enum.find(headers, &(String.downcase(elem(&1, 0)) == "retry-after")),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      seconds * 1_000
    else
      _ -> nil
    end
  end
end
