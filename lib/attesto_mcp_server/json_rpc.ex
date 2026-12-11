defmodule AttestoMCP.Server.JSONRPC do
  @moduledoc "Strict JSON-RPC 2.0 decoding and encoding for MCP wire messages."

  alias AttestoMCP.Server.{Error, Schema}

  @type id :: String.t() | integer()
  @type json_value :: nil | boolean() | number() | String.t() | [json_value()] | json_object()
  @type json_object :: %{optional(String.t()) => json_value()}
  @type extensions :: json_object()
  @type request :: %{
          required(:kind) => :request,
          required(:id) => id(),
          required(:method) => String.t(),
          required(:params) => map(),
          optional(:extensions) => extensions()
        }
  @type notification :: %{
          required(:kind) => :notification,
          required(:method) => String.t(),
          required(:params) => map(),
          optional(:extensions) => extensions()
        }
  @type response :: %{
          required(:kind) => :response,
          required(:id) => id(),
          required(:result) => json_value(),
          required(:error) => map() | nil,
          optional(:extensions) => extensions()
        }

  @spec decode(binary() | json_value(), keyword()) ::
          {:ok, request() | notification() | response()} | {:error, Error.t()}
  def decode(payload, opts \\ [])

  def decode(payload, opts) when is_binary(payload) do
    max = configured_decode_max_bytes(Keyword.get(opts, :max_bytes, 1_000_000))
    max_depth = Keyword.get(opts, :max_depth, 64)

    cond do
      byte_size(payload) > max ->
        {:error, Error.parse(%{"reason" => "message_too_large"})}

      not String.valid?(payload) ->
        {:error, Error.parse(%{"reason" => "invalid_utf8"})}

      true ->
        case decode_strict_json(payload, max_depth) do
          {:ok, value} ->
            validate(value)

          {:error, :message_too_deep} ->
            {:error, Error.parse(%{"reason" => "message_too_deep"})}

          {:error, :invalid_json} ->
            {:error, Error.parse()}
        end
    end
  end

  def decode(payload, opts) when is_map(payload) or is_list(payload) do
    max = configured_decode_max_bytes(Keyword.get(opts, :max_bytes, 1_000_000))
    max_depth = Keyword.get(opts, :max_depth, 64)

    if within_depth?(payload, 0, max_depth) do
      case Jason.encode(payload) do
        {:ok, encoded} when byte_size(encoded) <= max -> validate(payload)
        {:ok, _encoded} -> {:error, Error.parse(%{"reason" => "message_too_large"})}
        {:error, _reason} -> {:error, Error.parse()}
      end
    else
      {:error, Error.parse(%{"reason" => "message_too_deep"})}
    end
  end

  def decode(_, _), do: {:error, Error.parse()}

  @doc "Recovers a valid JSON-RPC ID from an otherwise invalid JSON object."
  @spec recover_id(binary() | json_value(), keyword()) :: id() | nil
  def recover_id(payload, opts \\ [])

  def recover_id(payload, opts) when is_binary(payload) do
    max_bytes = configured_decode_max_bytes(Keyword.get(opts, :max_bytes, 1_000_000))
    max_depth = Keyword.get(opts, :max_depth, 64)

    with true <- byte_size(payload) <= max_bytes,
         true <- String.valid?(payload),
         {:ok, %{"id" => id}} <- decode_strict_json(payload, max_depth),
         true <- valid_recoverable_id?(id) do
      id
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def recover_id(%{"id" => id} = payload, opts) do
    max_bytes = configured_decode_max_bytes(Keyword.get(opts, :max_bytes, 1_000_000))

    with {:ok, encoded} <- Jason.encode(payload),
         true <- byte_size(encoded) <= max_bytes,
         true <- valid_recoverable_id?(id) do
      id
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def recover_id(_, _opts), do: nil

  defp valid_recoverable_id?(id) when is_integer(id), do: true

  defp valid_recoverable_id?(id) when is_binary(id),
    do: byte_size(id) in 1..256 and String.valid?(id)

  defp valid_recoverable_id?(_), do: false

  defp configured_decode_max_bytes(value) when is_integer(value) and value >= 0, do: value
  defp configured_decode_max_bytes(_value), do: 0

  @spec encode(map(), keyword()) :: binary()
  def encode(message, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, Schema.default_instance_bytes())

    if valid_budget?(max_bytes) and json_value?(message, max_bytes) do
      encoded = Jason.encode!(message)

      if byte_size(encoded) <= max_bytes,
        do: encoded,
        else: fallback_error(message, max_bytes)
    else
      fallback_error(message, max_bytes)
    end
  rescue
    _ -> fallback_error()
  end

  defp json_value?(value, max_bytes), do: Schema.json_value(value, max_bytes: max_bytes) == :ok

  defp valid_budget?(value),
    do:
      is_integer(value) and value >= Schema.min_allowed_instance_bytes() and
        value <= Schema.max_allowed_instance_bytes()

  defp fallback_error(message \\ nil, max_bytes \\ nil) do
    id = if is_map(message), do: Map.get(message, "id"), else: nil

    with_id = %{
      "jsonrpc" => "2.0",
      "id" => if(is_binary(id) or is_integer(id), do: id, else: nil),
      "error" => %{"code" => -32603, "message" => "Internal error"}
    }

    encoded = Jason.encode!(with_id)

    if is_integer(max_bytes) and byte_size(encoded) > max_bytes do
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => nil,
        "error" => %{"code" => -32603, "message" => "Internal error"}
      })
    else
      encoded
    end
  end

  defp validate(value) when is_list(value),
    do: {:error, Error.invalid_request(%{"reason" => "batch_not_supported"})}

  defp validate(value) when not is_map(value), do: {:error, Error.invalid_request()}

  defp validate(%{"jsonrpc" => "2.0", "method" => method} = map) when is_binary(method) do
    with :ok <- validate_method(method),
         :ok <- reject_response_fields(map),
         :ok <- validate_id(Map.get(map, "id", :missing)),
         :ok <- validate_params(Map.get(map, "params", %{})) do
      if Map.has_key?(map, "id") do
        {:ok,
         with_extensions(
           %{
             kind: :request,
             id: canonical_id(Map.fetch!(map, "id")),
             method: method,
             params: Map.get(map, "params", %{})
           },
           map,
           ["jsonrpc", "id", "method", "params"]
         )}
      else
        {:ok,
         with_extensions(
           %{kind: :notification, method: method, params: Map.get(map, "params", %{})},
           map,
           ["jsonrpc", "method", "params"]
         )}
      end
    end
  end

  defp validate(%{"jsonrpc" => "2.0", "id" => id} = map) do
    with :ok <- validate_id(id),
         :ok <- reject_request_fields(map),
         {:ok, result} <- response_result(map) do
      {:ok,
       with_extensions(
         %{
           kind: :response,
           id: canonical_id(id),
           result: result,
           error: Map.get(map, "error")
         },
         map,
         ["jsonrpc", "id", "result", "error"]
       )}
    end
  end

  defp validate(_), do: {:error, Error.invalid_request()}

  defp response_result(%{"result" => result} = map) when not is_map_key(map, "error"),
    do: {:ok, result}

  defp response_result(%{"error" => error} = map)
       when is_map(error) and not is_map_key(map, "result") do
    if valid_error_object?(error), do: {:ok, nil}, else: {:error, Error.invalid_request()}
  end

  defp response_result(_), do: {:error, Error.invalid_request()}

  defp validate_id(id) when is_binary(id) and byte_size(id) in 1..256 do
    if String.valid?(id),
      do: :ok,
      else: {:error, Error.invalid_request(%{"reason" => "invalid_id"})}
  end

  defp validate_id(id) when is_integer(id), do: :ok
  defp validate_id(:missing), do: :ok

  defp validate_id(_),
    do: {:error, Error.invalid_request(%{"reason" => "id_must_be_string_or_integer"})}

  defp canonical_id(id) when is_binary(id), do: :binary.copy(id)
  defp canonical_id(id), do: id

  defp validate_method(method) when byte_size(method) in 1..256 do
    if String.valid?(method) and not String.contains?(method, ["\u0000", "\r", "\n"]),
      do: :ok,
      else: {:error, Error.invalid_request(%{"reason" => "invalid_method"})}
  end

  defp validate_method(_), do: {:error, Error.invalid_request(%{"reason" => "invalid_method"})}

  defp reject_response_fields(map) do
    if Map.has_key?(map, "result") or Map.has_key?(map, "error"),
      do: {:error, Error.invalid_request(%{"reason" => "request_has_response_fields"})},
      else: :ok
  end

  defp reject_request_fields(map) do
    if Map.has_key?(map, "method"),
      do: {:error, Error.invalid_request(%{"reason" => "response_has_method"})},
      else: :ok
  end

  defp valid_error_object?(%{"code" => code, "message" => message})
       when is_integer(code) and is_binary(message) and byte_size(message) <= 256,
       do: true

  defp valid_error_object?(_), do: false

  defp validate_params(params) when is_map(params), do: :ok

  defp validate_params(_),
    do: {:error, Error.invalid_request(%{"reason" => "params_must_be_object"})}

  defp with_extensions(message, map, known_keys) do
    case Map.drop(map, known_keys) do
      extensions when map_size(extensions) == 0 -> message
      extensions -> Map.put(message, :extensions, extensions)
    end
  end

  @spec response(term(), term()) :: map()
  def response(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  def error_response(id, %Error{} = error), do: Error.json(error, id)

  # Single-pass strict JSON decode (RFC 8259 §4): rejects duplicate object
  # member names at any nesting depth and enforces the container depth bound
  # during decoding so the envelope and params cannot be interpreted differently
  # by an upstream parser.
  defp decode_strict_json(payload, max_depth)
       when is_binary(payload) and is_integer(max_depth) and max_depth >= 0 do
    container_limit = max_depth + 1

    decoders = [
      array_start: &json_container_start(:array, &1, container_limit),
      array_push: &json_array_push/2,
      array_finish: &json_array_finish/2,
      object_start: &json_container_start(:object, &1, container_limit),
      object_push: &json_object_push/3,
      object_finish: &json_object_finish/2
    ]

    case JSON.decode(payload, nil, decoders) do
      {value, nil, ""} ->
        if within_depth?(value, 0, max_depth),
          do: {:ok, value},
          else: {:error, :message_too_deep}

      _other ->
        {:error, :invalid_json}
    end
  rescue
    _error -> {:error, :invalid_json}
  catch
    :throw, :message_too_deep -> {:error, :message_too_deep}
    _kind, _reason -> {:error, :invalid_json}
  end

  defp decode_strict_json(_payload, _max_depth), do: {:error, :message_too_deep}

  defp json_container_start(kind, old_acc, container_limit) do
    depth = json_container_depth(old_acc) + 1

    if depth > container_limit do
      throw(:message_too_deep)
    end

    value = if kind == :object, do: %{}, else: []
    {:json_rpc_container, depth, kind, value}
  end

  defp json_container_depth(nil), do: 0
  defp json_container_depth({:json_rpc_container, depth, _kind, _value}), do: depth
  defp json_container_depth(_other), do: throw(:invalid_json)

  defp json_array_push(value, {:json_rpc_container, depth, :array, values}) do
    {:json_rpc_container, depth, :array, [value | values]}
  end

  defp json_array_finish({:json_rpc_container, _depth, :array, values}, old_acc) do
    {Enum.reverse(values), old_acc}
  end

  defp json_object_push(key, value, {:json_rpc_container, depth, :object, object}) do
    if Map.has_key?(object, key) do
      throw(:duplicate_member)
    end

    {:json_rpc_container, depth, :object, Map.put(object, key, value)}
  end

  defp json_object_finish({:json_rpc_container, _depth, :object, object}, old_acc) do
    {object, old_acc}
  end

  defp within_depth?(_value, depth, max_depth) when depth > max_depth, do: false

  defp within_depth?(value, depth, max_depth) when is_map(value) do
    Enum.all?(value, fn {_key, child} -> within_depth?(child, depth + 1, max_depth) end)
  end

  defp within_depth?(value, depth, max_depth) when is_list(value),
    do: Enum.all?(value, &within_depth?(&1, depth + 1, max_depth))

  defp within_depth?(_value, _depth, _max_depth), do: true
end
