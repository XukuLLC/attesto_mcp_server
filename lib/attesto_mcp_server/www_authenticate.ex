defmodule AttestoMCP.Server.WWWAuthenticate do
  @moduledoc false
  # Single-challenge parser for RFC 9110 §11.2 (`auth-scheme [ 1*SP #auth-param ]`).
  # Parses `token BWS "=" BWS ( token / quoted-string )` parameters with
  # RFC 9110 §5.6.4 `quoted-pair` escapes so substrings inside quoted values are
  # not mistaken for separate auth-params.

  # RFC 9110 §5.6.2 `tchar`.
  defguardp is_tchar(byte)
            when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or
                   byte in [?!, ?#, ?$, ?%, ?&, ?', ?*, ?+, ?-, ?., ?^, ?_, ?`, ?|, ?~]

  # RFC 9110 §5.6.3 `OWS` / `BWS`.
  defguardp is_ows(byte) when byte in [?\s, ?\t]

  # RFC 9110 §5.6.4 `qdtext` (`HTAB / SP / %x21 / %x23-5B / %x5D-7E / obs-text`).
  defguardp is_qdtext(byte)
            when byte in [?\t, ?\s, 0x21] or byte in 0x23..0x5B or
                   byte in 0x5D..0x7E or byte in 0x80..0xFF

  # RFC 9110 §5.6.4 `quoted-pair` target (`HTAB / SP / VCHAR / obs-text`).
  defguardp is_quoted_pair_char(byte)
            when byte in [?\t, ?\s] or byte in 0x21..0x7E or byte in 0x80..0xFF

  @doc false
  @spec parse_challenge(term()) :: {:ok, {String.t(), [{String.t(), String.t()}]}} | :error
  def parse_challenge(challenge) when is_binary(challenge) do
    with {:ok, scheme, rest} <- parse_token(challenge) do
      case rest do
        <<>> ->
          {:ok, {scheme, []}}

        <<?\s, tail::binary>> ->
          with {:ok, params} <- parse_params(skip_sp(tail), [], MapSet.new()) do
            {:ok, {scheme, params}}
          end

        _other ->
          :error
      end
    end
  end

  def parse_challenge(_other), do: :error

  @doc false
  @spec param(term(), String.t()) :: {:ok, String.t()} | :error
  def param(challenge, name) when is_binary(challenge) and is_binary(name) do
    target = String.downcase(name)

    with {:ok, {_scheme, params}} <- parse_challenge(challenge) do
      case List.keyfind(params, target, 0) do
        {^target, value} -> {:ok, value}
        nil -> :error
      end
    end
  end

  def param(_challenge, _name), do: :error

  defp parse_params(<<>>, acc, _seen), do: {:ok, Enum.reverse(acc)}

  defp parse_params(<<?,, rest::binary>>, acc, seen),
    do: parse_params(skip_ows(rest), acc, seen)

  defp parse_params(input, acc, seen) do
    with {:ok, raw_name, rest} <- parse_token(input),
         name = String.downcase(raw_name),
         false <- MapSet.member?(seen, name),
         <<?=, rest::binary>> <- skip_ows(rest),
         {:ok, value, rest} <- parse_value(skip_ows(rest)) do
      parse_after_param(skip_ows(rest), [{name, value} | acc], MapSet.put(seen, name))
    else
      _other -> :error
    end
  end

  defp parse_after_param(<<>>, acc, _seen), do: {:ok, Enum.reverse(acc)}

  defp parse_after_param(<<?,, rest::binary>>, acc, seen),
    do: parse_params(skip_ows(rest), acc, seen)

  defp parse_after_param(_other, _acc, _seen), do: :error

  defp parse_value(<<?", rest::binary>>), do: parse_quoted_string(rest, [])
  defp parse_value(input), do: parse_token(input)

  defp parse_token(<<byte, rest::binary>>) when is_tchar(byte),
    do: do_parse_token(rest, [byte])

  defp parse_token(_other), do: :error

  defp do_parse_token(<<byte, rest::binary>>, acc) when is_tchar(byte),
    do: do_parse_token(rest, [byte | acc])

  defp do_parse_token(rest, acc),
    do: {:ok, :erlang.list_to_binary(Enum.reverse(acc)), rest}

  defp parse_quoted_string(<<?", rest::binary>>, acc),
    do: {:ok, :erlang.list_to_binary(Enum.reverse(acc)), rest}

  defp parse_quoted_string(<<?\\, char, rest::binary>>, acc) when is_quoted_pair_char(char),
    do: parse_quoted_string(rest, [char | acc])

  defp parse_quoted_string(<<byte, rest::binary>>, acc) when is_qdtext(byte),
    do: parse_quoted_string(rest, [byte | acc])

  defp parse_quoted_string(_other, _acc), do: :error

  defp skip_sp(<<?\s, rest::binary>>), do: skip_sp(rest)
  defp skip_sp(rest), do: rest

  defp skip_ows(<<byte, rest::binary>>) when is_ows(byte), do: skip_ows(rest)
  defp skip_ows(rest), do: rest
end
