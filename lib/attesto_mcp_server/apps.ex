defmodule AttestoMCP.Server.Apps do
  @moduledoc false

  alias AttestoMCP.Server.{HostCallback, Registry}

  @extension "io.modelcontextprotocol/ui"
  @mime_type "text/html;profile=mcp-app"
  @visibilities ["model", "app"]
  @app_keys %{
    "uri" => :uri,
    "html" => :html,
    "name" => :name,
    "description" => :description,
    "visibility" => :visibility,
    "csp" => :csp,
    "permissions" => :permissions,
    "domain" => :domain,
    "prefers_border" => :prefers_border,
    "prefersBorder" => :prefers_border
  }
  @csp_keys %{
    "connect_domains" => "connectDomains",
    "connectDomains" => "connectDomains",
    "resource_domains" => "resourceDomains",
    "resourceDomains" => "resourceDomains",
    "frame_domains" => "frameDomains",
    "frameDomains" => "frameDomains",
    "base_uri_domains" => "baseUriDomains",
    "baseUriDomains" => "baseUriDomains"
  }
  @permission_keys %{
    "camera" => "camera",
    "microphone" => "microphone",
    "geolocation" => "geolocation",
    "clipboard_write" => "clipboardWrite",
    "clipboardWrite" => "clipboardWrite"
  }

  @spec extension() :: String.t()
  def extension, do: @extension

  @spec mime_type() :: String.t()
  def mime_type, do: @mime_type

  @spec registrations(String.t(), map() | keyword(), map() | keyword()) ::
          {:ok, [Registry.registration()]} | {:error, term()}
  def registrations(tool_name, tool_definition, app_definition)
      when is_binary(tool_name) do
    with {:ok, tool_definition} <- definition_map(tool_definition),
         {:ok, app} <- canonical_app(app_definition),
         :ok <- validate_app(app),
         {:ok, tool_definition} <- put_tool_ui(tool_definition, linked_ui(app)),
         resource_definition <- resource_definition(tool_name, tool_definition, app) do
      {:ok,
       [
         {:tool, tool_name, tool_definition},
         {:resource, app.uri, resource_definition}
       ]}
    end
  end

  def registrations(_tool_name, _tool_definition, _app_definition),
    do: {:error, :invalid_app}

  @spec registrations!(String.t(), map() | keyword(), map() | keyword()) ::
          [Registry.registration()]
  def registrations!(tool_name, tool_definition, app_definition) do
    case registrations(tool_name, tool_definition, app_definition) do
      {:ok, registrations} ->
        registrations

      {:error, {:invalid_app_csp, field}} ->
        raise ArgumentError,
              "invalid MCP App CSP entry in #{field}: expected an https or wss origin with optional port and optional leading *. wildcard label"

      {:error, {:callback_order_unconfirmed, :html}} ->
        raise ArgumentError,
              "MCP App HTML callbacks with extra arguments require " <>
                "`config :attesto_mcp_server, host_callback_order: :call_args_first`"

      {:error, reason} ->
        raise ArgumentError, "invalid MCP App registration: #{inspect(reason)}"
    end
  end

  @spec app_only!({:tool, String.t(), map() | keyword()}) :: {:tool, String.t(), map()}
  def app_only!({:tool, name, definition}) when is_binary(name) and name != "" do
    with {:ok, tool} <- definition_map(definition),
         :ok <- validate_standalone_keys(definition, tool),
         {:ok, tool} <- put_tool_ui(tool, %{"visibility" => ["app"]}) do
      {:tool, name, tool}
    else
      {:error, reason} ->
        raise ArgumentError, "invalid app-only tool registration: #{inspect(reason)}"
    end
  end

  def app_only!(_registration),
    do: raise(ArgumentError, "expected a {:tool, name, definition} registration")

  @spec catalog?([map()]) :: boolean()
  def catalog?(tools) when is_list(tools), do: Enum.any?(tools, &(not is_nil(tool_ui(&1))))

  @spec present_tools([map()], map()) :: [map()]
  def present_tools(tools, context) when is_list(tools) and is_map(context) do
    supported? = supported?(context)

    Enum.flat_map(tools, fn tool ->
      case tool_ui(tool) do
        nil ->
          [tool]

        ui ->
          visibility = visibility(ui)

          cond do
            visibility == [] -> []
            supported? -> [tool]
            "model" in visibility -> [strip_ui(tool)]
            true -> []
          end
      end
    end)
  end

  @spec callable?(map(), map()) :: boolean()
  def callable?(tool, context) when is_map(tool) and is_map(context) do
    case tool_ui(tool) do
      nil ->
        true

      ui ->
        visibility = visibility(ui)
        visibility != [] and ("model" in visibility or supported?(context))
    end
  end

  @spec list_visible?(map(), map()) :: boolean()
  def list_visible?(tool, context), do: callable?(tool, context)

  @spec supported?(map()) :: boolean()
  def supported?(%{client_capabilities: %{"extensions" => extensions}})
      when is_map(extensions) do
    case Map.get(extensions, @extension) do
      %{"mimeTypes" => mime_types} when is_list(mime_types) -> @mime_type in mime_types
      %{mimeTypes: mime_types} when is_list(mime_types) -> @mime_type in mime_types
      _ -> false
    end
  end

  def supported?(_context), do: false

  defp definition_map(value) when is_map(value), do: {:ok, value}

  defp definition_map(value) when is_list(value) do
    if Keyword.keyword?(value), do: {:ok, Map.new(value)}, else: {:error, :invalid_definition}
  end

  defp definition_map(_value), do: {:error, :invalid_definition}

  defp canonical_app(value) do
    with {:ok, entries} <- entries(value) do
      Enum.reduce_while(entries, {:ok, %{}}, fn {key, item}, {:ok, acc} ->
        canonical = Map.get(@app_keys, to_string(key))

        cond do
          is_nil(canonical) -> {:halt, {:error, {:unsupported_app_field, key}}}
          Map.has_key?(acc, canonical) -> {:halt, {:error, {:duplicate_app_field, canonical}}}
          true -> {:cont, {:ok, Map.put(acc, canonical, item)}}
        end
      end)
    end
  end

  defp entries(value) when is_map(value), do: {:ok, Map.to_list(value)}

  defp entries(value) when is_list(value) do
    if Keyword.keyword?(value), do: {:ok, value}, else: {:error, :invalid_app}
  end

  defp entries(_value), do: {:error, :invalid_app}

  defp validate_app(app) do
    with :ok <- validate_uri(app[:uri]),
         :ok <- validate_html_source(app[:html]),
         :ok <- validate_optional_text(app[:name]),
         :ok <- validate_optional_text(app[:description]),
         :ok <- validate_visibility(app[:visibility]),
         {:ok, _csp} <- normalize_csp(app[:csp]),
         {:ok, _permissions} <- normalize_permissions(app[:permissions]),
         :ok <- validate_optional_text(app[:domain]),
         :ok <- validate_optional_boolean(app[:prefers_border]) do
      :ok
    end
  end

  defp validate_uri("ui://" <> rest = uri) when rest != "" do
    if String.valid?(uri) and not String.contains?(uri, ["\u0000", "\r", "\n", "#"]),
      do: :ok,
      else: {:error, :invalid_app_uri}
  end

  defp validate_uri(_uri), do: {:error, :invalid_app_uri}

  defp validate_html_source(fun) when is_function(fun, 0), do: :ok

  defp validate_html_source({module, function}),
    do: validate_html_source({module, function, []})

  # Check for a proper argument list before HostCallback counts the arguments.
  defp validate_html_source({module, function, args} = callback)
       when is_atom(module) and is_atom(function) and length(args) >= 0 do
    cond do
      not HostCallback.order_confirmed?(callback) ->
        {:error, {:callback_order_unconfirmed, :html}}

      HostCallback.valid?(callback, 0) ->
        :ok

      true ->
        {:error, :invalid_app_html}
    end
  end

  defp validate_html_source(html), do: validate_html(html)

  @spec validate_html(term()) :: :ok | {:error, :invalid_app_html}
  def validate_html(html) when is_binary(html) and byte_size(html) > 0 do
    if String.valid?(html) and Regex.match?(~r/<html(?:\s|>)/iu, html),
      do: :ok,
      else: {:error, :invalid_app_html}
  end

  def validate_html(_html), do: {:error, :invalid_app_html}

  defp validate_optional_text(nil), do: :ok

  defp validate_optional_text(value) when is_binary(value) and value != "" do
    if String.valid?(value) and not String.contains?(value, ["\u0000", "\r", "\n"]),
      do: :ok,
      else: {:error, :invalid_app_text}
  end

  defp validate_optional_text(_value), do: {:error, :invalid_app_text}

  defp validate_visibility(nil), do: :ok

  defp validate_visibility(value) when is_list(value) and value != [] do
    if Enum.uniq(value) == value and Enum.all?(value, &(&1 in @visibilities)),
      do: :ok,
      else: {:error, :invalid_app_visibility}
  end

  defp validate_visibility(_value), do: {:error, :invalid_app_visibility}

  defp normalize_csp(nil), do: {:ok, nil}

  defp normalize_csp(value) when is_map(value) or is_list(value) do
    with {:ok, entries} <- entries(value) do
      Enum.reduce_while(entries, {:ok, %{}}, fn {key, domains}, {:ok, acc} ->
        canonical = Map.get(@csp_keys, to_string(key))

        cond do
          is_nil(canonical) ->
            {:halt, {:error, :invalid_app_csp}}

          Map.has_key?(acc, canonical) ->
            {:halt, {:error, {:invalid_app_csp, canonical}}}

          valid_domains?(domains) ->
            {:cont, {:ok, Map.put(acc, canonical, domains)}}

          true ->
            {:halt, {:error, {:invalid_app_csp, canonical}}}
        end
      end)
    end
  end

  defp normalize_csp(_value), do: {:error, :invalid_app_csp}

  defp valid_domains?(domains) when is_list(domains) do
    Enum.uniq(domains) == domains and Enum.all?(domains, &valid_csp_origin?/1)
  end

  defp valid_domains?(_domains), do: false

  defp valid_csp_origin?(domain) when is_binary(domain) and byte_size(domain) > 0 do
    if String.valid?(domain) do
      case strip_csp_scheme(domain) do
        {:ok, authority} when authority != "" -> valid_csp_authority?(authority)
        _ -> false
      end
    else
      false
    end
  end

  defp valid_csp_origin?(_domain), do: false

  defp strip_csp_scheme("https://" <> authority), do: {:ok, authority}
  defp strip_csp_scheme("wss://" <> authority), do: {:ok, authority}
  defp strip_csp_scheme(_other), do: :error

  defp valid_csp_authority?("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [addr, ""] -> valid_ipv6_host?(addr)
      [addr, ":" <> port] -> valid_ipv6_host?(addr) and valid_csp_port?(port)
      _ -> false
    end
  end

  defp valid_csp_authority?(authority) do
    case String.split(authority, ":") do
      [host] -> valid_csp_host?(host)
      [host, port] -> valid_csp_host?(host) and valid_csp_port?(port)
      _ -> false
    end
  end

  defp valid_ipv6_host?(addr) when is_binary(addr) and byte_size(addr) in 2..45 do
    not String.contains?(addr, ["%", "*", "\u0000"]) and
      match?({:ok, _}, :inet.parse_ipv6strict_address(String.to_charlist(addr)))
  end

  defp valid_ipv6_host?(_addr), do: false

  defp valid_csp_host?("*." <> base) do
    valid_dns_hostname?(base, 2) and not all_digits_tld?(base)
  end

  defp valid_csp_host?(host) when is_binary(host) and byte_size(host) in 1..253 do
    if all_digits_or_dots?(host) do
      match?({:ok, _}, :inet.parse_ipv4strict_address(String.to_charlist(host)))
    else
      valid_dns_hostname?(host, 1)
    end
  end

  defp valid_csp_host?(_host), do: false

  defp valid_dns_hostname?(host, min_labels)
       when is_binary(host) and byte_size(host) in 1..253 do
    labels = String.split(host, ".", trim: false)
    length(labels) >= min_labels and Enum.all?(labels, &valid_dns_label?/1)
  end

  defp valid_dns_hostname?(_host, _min_labels), do: false

  defp valid_dns_label?(label) when is_binary(label) and byte_size(label) in 1..63 do
    first = :binary.first(label)
    last = :binary.last(label)

    ascii_alnum?(first) and ascii_alnum?(last) and dns_label_bytes?(label)
  end

  defp valid_dns_label?(_label), do: false

  defp dns_label_bytes?(<<>>), do: true

  defp dns_label_bytes?(<<byte, rest::binary>>)
       when byte in ?A..?Z or byte in ?a..?z or byte in ?0..?9 or byte == ?-,
       do: dns_label_bytes?(rest)

  defp dns_label_bytes?(_rest), do: false

  defp ascii_alnum?(byte)
       when byte in ?A..?Z or byte in ?a..?z or byte in ?0..?9,
       do: true

  defp ascii_alnum?(_byte), do: false

  defp all_digits_or_dots?(<<>>), do: true

  defp all_digits_or_dots?(<<byte, rest::binary>>)
       when byte in ?0..?9 or byte == ?.,
       do: all_digits_or_dots?(rest)

  defp all_digits_or_dots?(_rest), do: false

  defp all_digits_tld?(host) do
    host
    |> String.split(".", trim: false)
    |> List.last()
    |> all_digits?()
  end

  defp all_digits?(<<>>), do: true
  defp all_digits?(<<byte, rest::binary>>) when byte in ?0..?9, do: all_digits?(rest)
  defp all_digits?(_rest), do: false

  defp valid_csp_port?(<<first, _::binary>> = port)
       when first in ?1..?9 and byte_size(port) in 1..5 do
    all_digits?(port) and String.to_integer(port) in 1..65_535
  end

  defp valid_csp_port?(_port), do: false

  defp normalize_permissions(nil), do: {:ok, nil}

  defp normalize_permissions(value) when is_map(value) or is_list(value) do
    with {:ok, entries} <- entries(value) do
      Enum.reduce_while(entries, {:ok, %{}}, fn {key, setting}, {:ok, acc} ->
        canonical = Map.get(@permission_keys, to_string(key))

        cond do
          is_nil(canonical) or setting != %{} ->
            {:halt, {:error, :invalid_app_permissions}}

          Map.has_key?(acc, canonical) ->
            {:halt, {:error, :invalid_app_permissions}}

          true ->
            {:cont, {:ok, Map.put(acc, canonical, %{})}}
        end
      end)
    end
  end

  defp normalize_permissions(_value), do: {:error, :invalid_app_permissions}

  defp validate_optional_boolean(nil), do: :ok
  defp validate_optional_boolean(value) when is_boolean(value), do: :ok
  defp validate_optional_boolean(_value), do: {:error, :invalid_app_prefers_border}

  defp linked_ui(app) do
    %{"resourceUri" => app.uri, "visibility" => app[:visibility] || @visibilities}
  end

  # A standalone registration would ordinarily go straight to the registry.
  # Don't silently collapse repeated keyword fields or allow a legacy atom
  # key that the registry would serialize as a resource link.
  defp validate_standalone_keys(original, tool) do
    cond do
      is_list(original) and length(original) != map_size(tool) -> {:error, :duplicate_tool_field}
      match?(%{"ui/resourceUri": _}, tool_meta(tool)) -> {:error, :duplicate_tool_ui}
      true -> :ok
    end
  end

  defp tool_meta(tool), do: Map.get(tool, :_meta, Map.get(tool, "_meta", %{}))

  defp put_tool_ui(tool_definition, ui) do
    conflicting_meta? =
      Map.has_key?(tool_definition, :_meta) and Map.has_key?(tool_definition, "_meta")

    meta = tool_meta(tool_definition)

    cond do
      conflicting_meta? ->
        {:error, :conflicting_tool_meta}

      not is_map(meta) ->
        {:error, :invalid_tool_meta}

      Map.has_key?(meta, "ui") or Map.has_key?(meta, :ui) or
          Map.has_key?(meta, "ui/resourceUri") ->
        {:error, :duplicate_tool_ui}

      true ->
        tool_definition =
          tool_definition
          |> Map.delete("_meta")
          |> Map.put(:_meta, Map.put(meta, "ui", ui))

        {:ok, tool_definition}
    end
  end

  defp resource_definition(tool_name, tool_definition, app) do
    {:ok, csp} = normalize_csp(app[:csp])
    {:ok, permissions} = normalize_permissions(app[:permissions])

    ui_meta =
      %{}
      |> maybe_put("csp", csp)
      |> maybe_put("permissions", permissions)
      |> maybe_put("domain", app[:domain])
      |> maybe_put("prefersBorder", app[:prefers_border])

    meta = if ui_meta != %{}, do: %{"ui" => ui_meta}
    content = maybe_put(%{"uri" => app.uri, "mimeType" => @mime_type}, "_meta", meta)

    description =
      app[:description] || Map.get(tool_definition, :description) ||
        Map.get(tool_definition, "description") || "MCP App for #{tool_name}"

    %{
      name: app[:name] || tool_name,
      description: description,
      mime_type: @mime_type,
      _meta: meta || %{},
      required_scopes:
        definition_value(tool_definition, :required_scopes, ["required_scopes", "requiredScopes"]) ||
          [],
      alternative_scope_sets:
        definition_value(tool_definition, :alternative_scope_sets, [
          "alternative_scope_sets",
          "alternativeScopeSets"
        ]) || [],
      authorize: definition_value(tool_definition, :authorize, ["authorize"]),
      cache: definition_value(tool_definition, :cache, ["cache"]),
      handler: resource_handler(app.html, content)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp resource_handler(html, content) when is_binary(html) do
    content = Map.put(content, "text", html)
    fn _input, _context -> {:ok, content} end
  end

  defp resource_handler(callback, content) do
    fn _input, _context ->
      case HostCallback.invoke(callback, []) do
        {:error, _reason} = error -> error
        {:ok, html} -> html_content(content, html)
        html -> html_content(content, html)
      end
    end
  end

  defp html_content(content, html) do
    with :ok <- validate_html(html), do: {:ok, Map.put(content, "text", html)}
  end

  defp definition_value(definition, atom_key, string_keys) do
    case Map.fetch(definition, atom_key) do
      {:ok, value} -> value
      :error -> Enum.find_value(string_keys, &Map.get(definition, &1))
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp tool_ui(tool) when is_map(tool) do
    meta = Map.get(tool, "_meta", Map.get(tool, :_meta))

    case meta do
      meta when is_map(meta) ->
        case Map.get(meta, "ui", Map.get(meta, :ui)) do
          ui when is_map(ui) ->
            if ui_metadata?(ui), do: ui

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp ui_metadata?(ui) do
    Map.has_key?(ui, "resourceUri") or Map.has_key?(ui, :resourceUri) or
      Map.has_key?(ui, "visibility") or Map.has_key?(ui, :visibility)
  end

  defp visibility(ui) do
    case fetch_ui_value(ui, "visibility", :visibility) do
      :error ->
        @visibilities

      {:ok, values}
      when is_list(values) and values != [] ->
        if Enum.uniq(values) == values and Enum.all?(values, &is_binary/1),
          do: Enum.filter(values, &(&1 in @visibilities)),
          else: []

      {:ok, _malformed} ->
        []
    end
  end

  defp fetch_ui_value(ui, string_key, atom_key) do
    case Map.fetch(ui, string_key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(ui, atom_key)
    end
  end

  defp strip_ui(tool) do
    meta = Map.get(tool, "_meta", Map.get(tool, :_meta, %{}))

    meta =
      meta
      |> Map.delete("ui")
      |> Map.delete(:ui)
      |> Map.delete("ui/resourceUri")

    tool = Map.delete(Map.delete(tool, "_meta"), :_meta)
    if meta == %{}, do: tool, else: Map.put(tool, "_meta", meta)
  end
end
