defmodule AttestoMCP.Server.Registry do
  @moduledoc "Deterministic, authorization-filtered MCP primitive registry."

  @typedoc "Supported registration categories."
  @type primitive ::
          :tool | :resource | :template | :prompt | :completion | :skill | :event | :method

  @typedoc "A normalized JSON-compatible primitive definition."
  @type definition :: map()
  @typedoc "One primitive registration supplied to the atomic batch API."
  @type registration :: {primitive(), String.t(), map() | keyword()}
  use GenServer

  alias AttestoMCP.Server.{
    CachePolicy,
    ExtensionMethods,
    HeaderName,
    HostCallback,
    Icons,
    Output,
    Schema,
    Skills,
    ScopeMap,
    Text,
    UriTemplate
  }

  @types [:tool, :resource, :template, :prompt, :completion, :skill, :event, :method]
  @max_identity_bytes 256
  @max_name_bytes 64
  @max_definition_depth 64
  @max_catalog_size 1_000
  @max_batch_size @max_catalog_size
  @max_alternative_scope_sets 7
  @max_alternative_scope_memberships 128
  @max_alternative_scope_bytes 8_192
  @max_scope_bytes ScopeMap.max_scope_bytes()
  @definition_key_aliases %{
    "name" => :name,
    "description" => :description,
    "input_schema" => :input_schema,
    "inputSchema" => :input_schema,
    "payload_schema" => :payload_schema,
    "payloadSchema" => :payload_schema,
    "params_schema" => :params_schema,
    "paramsSchema" => :params_schema,
    "delivery" => :delivery,
    "extension" => :extension,
    "output_schema" => :output_schema,
    "outputSchema" => :output_schema,
    "annotations" => :annotations,
    "required_scopes" => :required_scopes,
    "requiredScopes" => :required_scopes,
    "alternative_scope_sets" => :alternative_scope_sets,
    "alternativeScopeSets" => :alternative_scope_sets,
    "handler" => :handler,
    "authorize" => :authorize,
    "arguments" => :arguments,
    "ref" => :ref,
    "reference" => :reference,
    "frontmatter" => :frontmatter,
    "resources" => :resources,
    "uri" => :uri,
    "uri_template" => :uri_template,
    "uriTemplate" => :uri_template,
    "mime_type" => :mime_type,
    "mimeType" => :mime_type,
    "cache" => :cache
  }

  @doc "Starts the registry; registration is serialized through this process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @doc "Validates and registers one primitive, rejecting duplicate identities."
  @spec register(pid(), primitive(), String.t(), map() | keyword()) :: :ok | {:error, term()}
  def register(pid, type, identity, definition) when type in @types do
    opts = GenServer.call(pid, :validation_options)

    with {:ok, normalized} <- normalize(type, identity, definition, opts) do
      GenServer.call(pid, {:register, type, identity, normalized})
    end
  end

  def register(_pid, _type, _identity, _definition), do: {:error, :invalid_definition}

  @doc "Validates and registers a batch atomically, returning its normalized definitions."
  @spec register_all(pid(), [registration()]) ::
          {:ok, [{primitive(), String.t(), definition()}]} | {:error, term()}
  def register_all(pid, registrations)
      when is_pid(pid) and is_list(registrations) and length(registrations) <= @max_batch_size do
    opts = GenServer.call(pid, :validation_options)

    with {:ok, normalized} <- normalize_registrations(registrations, opts) do
      GenServer.call(pid, {:register_all, normalized})
    end
  end

  def register_all(_pid, registrations) when is_list(registrations),
    do: {:error, :too_many_registrations}

  def register_all(_pid, _registrations), do: {:error, :invalid_registrations}

  @doc "Validates and atomically replaces the complete primitive catalog."
  @spec replace_all(pid(), [registration()]) ::
          {:ok, %{primitive() => %{optional(term()) => definition()}}, [primitive()]}
          | {:error, term()}
  def replace_all(pid, registrations)
      when is_pid(pid) and is_list(registrations) and length(registrations) <= @max_batch_size do
    opts = GenServer.call(pid, :validation_options)

    with {:ok, normalized} <- normalize_registrations(registrations, opts) do
      GenServer.call(pid, {:replace_all, normalized})
    end
  end

  def replace_all(_pid, registrations) when is_list(registrations),
    do: {:error, :too_many_registrations}

  def replace_all(_pid, _registrations), do: {:error, :invalid_registrations}

  @doc false
  @spec restore_all(pid(), [registration()], non_neg_integer()) :: :ok | {:error, term()}
  def restore_all(pid, registrations, revision)
      when is_pid(pid) and is_list(registrations) and
             length(registrations) <= @max_catalog_size and is_integer(revision) and
             revision >= 0 do
    opts = GenServer.call(pid, :validation_options)

    with {:ok, normalized} <- normalize_registrations(registrations, opts) do
      GenServer.call(pid, {:restore_all, normalized, revision})
    end
  end

  def restore_all(_pid, registrations, _revision)
      when is_list(registrations) and length(registrations) > @max_catalog_size,
      do: {:error, :too_many_registrations}

  def restore_all(_pid, _registrations, _revision), do: {:error, :invalid_restore}

  @doc "Returns all normalized definitions grouped by primitive category."
  @spec snapshot(pid()) :: %{primitive() => %{optional(term()) => definition()}}
  def snapshot(pid), do: GenServer.call(pid, :snapshot)

  @doc "Returns the monotonic catalog revision used for invalidation and recovery."
  @spec revision(pid()) :: non_neg_integer()
  def revision(pid), do: GenServer.call(pid, :revision)

  @doc "Returns definitions for one category in deterministic identity order."
  @spec list(pid(), primitive()) :: [definition()]
  def list(pid, type) when type in @types, do: GenServer.call(pid, {:list, type})

  @doc "Returns one normalized definition without copying the complete catalog."
  @spec fetch(pid(), primitive(), term()) :: {:ok, definition()} | :error
  def fetch(pid, type, identity) when type in @types,
    do: GenServer.call(pid, {:fetch, type, identity})

  def fetch(_pid, _type, _identity), do: :error

  @selector_types [:tool, :resource, :equivalent_resource]

  @doc """
  Returns definitions matching one wire-level tool name, exact resource URI, or
  `UriTemplate.equivalence_key/1`.
  """
  @spec candidates(pid(), :tool | :resource | :equivalent_resource, String.t()) :: [definition()]
  def candidates(pid, type, selector) when type in @selector_types and is_binary(selector),
    do: GenServer.call(pid, {:candidates, type, selector})

  def candidates(_pid, type, _selector) when type in @selector_types, do: []

  @doc false
  @spec scope_sets(definition()) :: [[String.t()]]
  def scope_sets(definition) when is_map(definition) do
    required = definition[:required_scopes]
    alternatives = definition[:alternative_scope_sets]

    if is_list(required) and is_list(alternatives),
      do: [required | alternatives],
      else: []
  end

  def scope_sets(_definition), do: []

  @doc false
  def validate_options!(opts) do
    unless Keyword.get(opts, :display_text_policy, :off) in [:off, :reject],
      do: raise(ArgumentError, ":display_text_policy must be :off or :reject")

    Enum.each([:max_definition_bytes, :max_catalog_bytes], fn key ->
      value = Keyword.get(opts, key, 1_000_000)

      unless is_integer(value) and value in 1..64_000_000,
        do: raise(ArgumentError, "#{key} must be between 1 and 64000000 bytes")
    end)
  end

  @impl true
  def init(opts) do
    validate_options!(opts)

    opts =
      opts
      |> Keyword.put_new(:max_definition_bytes, 1_000_000)
      |> Keyword.put_new(:max_catalog_bytes, 8_000_000)
      |> Keyword.put_new(:display_text_policy, :off)

    max_bytes = Keyword.get(opts, :max_json_bytes, Schema.default_instance_bytes())

    unless is_integer(max_bytes) and max_bytes >= Schema.min_allowed_instance_bytes() and
             max_bytes <= Schema.max_allowed_instance_bytes() do
      raise ArgumentError,
            ":max_json_bytes must be between #{Schema.min_allowed_instance_bytes()} and #{Schema.max_allowed_instance_bytes()} bytes"
    end

    {:ok,
     %{
       items: Map.new(@types, &{&1, %{}}),
       selectors: %{},
       revision: 0,
       opts: opts,
       max_json_bytes: max_bytes
     }}
  end

  @impl true
  def handle_call({:register, type, identity, definition}, _from, state) do
    case put_registration(state.items, {type, identity, definition}, state.opts) do
      {:ok, items} ->
        {:reply, :ok,
         %{
           state
           | items: items,
             selectors: build_selector_indexes(items),
             revision: state.revision + 1
         }}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:register_all, registrations}, _from, state) do
    result =
      Enum.reduce_while(registrations, {:ok, state.items}, fn registration, {:ok, items} ->
        case put_registration(items, registration, state.opts) do
          {:ok, items} -> {:cont, {:ok, items}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, items} ->
        {:reply, {:ok, registrations},
         %{
           state
           | items: items,
             selectors: build_selector_indexes(items),
             revision: state.revision + length(registrations)
         }}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:replace_all, registrations}, _from, state) do
    case build_catalog(registrations, state.opts) do
      {:ok, items} ->
        affected = Enum.filter(@types, &(state.items[&1] !== items[&1]))

        if affected == [] do
          {:reply, {:ok, state.items, []}, state}
        else
          {:reply, {:ok, items, affected},
           %{
             state
             | items: items,
               selectors: build_selector_indexes(items),
               revision: state.revision + 1
           }}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:restore_all, registrations, revision}, _from, state) do
    empty = Map.new(@types, &{&1, %{}})

    if state.items == empty and state.revision == 0 do
      case build_catalog(registrations, state.opts) do
        {:ok, items} ->
          {:reply, :ok,
           %{
             state
             | items: items,
               selectors: build_selector_indexes(items),
               revision: revision
           }}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :registry_not_empty}, state}
    end
  end

  def handle_call(:snapshot, _from, state), do: {:reply, state.items, state}
  def handle_call(:revision, _from, state), do: {:reply, state.revision, state}

  def handle_call(:validation_options, _from, state),
    do: {:reply, Keyword.put(state.opts, :max_json_bytes, state.max_json_bytes), state}

  def handle_call({:list, type}, _from, state) do
    {:reply, state.items[type] |> Map.values() |> Enum.sort_by(& &1.identity), state}
  end

  def handle_call({:fetch, type, identity}, _from, state) when type in @types do
    {:reply, Map.fetch(state.items[type], identity), state}
  end

  def handle_call({:candidates, type, selector}, _from, state)
      when type in @selector_types do
    {:reply, get_in(state.selectors, [type, selector]) || [], state}
  end

  defp build_selector_indexes(items) do
    selectors = %{
      tool: {:tool, & &1.name},
      resource: {:resource, & &1.uri},
      equivalent_resource: {:resource, &UriTemplate.equivalence_key(&1.uri)}
    }

    Map.new(selectors, fn {selector_type, {type, selector}} ->
      index =
        items
        |> Map.fetch!(type)
        |> Map.values()
        |> Enum.sort_by(& &1.identity)
        |> Enum.reduce(%{}, fn definition, acc ->
          Map.update(acc, selector.(definition), [definition], &[definition | &1])
        end)
        |> Map.new(fn {selector, definitions} -> {selector, Enum.reverse(definitions)} end)

      {selector_type, index}
    end)
  end

  defp normalize_registrations(registrations, opts) do
    Enum.reduce_while(registrations, {:ok, []}, fn
      {type, identity, definition}, {:ok, normalized} when type in @types ->
        case normalize(type, identity, definition, opts) do
          {:ok, definition} ->
            {:cont, {:ok, [{type, identity, definition} | normalized]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end

      _registration, _acc ->
        {:halt, {:error, :invalid_registration}}
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_catalog(registrations, opts) do
    Enum.reduce_while(registrations, {:ok, Map.new(@types, &{&1, %{}})}, fn registration,
                                                                            {:ok, items} ->
      case put_registration(items, registration, opts) do
        {:ok, items} -> {:cont, {:ok, items}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp put_registration(items, {type, identity, definition}, opts) do
    type_items = items[type]
    ref = definition[:ref] || definition["ref"]

    duplicate_ref =
      if type == :completion do
        Enum.any?(type_items, fn {_key, item} ->
          item[:ref] == ref and not is_nil(ref)
        end)
      else
        false
      end

    cond do
      Map.has_key?(type_items, identity) ->
        {:error, {:duplicate, type, identity}}

      duplicate_ref ->
        {:error, {:duplicate, :completion_ref, ref}}

      catalog_size(items) >= @max_catalog_size ->
        {:error, :too_many_registrations}

      :erlang.external_size(put_in(items, [type, identity], definition)) >
          opts[:max_catalog_bytes] ->
        {:error, :catalog_too_large}

      true ->
        {:ok, put_in(items, [type, identity], definition)}
    end
  end

  defp catalog_size(items) when is_map(items) do
    Enum.reduce(@types, 0, fn type, count -> count + map_size(Map.get(items, type, %{})) end)
  end

  defp normalize(type, identity, definition, opts) do
    max_bytes = opts[:max_json_bytes]

    with :ok <- definition_size(definition, opts),
         :ok <- valid_identity(type, identity),
         {:ok, definition} <- map_definition(definition),
         :ok <- known_keys(type, definition),
         {:ok, value} <- defaults(type, identity, definition),
         value =
           Map.update(value, :description, "", fn value ->
             if is_nil(value), do: "", else: value
           end),
         {:ok, value} <- normalize_definition_values(value),
         {:ok, value} <- normalize_nested(type, value),
         :ok <- Text.catalog(value, opts),
         :ok <- validate_common(value, max_bytes),
         :ok <- validate_type(type, value, max_bytes),
         :ok <- webhook_store(type, value, opts),
         :ok <- definition_size(value, opts),
         {:ok, _json} <-
           Output.canonicalize(Map.drop(value, [:handler, :authorize, :cache]),
             max_bytes: opts[:max_definition_bytes]
           ) do
      {:ok, value}
    else
      {:error, :not_json} -> {:error, {:invalid_definition, :not_json}}
      error -> error
    end
  end

  defp definition_size(value, opts) do
    if :erlang.external_size(value) <= opts[:max_definition_bytes],
      do: :ok,
      else: {:error, :definition_too_large}
  end

  defp map_definition(definition) when is_map(definition),
    do: canonical_definition_map(Map.to_list(definition))

  defp map_definition(definition) when is_list(definition),
    do: canonical_definition_map(definition)

  defp map_definition(_), do: {:error, {:invalid_definition, :not_a_map}}

  # A misspelled `required_scopes` or `authorize` must not register an open
  # definition. Older types keep accepting unknown keys for compatibility.
  @common_keys ~w(name description annotations required_scopes alternative_scope_sets authorize handler)
  @known_keys %{
    event: @common_keys ++ ~w(title _meta delivery input_schema payload_schema),
    method: @common_keys ++ ~w(extension params_schema)
  }

  defp known_keys(type, definition) when is_map_key(@known_keys, type) do
    known = Map.fetch!(@known_keys, type)

    case Enum.find(Map.keys(definition), &(to_string(&1) not in known)) do
      nil -> :ok
      key -> {:error, {:invalid_definition, {:unknown_key, to_string(key)}}}
    end
  end

  defp known_keys(_type, _definition), do: :ok

  defp canonical_definition_map(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case canonical_definition_key(key) do
        {:ok, canonical} when not is_map_key(acc, canonical) ->
          {:cont, {:ok, Map.put(acc, canonical, value)}}

        {:ok, _canonical} ->
          {:halt, {:error, {:invalid_definition, {:conflicting_key, key}}}}

        :error ->
          {:halt, {:error, {:invalid_definition, :non_json_key}}}
      end
    end)
  end

  defp canonical_definition_key(key) when is_atom(key) or is_binary(key) do
    key = to_string(key)
    {:ok, Map.get(@definition_key_aliases, key, key)}
  end

  defp canonical_definition_key(_key), do: :error

  defp normalize_definition_values(definition) when is_map(definition) do
    Enum.reduce_while(definition, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      cond do
        key in [:handler, :authorize] and valid_callback_term?(value) ->
          {:cont, {:ok, Map.put(acc, key, value)}}

        key == :cache ->
          case CachePolicy.normalize_policy(value) do
            {:ok, policy} -> {:cont, {:ok, Map.put(acc, :cache, policy)}}
            {:error, _reason} -> {:halt, {:error, {:invalid_definition, :cache}}}
          end

        true ->
          normalize_definition_value(acc, key, value)
      end
    end)
  end

  defp normalize_definition_value(acc, key, value) do
    case canonical_json_value(value) do
      {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
      {:error, _} -> {:halt, {:error, {:invalid_definition, key}}}
    end
  end

  defp valid_callback_term?(value) when is_function(value), do: true

  defp valid_callback_term?({module, function})
       when is_atom(module) and is_atom(function),
       do: true

  defp valid_callback_term?({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: true

  defp valid_callback_term?(_), do: false

  defp normalize_nested(type, definition) do
    with {:ok, definition} <- normalize_json_fields(definition, json_fields(type)),
         {:ok, definition} <- normalize_resource_uri(type, definition),
         {:ok, definition} <- normalize_prompt_arguments(type, definition),
         {:ok, definition} <- normalize_completion_ref(type, definition) do
      {:ok, definition}
    end
  end

  defp normalize_resource_uri(:resource, %{uri: uri} = definition)
       when is_binary(uri) and byte_size(uri) in 1..@max_identity_bytes do
    case Output.normalize_uri(uri) do
      {:ok, normalized} -> {:ok, Map.put(definition, :uri, normalized)}
      :error -> {:error, {:invalid_definition, :uri}}
    end
  end

  defp normalize_resource_uri(_type, definition), do: {:ok, definition}

  defp json_fields(:tool), do: [:input_schema, :output_schema, :annotations]
  defp json_fields(:resource), do: [:annotations]
  defp json_fields(:template), do: [:annotations]
  defp json_fields(:prompt), do: [:annotations]
  defp json_fields(:completion), do: [:annotations]
  defp json_fields(:skill), do: [:annotations, :frontmatter, :resources]
  defp json_fields(:event), do: [:annotations, :input_schema, :payload_schema]
  defp json_fields(:method), do: [:annotations, :params_schema]

  defp normalize_json_fields(definition, fields) do
    Enum.reduce_while(fields, {:ok, definition}, fn field, {:ok, acc} ->
      case Map.fetch(acc, field) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, value} ->
          case canonical_json_value(value) do
            {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
            {:error, _} -> {:halt, {:error, {:invalid_definition, field}}}
          end
      end
    end)
  end

  defp normalize_prompt_arguments(:prompt, definition) do
    case Map.fetch(definition, :arguments) do
      :error ->
        {:ok, definition}

      {:ok, arguments} when is_list(arguments) ->
        case normalize_arguments(arguments) do
          {:ok, arguments} -> {:ok, Map.put(definition, :arguments, arguments)}
          {:error, _} = error -> error
        end

      {:ok, _} ->
        {:error, {:invalid_definition, :arguments}}
    end
  end

  defp normalize_prompt_arguments(_type, definition), do: {:ok, definition}

  defp normalize_completion_ref(:completion, definition) do
    ref = Map.get(definition, :ref) || Map.get(definition, :reference)

    if Map.has_key?(definition, :ref) and Map.has_key?(definition, :reference) do
      {:error, {:invalid_definition, :completion_ref}}
    else
      normalize_completion_ref_value(definition, ref)
    end
  end

  defp normalize_completion_ref(_type, definition), do: {:ok, definition}

  defp normalize_completion_ref_value(definition, ref) do
    if is_map(ref) do
      case canonical_json_value(ref) do
        {:ok, ref} -> {:ok, Map.put(definition, :ref, ref)}
        {:error, _} -> {:error, {:invalid_definition, :completion_ref}}
      end
    else
      {:ok, definition}
    end
  end

  defp normalize_arguments(arguments) when is_list(arguments) do
    Enum.reduce_while(arguments, {:ok, []}, fn argument, {:ok, acc} ->
      with true <- is_map(argument),
           {:ok, argument} <- canonical_json_map(Map.to_list(argument)),
           true <- is_binary(argument["name"]),
           required <- Map.get(argument, "required", false),
           true <- is_boolean(required),
           description <- Map.get(argument, "description"),
           true <- is_nil(description) or is_binary(description) do
        normalized =
          %{"name" => argument["name"], "required" => required}
          |> maybe_put_string("description", description)

        {:cont, {:ok, [normalized | acc]}}
      else
        _ -> {:halt, {:error, {:invalid_definition, :arguments}}}
      end
    end)
    |> case do
      {:ok, arguments} -> {:ok, Enum.reverse(arguments)}
      error -> error
    end
  end

  defp canonical_json_map(entries), do: canonical_json_map(entries, 0)

  defp canonical_json_map(_entries, depth) when depth > @max_definition_depth,
    do: {:error, :definition_too_deep}

  defp canonical_json_map(entries, depth) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with true <- is_binary(key) or is_atom(key),
           key <- to_string(key),
           false <- Map.has_key?(acc, key),
           {:ok, value} <- canonical_json_value(value, depth + 1) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _ -> {:halt, {:error, :conflicting_key}}
      end
    end)
  end

  defp canonical_json_value(value), do: canonical_json_value(value, 0)

  defp canonical_json_value(_value, depth) when depth > @max_definition_depth,
    do: {:error, :definition_too_deep}

  defp canonical_json_value(value, depth) when is_map(value),
    do: canonical_json_map(Map.to_list(value), depth + 1)

  defp canonical_json_value(value, depth) when is_list(value),
    do: canonical_json_list(value, depth, [])

  defp canonical_json_value(value, _depth)
       when is_binary(value) or is_boolean(value) or is_nil(value) or is_integer(value),
       do: {:ok, value}

  defp canonical_json_value(value, _depth) when is_float(value) and value == value,
    do: {:ok, value}

  defp canonical_json_value(_value, _depth), do: {:error, :not_json}

  defp canonical_json_list([], _depth, items), do: {:ok, Enum.reverse(items)}

  defp canonical_json_list([item | rest], depth, items) do
    case canonical_json_value(item, depth + 1) do
      {:ok, item} -> canonical_json_list(rest, depth, [item | items])
      {:error, _} = error -> error
    end
  end

  defp canonical_json_list(_improper, _depth, _items), do: {:error, :not_json}

  defp maybe_put_string(map, _key, nil), do: map
  defp maybe_put_string(map, key, value), do: Map.put(map, key, value)

  defp defaults(:tool, identity, definition) do
    {:ok,
     Map.merge(
       %{
         identity: identity,
         name: identity,
         description: "Tool " <> identity,
         input_schema: %{"type" => "object"},
         output_schema: nil,
         annotations: %{},
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp defaults(:resource, identity, definition) do
    {:ok,
     Map.merge(
       %{
         identity: identity,
         uri: identity,
         name: identity,
         mime_type: nil,
         annotations: %{},
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp defaults(:template, identity, definition) do
    {:ok,
     Map.merge(
       %{
         identity: identity,
         uri_template: identity,
         name: identity,
         description: "",
         mime_type: nil,
         annotations: %{},
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp defaults(:prompt, identity, definition) do
    {:ok,
     Map.merge(
       %{
         identity: identity,
         name: identity,
         description: "",
         annotations: %{},
         arguments: [],
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp defaults(:completion, identity, definition) do
    {:ok,
     Map.merge(
       %{
         identity: identity,
         name: identity,
         annotations: %{},
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp defaults(:skill, identity, definition) do
    frontmatter = definition[:frontmatter] || %{}

    {name, description} =
      case frontmatter do
        %{__struct__: _module} ->
          {identity, ""}

        value when is_map(value) ->
          {Map.get(value, "name") || Map.get(value, :name) || identity,
           Map.get(value, "description") || Map.get(value, :description) || ""}

        _ ->
          {identity, ""}
      end

    {:ok,
     Map.merge(
       %{
         identity: identity,
         uri: identity,
         name: name,
         description: description,
         frontmatter: frontmatter,
         resources: [],
         annotations: %{},
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp defaults(:event, identity, definition) do
    {:ok,
     %{
       identity: identity,
       name: identity,
       description: "Event " <> identity,
       delivery: ["poll", "push"],
       input_schema: %{"type" => "object"},
       payload_schema: %{"type" => "object"},
       annotations: %{},
       required_scopes: [],
       alternative_scope_sets: [],
       handler: nil
     }
     |> Map.merge(definition)
     |> Map.update!(:delivery, &delivery_modes/1)}
  end

  defp defaults(:method, identity, definition) do
    {:ok,
     Map.merge(
       %{
         identity: identity,
         name: identity,
         description: "",
         extension: nil,
         params_schema: nil,
         annotations: %{},
         required_scopes: [],
         alternative_scope_sets: [],
         handler: nil
       },
       definition
     )}
  end

  defp delivery_modes(modes) when is_list(modes) do
    Enum.map(modes, fn
      mode when mode in [:poll, :push, :webhook] -> Atom.to_string(mode)
      mode -> mode
    end)
  end

  defp delivery_modes(modes), do: modes

  defp validate_common(value, max_bytes) do
    with :ok <- valid_text(value[:name], :name),
         :ok <-
           valid_scope_requirements(
             value[:required_scopes],
             value[:alternative_scope_sets]
           ),
         :ok <- valid_annotations(value[:annotations], max_bytes),
         :ok <- valid_metadata(value, max_bytes),
         :ok <- valid_authorize(value[:authorize]),
         :ok <- valid_handler(value[:handler]) do
      :ok
    else
      {:error, _} = error -> error
    end
  end

  defp valid_annotations(value, max_bytes) when is_map(value) do
    case Schema.json_value(value, max_bytes: max_bytes) do
      :ok -> valid_annotation_fields(value)
      _ -> {:error, {:invalid_definition, :annotations}}
    end
  end

  defp valid_annotations(_, _max_bytes), do: {:error, {:invalid_definition, :annotations}}

  defp valid_metadata(value, max_bytes) do
    icons = value[:icons] || value["icons"]
    meta = value[:_meta] || value["_meta"]
    size = value[:size] || value["size"]

    with :ok <- optional_icons(icons),
         :ok <- optional_json_metadata(meta, max_bytes),
         :ok <- optional_size(size) do
      :ok
    end
  end

  defp optional_icons(icons) do
    if Icons.component_list?(icons),
      do: :ok,
      else: {:error, {:invalid_definition, :icons}}
  end

  defp optional_json_metadata(nil, _max_bytes), do: :ok

  defp optional_json_metadata(value, max_bytes) do
    if Schema.json_value(value, max_bytes: max_bytes) == :ok,
      do: :ok,
      else: {:error, {:invalid_definition, :_meta}}
  end

  defp optional_size(nil), do: :ok
  defp optional_size(value) when is_integer(value) and value >= 0, do: :ok
  defp optional_size(_), do: {:error, {:invalid_definition, :size}}

  defp valid_annotation_fields(value) do
    audience = value[:audience] || value["audience"]
    priority = value[:priority] || value["priority"]
    boolean_hints = ["readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"]

    cond do
      not is_nil(audience) and
          not (is_list(audience) and Enum.all?(audience, &(&1 in ["user", "assistant"]))) ->
        {:error, {:invalid_definition, :annotations}}

      not is_nil(priority) and not (is_number(priority) and priority >= 0 and priority <= 1) ->
        {:error, {:invalid_definition, :annotations}}

      Enum.any?(boolean_hints, fn key ->
        Map.has_key?(value, key) and not is_boolean(value[key])
      end) ->
        {:error, {:invalid_definition, :annotations}}

      true ->
        :ok
    end
  end

  # Definition cache policies apply where one definition is selected for a
  # standard cacheable operation, which is `resources/read`.
  defp validate_type(type, %{cache: _policy}, _max_bytes)
       when type not in [:resource, :template, :skill],
       do: {:error, {:invalid_definition, :cache}}

  defp validate_type(:tool, value, max_bytes) do
    with :ok <- valid_name(value[:name], :name),
         :ok <- valid_tool_input_schema(value[:input_schema], max_bytes),
         :ok <- optional_schema(value[:output_schema], max_bytes) do
      :ok
    else
      {:error, reason} -> {:error, {:invalid_schema, reason}}
    end
  end

  defp validate_type(:resource, value, _max_bytes) do
    with :ok <- valid_uri(value[:uri]),
         :ok <- valid_optional_mime(value[:mime_type]) do
      :ok
    end
  end

  defp validate_type(:template, value, _max_bytes) do
    with true <- valid_template(value[:uri_template]),
         :ok <- valid_optional_mime(value[:mime_type]) do
      :ok
    else
      _ -> {:error, {:invalid_definition, :uri_template}}
    end
  end

  defp validate_type(:prompt, value, _max_bytes) do
    with :ok <- valid_name(value[:name], :name), do: valid_arguments(value[:arguments])
  end

  defp validate_type(:completion, value, _max_bytes) do
    with :ok <- valid_name(value[:name], :name) do
      ref = value[:ref] || value["ref"] || value[:reference] || value["reference"]

      if valid_completion_ref?(ref),
        do: :ok,
        else: {:error, {:invalid_definition, :completion_ref}}
    end
  end

  defp validate_type(:skill, value, _max_bytes), do: Skills.validate_entry(value)

  defp validate_type(:event, value, max_bytes) do
    with :ok <- same_name(value),
         :ok <- valid_name(value[:name], :name),
         :ok <- valid_delivery(value[:delivery]),
         :ok <- required_handler(value[:handler]) do
      with :ok <- valid_tool_input_schema(value[:input_schema], max_bytes),
           true <- is_map(value[:payload_schema]) || {:error, :invalid_schema},
           :ok <- Schema.validate_schema(value[:payload_schema], max_bytes: max_bytes) do
        :ok
      else
        {:error, reason} -> {:error, {:invalid_schema, reason}}
      end
    end
  end

  # A method is authorized before its handler exists for the caller, so its
  # scopes are one all-of list that can be named in a step-up challenge.
  defp validate_type(:method, value, max_bytes) do
    with :ok <- same_name(value),
         :ok <- required_handler(value[:handler]) do
      cond do
        not ExtensionMethods.valid_extension?(value[:extension]) ->
          {:error, {:invalid_definition, :extension}}

        value[:required_scopes] == [] ->
          {:error, {:invalid_definition, :required_scopes}}

        value[:alternative_scope_sets] != [] ->
          {:error, {:invalid_definition, :alternative_scope_sets}}

        true ->
          case optional_schema(value[:params_schema], max_bytes) do
            :ok -> :ok
            {:error, reason} -> {:error, {:invalid_schema, reason}}
          end
      end
    end
  end

  # Requests are looked up by identity, so the published name is the same.
  defp same_name(%{identity: identity, name: identity}), do: :ok
  defp same_name(_value), do: {:error, {:invalid_definition, :name}}

  defp required_handler(nil), do: {:error, {:invalid_definition, :handler}}
  defp required_handler(_handler), do: :ok

  defp valid_delivery([_ | _] = modes) do
    if Enum.uniq(modes) == modes and Enum.all?(modes, &(&1 in ["poll", "push", "webhook"])),
      do: :ok,
      else: {:error, {:invalid_definition, :delivery}}
  end

  defp valid_delivery(_modes), do: {:error, {:invalid_definition, :delivery}}

  # A type is not advertised with a mode the server cannot serve.
  defp webhook_store(:event, %{delivery: delivery}, opts) do
    if "webhook" in delivery and opts[:event_webhooks] != true,
      do: {:error, {:invalid_definition, :webhook_store_not_configured}},
      else: :ok
  end

  defp webhook_store(_type, _definition, _opts), do: :ok

  defp optional_schema(nil, _max_bytes), do: :ok

  defp optional_schema(schema, max_bytes),
    do: Schema.validate_schema(schema, max_bytes: max_bytes)

  defp valid_tool_input_schema(schema, max_bytes) when is_map(schema) do
    with :ok <- Schema.validate_schema(schema, max_bytes: max_bytes) do
      cond do
        schema["type"] != "object" -> {:error, :root_type}
        validate_header_declarations(schema) != :ok -> {:error, :x_mcp_header}
        true -> :ok
      end
    end
  end

  defp valid_tool_input_schema(_, _max_bytes), do: {:error, :root_type}

  defp validate_header_declarations(schema) when is_map(schema) do
    with false <- Map.has_key?(schema, "x-mcp-header"),
         false <- header_annotation_outside_properties?(schema, false),
         {:ok, names} <- collect_header_declarations(schema, [], []),
         names <- Enum.map(names, fn {name, _path} -> String.downcase(name) end),
         true <- Enum.uniq(names) == names do
      :ok
    else
      _ -> {:error, :x_mcp_header}
    end
  end

  defp collect_header_declarations(schema, path, acc) when is_map(schema) do
    properties = Map.get(schema, "properties", %{})

    with {:ok, acc} <- collect_property_headers(properties, path, acc) do
      {:ok, acc}
    end
  end

  defp collect_property_headers(properties, path, acc) when is_map(properties) do
    Enum.reduce_while(properties, {:ok, acc}, fn {property, schema}, {:ok, acc} ->
      with true <- is_binary(property),
           true <- is_map(schema),
           {:ok, acc} <- validate_property_header(schema, property, path, acc),
           {:ok, acc} <- collect_header_declarations(schema, path ++ [property], acc) do
        {:cont, {:ok, acc}}
      else
        _ -> {:halt, {:error, :x_mcp_header}}
      end
    end)
  end

  defp collect_property_headers(_, _, _), do: {:error, :x_mcp_header}

  defp validate_property_header(schema, property, path, acc) do
    annotation = Map.get(schema, "x-mcp-header") || Map.get(schema, :"x-mcp-header")

    if is_nil(annotation) do
      {:ok, acc}
    else
      primitive =
        Map.get(schema, "type") in ["string", "integer", "boolean"] and
          not Map.has_key?(schema, "$ref") and
          not Map.has_key?(schema, "anyOf") and
          not Map.has_key?(schema, "oneOf") and
          not Map.has_key?(schema, "allOf") and
          not Map.has_key?(schema, "if") and
          not Map.has_key?(schema, "then") and
          not Map.has_key?(schema, "else")

      with true <- primitive,
           {:ok, names} <- header_names(annotation),
           true <- Enum.all?(names, &HeaderName.valid?/1) do
        {:ok, acc ++ Enum.map(names, &{&1, path ++ [property]})}
      else
        _ -> {:error, :x_mcp_header}
      end
    end
  end

  defp header_names(suffix) when is_binary(suffix) do
    if HeaderName.valid_suffix?(suffix),
      do: {:ok, ["mcp-param-" <> suffix]},
      else: {:error, :x_mcp_header}
  end

  defp header_names(_), do: {:error, :x_mcp_header}

  defp header_annotation_outside_properties?(schema, allow_direct)
       when is_map(schema) and is_boolean(allow_direct) do
    Enum.any?(schema, fn
      {key, value} when key in ["properties", :properties] and is_map(value) ->
        Enum.any?(value, fn {_property, child} ->
          is_map(child) and header_annotation_outside_properties?(child, true)
        end)

      {key, _value} when key in ["x-mcp-header", :"x-mcp-header"] ->
        not allow_direct

      {key, value} when key in ["annotations", :annotations] ->
        has_header_annotation?(value)

      {_key, value} ->
        has_header_annotation?(value)
    end)
  end

  defp header_annotation_outside_properties?(_schema, _allow_direct), do: false

  defp has_header_annotation?(value) when is_map(value) do
    Map.has_key?(value, "x-mcp-header") or
      Map.has_key?(value, :"x-mcp-header") or
      (is_map(value["annotations"]) and
         (Map.has_key?(value["annotations"], "x-mcp-header") or
            Map.has_key?(value["annotations"], :"x-mcp-header"))) or
      (is_map(value[:annotations]) and
         (Map.has_key?(value[:annotations], "x-mcp-header") or
            Map.has_key?(value[:annotations], :"x-mcp-header"))) or
      Enum.any?(value, fn {_key, nested} -> has_header_annotation?(nested) end)
  end

  defp has_header_annotation?(value) when is_list(value),
    do: Enum.any?(value, &has_header_annotation?/1)

  defp has_header_annotation?(_), do: false

  defp valid_identity(type, identity) do
    case type do
      :resource ->
        # The registration key may be a host alias distinct from the wire URI.
        # Validate its text, then validate the actual URI in validate_type/3.
        valid_text(identity, :identity)

      :template ->
        if valid_template(identity), do: :ok, else: {:error, {:invalid_definition, :uri_template}}

      :skill ->
        valid_uri(identity)

      :method ->
        if ExtensionMethods.valid_name?(identity),
          do: :ok,
          else: {:error, {:invalid_definition, :identity}}

      type when type in [:tool, :prompt, :completion, :event] ->
        if valid_name(identity, :identity) == :ok,
          do: :ok,
          else: {:error, {:invalid_definition, :identity}}

      _ ->
        if valid_text(identity, :identity) == :ok,
          do: :ok,
          else: {:error, {:invalid_definition, :identity}}
    end
  end

  defp valid_name(value, _field)
       when is_binary(value) and byte_size(value) in 1..@max_name_bytes do
    if String.valid?(value) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_.-]*$/, value),
      do: :ok,
      else: {:error, {:invalid_definition, :name}}
  end

  defp valid_name(_, field), do: {:error, {:invalid_definition, field}}

  defp valid_text(value, _field)
       when is_binary(value) and byte_size(value) in 1..@max_identity_bytes do
    if String.valid?(value) and not String.contains?(value, ["\u0000", "\r", "\n"]) and
         String.trim(value) == value,
       do: :ok,
       else: {:error, {:invalid_definition, :text}}
  end

  defp valid_text(_, field), do: {:error, {:invalid_definition, field}}

  defp valid_scopes(scopes) when is_list(scopes) do
    if Enum.uniq(scopes) == scopes and Attesto.Scope.valid_list?(scopes, allow_empty?: true),
      do: :ok,
      else: {:error, {:invalid_definition, :required_scopes}}
  end

  defp valid_scopes(_), do: {:error, {:invalid_definition, :required_scopes}}

  defp valid_scope_requirements(required, alternatives) do
    with :ok <- valid_scopes(required),
         :ok <- valid_alternative_scope_sets(required, alternatives) do
      :ok
    end
  end

  defp valid_alternative_scope_sets(_required, []), do: :ok

  defp valid_alternative_scope_sets(required, alternatives)
       when is_list(required) and required != [] and is_list(alternatives) and alternatives != [] do
    scope_sets = [required | alternatives]

    valid? =
      length(alternatives) <= @max_alternative_scope_sets and
        Enum.all?(alternatives, &valid_nonempty_scope_set?/1) and
        unique_scope_sets?(scope_sets) and
        Enum.sum(Enum.map(scope_sets, &length/1)) <= @max_alternative_scope_memberships and
        Enum.all?(List.flatten(scope_sets), &(byte_size(&1) <= @max_scope_bytes)) and
        Enum.sum(Enum.map(List.flatten(scope_sets), &byte_size/1)) <=
          @max_alternative_scope_bytes

    if valid?,
      do: :ok,
      else: {:error, {:invalid_definition, :alternative_scope_sets}}
  rescue
    _ -> {:error, {:invalid_definition, :alternative_scope_sets}}
  catch
    _, _ -> {:error, {:invalid_definition, :alternative_scope_sets}}
  end

  defp valid_alternative_scope_sets(_required, _alternatives),
    do: {:error, {:invalid_definition, :alternative_scope_sets}}

  defp valid_nonempty_scope_set?(scopes) when is_list(scopes) and scopes != [] do
    Enum.uniq(scopes) == scopes and Attesto.Scope.valid_list?(scopes, allow_empty?: false)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp valid_nonempty_scope_set?(_scopes), do: false

  defp unique_scope_sets?(scope_sets) do
    canonical = Enum.map(scope_sets, &Enum.sort/1)
    Enum.uniq(canonical) == canonical
  end

  defp valid_handler(nil), do: :ok
  defp valid_handler(fun) when is_function(fun, 1) or is_function(fun, 2), do: :ok
  defp valid_handler({module, function}) when is_atom(module) and is_atom(function), do: :ok

  defp valid_handler({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: :ok

  defp valid_handler(_), do: {:error, {:invalid_definition, :handler}}

  defp valid_authorize(nil), do: :ok
  defp valid_authorize(fun) when is_function(fun, 1), do: :ok

  defp valid_authorize({module, function}) when is_atom(module) and is_atom(function),
    do: :ok

  # Registration runs inside the server, so an unconfirmed argument order is
  # returned as an error the caller sees rather than raised here.
  defp valid_authorize({module, function, args} = callback)
       when is_atom(module) and is_atom(function) and is_list(args) do
    if HostCallback.order_confirmed?(callback),
      do: :ok,
      else: {:error, {:callback_order_unconfirmed, :authorize}}
  end

  defp valid_authorize(_), do: {:error, {:invalid_definition, :authorize}}

  defp valid_optional_mime(nil), do: :ok
  defp valid_optional_mime(value), do: valid_text(value, :mime_type)

  defp valid_uri(uri) when is_binary(uri) and byte_size(uri) in 1..@max_identity_bytes do
    case Output.normalize_uri(uri) do
      {:ok, normalized} ->
        (Output.safe_uri?(uri) and Output.safe_uri?(normalized)) |> bool_ok(:uri)

      :error ->
        {:error, {:invalid_definition, :uri}}
    end
  end

  defp valid_uri(_), do: {:error, {:invalid_definition, :uri}}

  defp bool_ok(true, _), do: :ok
  defp bool_ok(false, field), do: {:error, {:invalid_definition, field}}

  defp valid_template(template), do: UriTemplate.valid?(template, &valid_uri/1)

  defp valid_arguments(arguments) when is_list(arguments) do
    if Enum.all?(arguments, &valid_argument?/1),
      do: :ok,
      else: {:error, {:invalid_definition, :arguments}}
  end

  defp valid_arguments(_), do: {:error, {:invalid_definition, :arguments}}

  defp valid_argument?(argument) when is_map(argument) do
    name = argument[:name] || argument["name"]
    required = argument[:required] || argument["required"] || false
    description = argument[:description] || argument["description"]

    is_binary(name) and name != "" and is_boolean(required) and
      (is_nil(description) or Text.valid?(description, Text.max_description_bytes()))
  end

  defp valid_argument?(_), do: false

  defp valid_completion_ref?(ref) when is_map(ref) do
    type = ref["type"]
    name = ref["name"]
    uri = ref["uri"]

    type in ["ref/prompt", "ref/resource"] and
      ((type == "ref/prompt" and valid_text(name, :name) == :ok) or
         (type == "ref/resource" and valid_uri(uri) == :ok))
  end

  defp valid_completion_ref?(_), do: false
end
