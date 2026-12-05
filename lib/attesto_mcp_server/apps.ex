defmodule AttestoMCP.Server.Apps do
  @moduledoc false

  alias AttestoMCP.Server.Registry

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
         {:ok, tool_definition} <- put_tool_ui(tool_definition, app),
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
      {:ok, registrations} -> registrations
      {:error, reason} -> raise ArgumentError, "invalid MCP App registration: #{inspect(reason)}"
    end
  end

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
         :ok <- validate_html(app[:html]),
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

  defp validate_html(html) when is_binary(html) and byte_size(html) > 0 do
    if String.valid?(html) and Regex.match?(~r/<html(?:\s|>)/iu, html),
      do: :ok,
      else: {:error, :invalid_app_html}
  end

  defp validate_html(_html), do: {:error, :invalid_app_html}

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
            {:halt, {:error, :invalid_app_csp}}

          valid_domains?(domains) ->
            {:cont, {:ok, Map.put(acc, canonical, domains)}}

          true ->
            {:halt, {:error, :invalid_app_csp}}
        end
      end)
    end
  end

  defp normalize_csp(_value), do: {:error, :invalid_app_csp}

  defp valid_domains?(domains) when is_list(domains) do
    Enum.uniq(domains) == domains and
      Enum.all?(domains, fn domain ->
        is_binary(domain) and domain != "" and String.valid?(domain) and
          not String.contains?(domain, ["\u0000", "\r", "\n"])
      end)
  end

  defp valid_domains?(_domains), do: false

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

  defp put_tool_ui(tool_definition, app) do
    conflicting_meta? =
      Map.has_key?(tool_definition, :_meta) and Map.has_key?(tool_definition, "_meta")

    meta = Map.get(tool_definition, :_meta, Map.get(tool_definition, "_meta", %{}))

    cond do
      conflicting_meta? ->
        {:error, :conflicting_tool_meta}

      not is_map(meta) ->
        {:error, :invalid_tool_meta}

      Map.has_key?(meta, "ui") or Map.has_key?(meta, :ui) or
          Map.has_key?(meta, "ui/resourceUri") ->
        {:error, :duplicate_tool_ui}

      true ->
        ui = %{
          "resourceUri" => app.uri,
          "visibility" => app[:visibility] || @visibilities
        }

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

    content =
      %{
        "uri" => app.uri,
        "mimeType" => @mime_type,
        "text" => app.html
      }
      |> maybe_put("_meta", if(ui_meta == %{}, do: nil, else: %{"ui" => ui_meta}))

    description =
      app[:description] || Map.get(tool_definition, :description) ||
        Map.get(tool_definition, "description") || "MCP App for #{tool_name}"

    %{
      name: app[:name] || tool_name,
      description: description,
      mime_type: @mime_type,
      _meta: if(ui_meta == %{}, do: %{}, else: %{"ui" => ui_meta}),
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
      handler: fn _input, _context -> {:ok, content} end
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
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
