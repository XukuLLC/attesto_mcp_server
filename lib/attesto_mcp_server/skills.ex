defmodule AttestoMCP.Server.Skills do
  @moduledoc false

  alias AttestoMCP.Server.{Output, Registry}

  @extension "io.modelcontextprotocol/skills"
  @max_resources 512
  @max_total_bytes 16_777_216
  @digest_pattern ~r/\Asha256:[0-9a-f]{64}\z/
  @name_pattern ~r/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/
  @package_keys %{
    "frontmatter" => :frontmatter,
    "body" => :body,
    "files" => :files,
    "required_scopes" => :required_scopes,
    "requiredScopes" => :required_scopes,
    "alternative_scope_sets" => :alternative_scope_sets,
    "alternativeScopeSets" => :alternative_scope_sets,
    "authorize" => :authorize,
    "cache" => :cache,
    "_meta" => :_meta
  }

  @spec extension() :: String.t()
  def extension, do: @extension

  @spec registrations(String.t(), map() | keyword()) ::
          {:ok, [Registry.registration()]} | {:error, term()}
  def registrations(uri, package) when is_binary(uri) do
    with {:ok, package} <- canonical_package(package),
         {:ok, frontmatter} <- normalize_frontmatter(package[:frontmatter]),
         :ok <- validate_skill_uri(uri, frontmatter["name"]),
         {:ok, files} <- normalize_files(package[:files] || %{}),
         {:ok, skill_md} <- build_skill_markdown(frontmatter, package[:body] || ""),
         {:ok, resources} <- build_resources(uri, skill_md, files),
         :ok <- validate_resource_limits(resources),
         skill_definition <- skill_definition(uri, frontmatter, resources, package),
         registrations <- resource_registrations(resources, frontmatter, package) do
      {:ok, [{:skill, uri, skill_definition} | registrations]}
    end
  end

  def registrations(_uri, _package), do: {:error, :invalid_skill}

  @spec registrations!(String.t(), map() | keyword()) :: [Registry.registration()]
  def registrations!(uri, package) do
    case registrations(uri, package) do
      {:ok, registrations} ->
        registrations

      {:error, reason} ->
        raise ArgumentError, "invalid MCP Skill registration: #{inspect(reason)}"
    end
  end

  @spec validate_entry(map()) :: :ok | {:error, term()}
  def validate_entry(entry) when is_map(entry) do
    identity = entry[:identity]
    uri = entry[:uri]
    frontmatter = entry[:frontmatter]
    resources = entry[:resources]

    with true <- identity == uri,
         {:ok, frontmatter} <- normalize_frontmatter(frontmatter),
         :ok <- validate_skill_uri(uri, frontmatter["name"]),
         :ok <- validate_manifest(uri, resources) do
      :ok
    else
      false -> {:error, {:invalid_definition, :uri}}
      {:error, _reason} = error -> error
    end
  end

  def validate_entry(_entry), do: {:error, {:invalid_definition, :skill}}

  defp canonical_package(value) do
    with {:ok, entries} <- entries(value) do
      Enum.reduce_while(entries, {:ok, %{}}, fn {key, item}, {:ok, acc} ->
        canonical = Map.get(@package_keys, to_string(key))

        cond do
          is_nil(canonical) -> {:halt, {:error, {:unsupported_skill_field, key}}}
          Map.has_key?(acc, canonical) -> {:halt, {:error, {:duplicate_skill_field, canonical}}}
          true -> {:cont, {:ok, Map.put(acc, canonical, item)}}
        end
      end)
    end
  end

  defp entries(value) when is_map(value), do: {:ok, Map.to_list(value)}

  defp entries(value) when is_list(value) do
    if Keyword.keyword?(value), do: {:ok, value}, else: {:error, :invalid_skill}
  end

  defp entries(_value), do: {:error, :invalid_skill}

  defp normalize_frontmatter(frontmatter) when is_map(frontmatter) do
    with {:ok, frontmatter} <- json_map(frontmatter),
         :ok <- validate_frontmatter(frontmatter) do
      {:ok, frontmatter}
    end
  end

  defp normalize_frontmatter(_frontmatter), do: {:error, :invalid_skill_frontmatter}

  defp validate_frontmatter(frontmatter) do
    name = frontmatter["name"]
    description = frontmatter["description"]
    compatibility = frontmatter["compatibility"]
    metadata = frontmatter["metadata"]
    allowed_tools = frontmatter["allowed-tools"]
    license = frontmatter["license"]

    cond do
      not valid_name?(name) ->
        {:error, :invalid_skill_name}

      not valid_bounded_text?(description, 1_024) ->
        {:error, :invalid_skill_description}

      not is_nil(compatibility) and not valid_bounded_text?(compatibility, 500) ->
        {:error, :invalid_skill_compatibility}

      not is_nil(metadata) and not valid_metadata?(metadata) ->
        {:error, :invalid_skill_metadata}

      not is_nil(license) and not valid_unbounded_text?(license) ->
        {:error, :invalid_skill_license}

      not is_nil(allowed_tools) and not valid_unbounded_text?(allowed_tools) ->
        {:error, :invalid_skill_allowed_tools}

      true ->
        :ok
    end
  end

  defp valid_name?(name) when is_binary(name) do
    String.valid?(name) and Regex.match?(@name_pattern, name) and
      not String.contains?(name, "--")
  end

  defp valid_name?(_name), do: false

  defp valid_bounded_text?(value, max) when is_binary(value) do
    String.valid?(value) and String.length(value) in 1..max and String.trim(value) != ""
  end

  defp valid_bounded_text?(_value, _max), do: false

  defp valid_unbounded_text?(value) when is_binary(value),
    do: String.valid?(value) and value != ""

  defp valid_unbounded_text?(_value), do: false

  defp valid_metadata?(metadata) when is_map(metadata) do
    Enum.all?(metadata, fn {key, value} -> is_binary(key) and is_binary(value) end)
  end

  defp valid_metadata?(_metadata), do: false

  defp validate_skill_uri(uri, name) when is_binary(uri) and is_binary(name) do
    root = String.replace_suffix(uri, "/SKILL.md", "")

    cond do
      not String.ends_with?(uri, "/SKILL.md") ->
        {:error, :invalid_skill_uri}

      root == uri or not Output.safe_uri?(uri) ->
        {:error, :invalid_skill_uri}

      String.contains?(uri, ["?", "#", "\\"]) ->
        {:error, :invalid_skill_uri}

      root |> String.split("/", trim: true) |> List.last() != name ->
        {:error, :skill_name_uri_mismatch}

      true ->
        :ok
    end
  end

  defp validate_skill_uri(_uri, _name), do: {:error, :invalid_skill_uri}

  defp normalize_files(files) when is_map(files) do
    files
    |> Enum.reduce_while({:ok, []}, fn {path, content}, {:ok, acc} ->
      with {:ok, path} <- validate_path(path),
           {:ok, content, mime_type} <- normalize_file(path, content) do
        {:cont, {:ok, [%{path: path, content: content, mime_type: mime_type} | acc]}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, files} -> {:ok, Enum.sort_by(files, & &1.path)}
      error -> error
    end
  end

  defp normalize_files(_files), do: {:error, :invalid_skill_files}

  defp validate_path(path) when is_binary(path) do
    segments = String.split(path, "/", trim: false)

    if path != "" and path != "SKILL.md" and String.valid?(path) and
         not String.starts_with?(path, "/") and not String.contains?(path, ["\\", "?", "#"]) and
         Enum.all?(segments, &(&1 not in ["", ".", ".."])),
       do: {:ok, path},
       else: {:error, :invalid_skill_file_path}
  end

  defp validate_path(_path), do: {:error, :invalid_skill_file_path}

  defp normalize_file(path, content) when is_binary(content),
    do: {:ok, content, inferred_mime_type(path)}

  defp normalize_file(path, content) when is_map(content) or is_list(content) do
    with {:ok, entries} <- entries(content),
         content <- entry_value(entries, :content, "content"),
         mime_type <- entry_value(entries, :mime_type, "mimeType"),
         true <- is_binary(content),
         true <- is_nil(mime_type) or valid_mime_type?(mime_type) do
      {:ok, content, mime_type || inferred_mime_type(path)}
    else
      _ -> {:error, :invalid_skill_file}
    end
  end

  defp normalize_file(_path, _content), do: {:error, :invalid_skill_file}

  defp entry_value(entries, atom_key, string_key) do
    case Enum.find(entries, fn {key, _value} -> key in [atom_key, string_key] end) do
      {_key, value} -> value
      nil -> nil
    end
  end

  defp valid_mime_type?(value) when is_binary(value) do
    value != "" and String.valid?(value) and not String.contains?(value, ["\u0000", "\r", "\n"])
  end

  defp valid_mime_type?(_value), do: false

  defp inferred_mime_type(path) do
    case Path.extname(path) do
      ".md" -> "text/markdown"
      ".txt" -> "text/plain"
      ".json" -> "application/json"
      ".html" -> "text/html"
      ".css" -> "text/css"
      ".js" -> "text/javascript"
      _ -> "application/octet-stream"
    end
  end

  defp build_skill_markdown(frontmatter, body) when is_binary(body) do
    if String.valid?(body) do
      case Jason.encode(frontmatter) do
        {:ok, encoded} -> {:ok, "---\n" <> encoded <> "\n---\n" <> body}
        _ -> {:error, :invalid_skill_frontmatter}
      end
    else
      {:error, :invalid_skill_body}
    end
  end

  defp build_skill_markdown(_frontmatter, _body), do: {:error, :invalid_skill_body}

  defp build_resources(uri, skill_md, files) do
    root = String.replace_suffix(uri, "/SKILL.md", "")

    resources =
      [
        %{uri: uri, path: "SKILL.md", content: skill_md, mime_type: "text/markdown"}
        | Enum.map(files, fn file -> Map.put(file, :uri, root <> "/" <> file.path) end)
      ]

    {:ok, resources}
  end

  defp validate_resource_limits(resources) do
    total = Enum.reduce(resources, 0, &(byte_size(&1.content) + &2))

    if length(resources) <= @max_resources and total <= @max_total_bytes,
      do: :ok,
      else: {:error, :skill_resource_limit}
  end

  defp skill_definition(uri, frontmatter, resources, package) do
    manifest =
      Enum.map(resources, fn resource ->
        %{
          "uri" => resource.uri,
          "digest" => digest(resource.content),
          "size" => byte_size(resource.content)
        }
      end)

    %{
      uri: uri,
      name: frontmatter["name"],
      description: frontmatter["description"],
      frontmatter: frontmatter,
      resources: manifest,
      required_scopes: package[:required_scopes] || [],
      alternative_scope_sets: package[:alternative_scope_sets] || [],
      authorize: package[:authorize],
      cache: package[:cache],
      _meta: package[:_meta]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp resource_registrations(resources, frontmatter, package) do
    Enum.map(resources, fn resource ->
      content = resource_content(resource)

      definition =
        %{
          uri: resource.uri,
          name: if(resource.path == "SKILL.md", do: frontmatter["name"], else: resource.path),
          description: if(resource.path == "SKILL.md", do: frontmatter["description"], else: ""),
          mime_type: resource.mime_type,
          required_scopes: package[:required_scopes] || [],
          alternative_scope_sets: package[:alternative_scope_sets] || [],
          authorize: package[:authorize],
          cache: package[:cache],
          handler: fn _input, _context -> {:ok, content} end
        }
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()

      {:resource, resource.uri, definition}
    end)
  end

  defp resource_content(resource) do
    base = %{"uri" => resource.uri, "mimeType" => resource.mime_type}

    if String.valid?(resource.content) and String.starts_with?(resource.mime_type, "text/") do
      Map.put(base, "text", resource.content)
    else
      Map.put(base, "blob", Base.encode64(resource.content))
    end
  end

  defp digest(content),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp validate_manifest(_uri, "dynamic"), do: :ok

  defp validate_manifest(uri, resources) when is_list(resources) do
    with true <- length(resources) in 1..@max_resources,
         {:ok, total, uris} <- validate_manifest_resources(uri, resources, 0, %{}),
         true <- total <= @max_total_bytes,
         true <- Map.has_key?(uris, uri) do
      :ok
    else
      _ -> {:error, {:invalid_definition, :resources}}
    end
  end

  defp validate_manifest(_uri, _resources), do: {:error, {:invalid_definition, :resources}}

  defp validate_manifest_resources(_skill_uri, [], total, uris), do: {:ok, total, uris}

  defp validate_manifest_resources(skill_uri, [resource | rest], total, uris)
       when is_map(resource) do
    uri = resource["uri"] || resource[:uri]
    digest = resource["digest"] || resource[:digest]
    size = resource["size"] || resource[:size]

    if valid_manifest_uri?(skill_uri, uri) and is_binary(digest) and
         Regex.match?(@digest_pattern, digest) and is_integer(size) and size >= 0 and
         not Map.has_key?(uris, uri) do
      validate_manifest_resources(
        skill_uri,
        rest,
        total + size,
        Map.put(uris, uri, true)
      )
    else
      {:error, :invalid_manifest}
    end
  end

  defp validate_manifest_resources(_skill_uri, _resources, _total, _uris),
    do: {:error, :invalid_manifest}

  defp valid_manifest_uri?(skill_uri, uri) when is_binary(uri) do
    root = String.replace_suffix(skill_uri, "/SKILL.md", "")

    cond do
      uri == skill_uri ->
        true

      String.starts_with?(uri, root <> "/") and Output.safe_uri?(uri) and
          not String.contains?(uri, ["?", "#", "\\"]) ->
        relative = String.replace_prefix(uri, root <> "/", "")
        segments = String.split(relative, "/", trim: false)
        Enum.all?(segments, &(&1 not in ["", ".", ".."]))

      true ->
        false
    end
  end

  defp valid_manifest_uri?(_skill_uri, _uri), do: false

  defp json_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      if is_binary(key) or is_atom(key) do
        key = to_string(key)

        if Map.has_key?(acc, key) do
          {:halt, {:error, :invalid_skill_frontmatter}}
        else
          case json_value(value) do
            {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
            _error -> {:halt, {:error, :invalid_skill_frontmatter}}
          end
        end
      else
        {:halt, {:error, :invalid_skill_frontmatter}}
      end
    end)
  end

  defp json_value(value) when is_map(value), do: json_map(value)

  defp json_value(value) when is_list(value) do
    Enum.reduce_while(value, {:ok, []}, fn item, {:ok, acc} ->
      case json_value(item) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        _error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp json_value(value)
       when is_binary(value) or is_boolean(value) or is_nil(value) or is_integer(value),
       do: {:ok, value}

  defp json_value(value) when is_float(value) and value == value, do: {:ok, value}
  defp json_value(_value), do: :error
end
