defmodule AttestoMCP.Server.EventWebhooks.Signature do
  @moduledoc false
  # Standard Webhooks symmetric signatures (`v1`): HMAC-SHA256 over
  # `id.timestamp.body`, keyed with the bytes a `whsec_` secret encodes.

  @prefix "whsec_"
  @min_bytes 24
  @max_bytes 64
  # Base64 of 64 bytes, padded.
  @max_encoded_bytes 88

  @doc "The key bytes of a `whsec_` secret of 24 to 64 bytes."
  @spec key(term()) :: {:ok, binary()} | :error
  def key(@prefix <> encoded) when byte_size(encoded) <= @max_encoded_bytes do
    case Base.decode64(encoded, padding: false) do
      {:ok, key} when byte_size(key) in @min_bytes..@max_bytes -> {:ok, key}
      _other -> :error
    end
  end

  def key(_secret), do: :error

  @doc "The `webhook-signature` value: one signature for each secret, separated by spaces."
  @spec sign([String.t()], String.t(), integer(), iodata()) :: String.t()
  def sign(secrets, id, timestamp, body) do
    signed = [id, ?., Integer.to_string(timestamp), ?., body]

    Enum.map_join(secrets, " ", fn secret ->
      {:ok, key} = key(secret)
      "v1," <> Base.encode64(:crypto.mac(:hmac, :sha256, key, signed))
    end)
  end
end
