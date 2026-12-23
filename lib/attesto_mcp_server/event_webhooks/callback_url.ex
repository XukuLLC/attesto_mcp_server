defmodule AttestoMCP.Server.EventWebhooks.CallbackURL do
  @moduledoc false
  # Static checks of a callback URL. The address it resolves to is checked by
  # `Attesto.OutboundTarget` on every request.

  @max_bytes 2_048

  @doc "Whether a client may name this URL: `https`, a host, no credentials and no fragment."
  @spec valid?(term()) :: boolean()
  def valid?(url), do: match?({:ok, _uri}, parse(url))

  @doc "The host a URL names, in lower case."
  @spec host(String.t()) :: String.t()
  def host(url), do: url |> URI.parse() |> Map.fetch!(:host) |> String.downcase()

  @doc """
  Whether a URL is under one of `prefixes`: the same origin, and a path that
  begins with the prefix's path at a segment boundary.

  A path with dot segments or an encoded slash is under no prefix, because the
  receiver may resolve it to somewhere else.
  """
  @spec under?(String.t(), [String.t()]) :: boolean()
  def under?(url, prefixes) do
    with {:ok, uri} <- parse(url), true <- plain_path?(uri.path || "/") do
      Enum.any?(prefixes, fn prefix ->
        {:ok, allowed} = parse(prefix)
        origin(uri) == origin(allowed) and path_under?(uri.path || "/", allowed.path || "/")
      end)
    else
      _ -> false
    end
  end

  @doc "Whether a host may configure this string as a prefix."
  @spec valid_prefix?(term()) :: boolean()
  def valid_prefix?(prefix) do
    case parse(prefix) do
      {:ok, %URI{query: nil} = uri} -> plain_path?(uri.path || "/")
      _other -> false
    end
  end

  defp parse(url) when is_binary(url) and byte_size(url) <= @max_bytes do
    with true <- url =~ ~r/\A[\x21-\x7E]+\z/,
         {:ok, %URI{scheme: "https", host: host, userinfo: nil, fragment: nil} = uri}
         when is_binary(host) and host != "" <- URI.new(url) do
      {:ok, uri}
    else
      _ -> :error
    end
  end

  defp parse(_url), do: :error

  defp origin(uri), do: {String.downcase(uri.host), uri.port}

  defp path_under?(path, prefix) do
    if String.ends_with?(prefix, "/"),
      do: String.starts_with?(path, prefix),
      else: path == prefix or String.starts_with?(path, prefix <> "/")
  end

  defp plain_path?(path) do
    decoded = path |> String.downcase() |> String.replace("%2e", ".")

    not String.contains?(decoded, ["\\", "%2f", "%5c"]) and
      not Enum.any?(String.split(decoded, "/"), &(&1 in [".", ".."]))
  end
end
