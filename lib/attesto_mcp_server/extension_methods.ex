defmodule AttestoMCP.Server.ExtensionMethods do
  @moduledoc false

  alias AttestoMCP.Server.{RequestMeta, ScopeMap}

  @max_method_bytes 128
  @name_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*(?:\/[A-Za-z0-9][A-Za-z0-9._-]*)+\z/
  # Prefixes MCP and its official extensions define. A host method under one of
  # them could change meaning when this server implements that method.
  @reserved_prefixes ~w(
    client completion elicitation events initialize logging notifications ping prompts
    resources roots rpc sampling server skills subscriptions tasks tools
  )

  @doc false
  def valid_name?(name)
      when is_binary(name) and byte_size(name) in 1..@max_method_bytes do
    Regex.match?(@name_pattern, name) and not ScopeMap.supported_method?(name) and
      (name |> String.split("/", parts: 2) |> hd() |> String.downcase()) not in @reserved_prefixes
  end

  def valid_name?(_name), do: false

  @doc false
  def valid_extension?("io.modelcontextprotocol/" <> _rest), do: false

  def valid_extension?(id) when is_binary(id),
    do: RequestMeta.valid_key?(id) and String.contains?(id, "/") and String.trim(id) == id

  def valid_extension?(_id), do: false
end
