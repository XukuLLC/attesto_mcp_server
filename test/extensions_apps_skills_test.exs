defmodule AttestoMCP.Server.ExtensionsAppsSkillsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AttestoMCP.Server
  alias AttestoMCP.Server.API
  alias AttestoMCP.Server.Stdio

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @ui_extension "io.modelcontextprotocol/ui"
  @ui_mime "text/html;profile=mcp-app"
  @skills_extension "io.modelcontextprotocol/skills"

  test "MCP App registration advertises, negotiates, and falls back automatically" do
    {:ok, server} = API.start_link([])

    assert :ok =
             API.register_app(
               server,
               "dashboard",
               %{
                 description: "Show the dashboard",
                 handler: fn _, _ -> {:ok, "Dashboard data"} end
               },
               %{
                 uri: "ui://example/dashboard",
                 name: "Dashboard",
                 html: "<!doctype html><html lang=\"en\"><title>Dashboard</title></html>",
                 csp: %{connect_domains: ["https://api.example.test"]},
                 prefers_border: true
               }
             )

    assert %{
             "result" => %{
               "capabilities" => %{"extensions" => %{@ui_extension => %{}}}
             }
           } = request(server, "server/discover", %{}, %{})

    assert %{"result" => %{"tools" => [fallback]}} =
             request(server, "tools/list", %{}, %{})

    refute Map.has_key?(fallback, "_meta")

    client_capabilities = %{
      "extensions" => %{@ui_extension => %{"mimeTypes" => [@ui_mime]}}
    }

    assert %{
             "result" => %{
               "tools" => [
                 %{
                   "_meta" => %{
                     "ui" => %{
                       "resourceUri" => "ui://example/dashboard",
                       "visibility" => ["model", "app"]
                     }
                   }
                 }
               ]
             }
           } = request(server, "tools/list", %{}, client_capabilities)

    assert %{
             "result" => %{
               "contents" => [
                 %{
                   "mimeType" => @ui_mime,
                   "text" => html,
                   "_meta" => %{
                     "ui" => %{
                       "csp" => %{
                         "connectDomains" => ["https://api.example.test"]
                       },
                       "prefersBorder" => true
                     }
                   }
                 }
               ]
             }
           } =
             request(
               server,
               "resources/read",
               %{"uri" => "ui://example/dashboard"},
               client_capabilities
             )

    assert html =~ "<title>Dashboard</title>"

    assert %{"result" => %{"content" => [%{"text" => "Dashboard data"}]}} =
             request(server, "tools/call", %{"name" => "dashboard"}, %{})
  end

  test "app-only tools are hidden and uncallable without a negotiated MCP Apps client" do
    {:ok, server} = API.start_link([])

    assert :ok =
             API.register_app(
               server,
               "refresh",
               %{handler: fn _, _ -> {:ok, "refreshed"} end},
               %{
                 uri: "ui://example/refresh",
                 html: "<!doctype html><html lang=\"en\"><title>Refresh</title></html>",
                 visibility: ["app"]
               }
             )

    assert %{"result" => %{"tools" => []}} = request(server, "tools/list", %{}, %{})

    assert %{"error" => %{"code" => -32_602}} =
             request(server, "tools/call", %{"name" => "refresh"}, %{})

    capabilities = %{"extensions" => %{@ui_extension => %{"mimeTypes" => [@ui_mime]}}}

    assert %{"result" => %{"tools" => [%{"name" => "refresh"}]}} =
             request(server, "tools/list", %{}, capabilities)

    assert %{"result" => %{"content" => [%{"text" => "refreshed"}]}} =
             request(server, "tools/call", %{"name" => "refresh"}, capabilities)
  end

  test "MCP Skill registration publishes a verified manifest and readable resources" do
    {:ok, server} = API.start_link([])
    uri = "skill://example-workflows/SKILL.md"

    assert :ok =
             API.register_skill(server, uri, %{
               frontmatter: %{
                 name: "example-workflows",
                 description: "Use example tools for project workflows",
                 metadata: %{owner: "example"}
               },
               body:
                 "\n# Example workflows\n\nRead `references/TOOLS.md` when selecting a tool.\n",
               files: %{
                 "references/TOOLS.md" => "# Tools\n\nPrefer read-only tools before writes.\n"
               }
             })

    capabilities = %{"extensions" => %{@skills_extension => %{}}}

    assert %{
             "result" => %{
               "capabilities" => %{"extensions" => %{@skills_extension => %{}}}
             }
           } = request(server, "server/discover", %{}, capabilities)

    assert %{
             "result" => %{
               "skills" => [
                 %{
                   "uri" => ^uri,
                   "frontmatter" => %{
                     "name" => "example-workflows",
                     "metadata" => %{"owner" => "example"}
                   },
                   "resources" => resources
                 }
               ],
               "resultType" => "complete",
               "ttlMs" => ttl,
               "cacheScope" => "private"
             }
           } = request(server, "skills/list", %{}, capabilities)

    assert is_integer(ttl)
    assert length(resources) == 2
    assert Enum.any?(resources, &(&1["uri"] == uri))
    assert Enum.all?(resources, &Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, &1["digest"]))

    assert %{"result" => %{"skill" => %{"uri" => ^uri, "resources" => ^resources}}} =
             request(server, "skills/get", %{"uri" => uri}, capabilities)

    assert %{"result" => %{"contents" => [%{"text" => skill_md}]}} =
             request(server, "resources/read", %{"uri" => uri}, capabilities)

    top = Enum.find(resources, &(&1["uri"] == uri))
    assert byte_size(skill_md) == top["size"]

    assert "sha256:" <> Base.encode16(:crypto.hash(:sha256, skill_md), case: :lower) ==
             top["digest"]

    assert skill_md =~ "# Example workflows"

    supporting_uri = "skill://example-workflows/references/TOOLS.md"

    assert %{"result" => %{"contents" => [%{"text" => "# Tools" <> _}]}} =
             request(server, "resources/read", %{"uri" => supporting_uri}, capabilities)
  end

  test "skills are modern-only and reject malformed or unknown entries" do
    {:ok, server} = API.start_link([])
    uri = "skill://safe/SKILL.md"

    assert {:error, {:invalid_definition, :resources}} =
             API.register(server, :skill, uri, %{
               frontmatter: %{"name" => "safe", "description" => "A safe skill"},
               resources: [
                 %{"uri" => uri, "digest" => "sha256:not-a-digest", "size" => 1}
               ]
             })

    assert %{"error" => %{"code" => -32_602}} =
             request(server, "skills/get", %{"uri" => uri}, %{})

    {:ok, session} = Server.new_session(server, "owner", nil)

    assert %{"result" => %{"protocolVersion" => @legacy}} =
             legacy_request(server, session.id, "initialize", %{
               "protocolVersion" => @legacy,
               "clientInfo" => %{"name" => "test", "version" => "1"},
               "capabilities" => %{}
             })

    :ok = Server.mark_initialized(server, session.id)

    assert %{"error" => %{"code" => -32_601}} =
             legacy_request(server, session.id, "skills/list", %{})
  end

  test "app and skill registration builders compose in the startup catalog" do
    registrations =
      API.app_registrations!(
        "summary",
        %{handler: fn _, _ -> {:ok, "summary"} end},
        %{
          uri: "ui://example/summary",
          html: "<!doctype html><html lang=\"en\"><title>Summary</title></html>"
        }
      ) ++
        API.skill_registrations!("skill://summary-workflow/SKILL.md", %{
          frontmatter: %{
            name: "summary-workflow",
            description: "Summarize records with the summary tool"
          },
          body: "\n# Summary workflow\n\nCall `summary`.\n"
        })

    {:ok, server} = API.start_link(registrations: registrations)

    assert %{
             "result" => %{
               "capabilities" => %{
                 "extensions" => %{
                   @ui_extension => %{},
                   @skills_extension => %{}
                 }
               }
             }
           } = request(server, "server/discover", %{}, %{})
  end

  test "Apps and Skills interoperate over the stdio wire protocol" do
    registrations =
      API.app_registrations!(
        "wire_dashboard",
        %{handler: fn _, _ -> {:ok, "wire-ok"} end},
        %{
          uri: "ui://interop/dashboard",
          html: "<!doctype html><html lang=\"en\"><title>Interop</title></html>"
        }
      ) ++
        API.skill_registrations!("skill://wire-workflow/SKILL.md", %{
          frontmatter: %{
            name: "wire-workflow",
            description: "Exercise the wire dashboard through an MCP transport"
          },
          body: "\n# Wire workflow\n\nCall `wire_dashboard`.\n"
        })

    {:ok, server} = API.start_link(registrations: registrations)

    capabilities = %{
      "extensions" => %{
        @ui_extension => %{"mimeTypes" => [@ui_mime]},
        @skills_extension => %{}
      }
    }

    input =
      [
        wire_request(1, "server/discover", %{}, capabilities),
        wire_request(2, "tools/list", %{}, capabilities),
        wire_request(3, "skills/list", %{}, capabilities),
        wire_request(
          4,
          "resources/read",
          %{"uri" => "ui://interop/dashboard"},
          capabilities
        )
      ]
      |> Enum.map_join("\n", &Jason.encode!/1)
      |> Kernel.<>("\n")

    responses =
      input
      |> capture_io(fn -> Stdio.run(server, principal: "wire-interop") end)
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Map.new(&{&1["id"], &1["result"]})

    assert %{
             "capabilities" => %{
               "extensions" => %{
                 @ui_extension => %{},
                 @skills_extension => %{}
               }
             }
           } = responses[1]

    assert [%{"_meta" => %{"ui" => %{"resourceUri" => "ui://interop/dashboard"}}}] =
             responses[2]["tools"]

    assert [%{"uri" => "skill://wire-workflow/SKILL.md", "resources" => [_]}] =
             responses[3]["skills"]

    assert [%{"mimeType" => @ui_mime, "text" => "<!doctype html>" <> _}] =
             responses[4]["contents"]
  end

  test "skill builders reject unsafe paths and invalid nested frontmatter without raising" do
    assert {:error, :invalid_skill_file_path} =
             API.skill_registrations("skill://safe/SKILL.md", %{
               frontmatter: %{name: "safe", description: "Use the safe workflow"},
               files: %{{:not, :a_path} => "content"}
             })

    assert {:error, :invalid_skill_frontmatter} =
             API.skill_registrations("skill://safe/SKILL.md", %{
               frontmatter: %{
                 name: "safe",
                 description: "Use the safe workflow",
                 future: %{{:not, :a_key} => "value"}
               }
             })

    assert {:error, :invalid_skill_frontmatter} =
             API.skill_registrations("skill://safe/SKILL.md", %{
               frontmatter: %{
                 name: "safe",
                 description: "Use the safe workflow",
                 metadata: %{"bad" => <<0xFF, 0xFE>>}
               }
             })
  end

  test "register_skill emits Agent Skills block-style YAML frontmatter compatible with reference parser semantics" do
    {:ok, server} = API.start_link([])
    uri = "skill://hostile-yaml/SKILL.md"

    frontmatter = %{
      "name" => "hostile-yaml",
      "description" => "Handle: colons, #comments, \"quotes\", 'apostrophes', and --- delimiters",
      "license" => "Apache-2.0",
      "compatibility" => "Line one\nLine two\n\nParagraph two",
      "allowed-tools" => "Bash(jq:*) Bash(git:*)",
      "metadata" => %{
        "author" => "operations-team",
        "version" => "1.0",
        "boolean_like" => "true",
        "null_like" => "null",
        "yes_like" => "yes",
        "date_like" => "2026-12-05",
        "trailing_dot_number" => "1.",
        "trailing_dot_exponent" => "1.e+5",
        "equals_indicator" => "=",
        "merge_indicator" => "<<",
        "empty" => "",
        "whitespace" => "  padded  ",
        "dash_start" => "- item",
        "flow_chars" => "{a: [1, 2]}",
        "anchor_tag" => "&anchor *alias !tag",
        "backslash" => "C:\\temp\\path",
        "delimiter_attack" => "before\n---\nname: spoofed\n----\nafter",
        "control_chars" => "crlf\r\ntab\tnul\u0000lsep\u2028psep\u2029",
        "multiline_trailing" => "first line\nsecond line\n",
        "multiline_indented" => "  indented first\nsecond line",
        "multiline_double_nl" => "ends with two\n\n",
        "key: with colon" => "colon-value",
        "key\nnewline" => "newline-key-value",
        "---" => "triple-dash-key",
        "true" => "reserved-key",
        "1.0" => "numeric-key",
        "#hash" => "hash-key"
      },
      "x-extra" => %{
        "flag" => true,
        "count" => 42,
        "ratio" => 1.5,
        "nothing" => nil,
        "tags" => [
          "plain",
          "needs: quote",
          "multi\nline",
          "  leading\nline"
        ],
        "steps" => [
          %{"action" => "inspect", "note" => "check --- safely"},
          %{"action" => "report", "nested" => %{"ok" => true}}
        ],
        "matrix" => [["a", "b"], ["c: d"]]
      }
    }

    body = "\n# Hostile YAML\n\n---\n\nHorizontal rule inside body.\n"

    assert :ok =
             API.register_skill(server, uri, %{
               frontmatter: frontmatter,
               body: body
             })

    capabilities = %{"extensions" => %{@skills_extension => %{}}}

    assert %{"result" => %{"skill" => %{"resources" => [manifest]}}} =
             request(server, "skills/get", %{"uri" => uri}, capabilities)

    assert %{"result" => %{"contents" => [%{"text" => skill_md}]}} =
             request(server, "resources/read", %{"uri" => uri}, capabilities)

    assert byte_size(skill_md) == manifest["size"]

    assert "sha256:" <> Base.encode16(:crypto.hash(:sha256, skill_md), case: :lower) ==
             manifest["digest"]

    # Must be block-style YAML, never one-line JSON.
    refute String.starts_with?(skill_md, "---\n{")
    assert String.starts_with?(skill_md, "---\nname: hostile-yaml\n")

    # Reference parser split semantics: `skills-ref` splits on literal "---" at most twice.
    assert [_, raw_frontmatter, raw_body] = String.split(skill_md, "---", parts: 3)
    refute String.contains?(raw_frontmatter, "---")
    assert String.trim(raw_body) == String.trim(body)

    # Strict block-style YAML parse matching skills-ref / strictyaml semantics.
    {parsed, parsed_body} = parse_reference_frontmatter!(skill_md)
    assert parsed_body == String.trim(body)

    assert parsed["name"] == frontmatter["name"]
    assert parsed["description"] == frontmatter["description"]
    assert parsed["license"] == frontmatter["license"]
    assert parsed["compatibility"] == frontmatter["compatibility"]
    assert parsed["allowed-tools"] == frontmatter["allowed-tools"]
    assert parsed["metadata"] == frontmatter["metadata"]
    assert parsed["x-extra"]["flag"] == "true"
    assert parsed["x-extra"]["count"] == "42"
    assert parsed["x-extra"]["ratio"] == "1.5"
    assert parsed["x-extra"]["nothing"] == "null"
    assert parsed["x-extra"]["tags"] == frontmatter["x-extra"]["tags"]

    assert parsed["x-extra"]["steps"] == [
             %{"action" => "inspect", "note" => "check --- safely"},
             %{"action" => "report", "nested" => %{"ok" => "true"}}
           ]

    assert parsed["x-extra"]["matrix"] == frontmatter["x-extra"]["matrix"]
  end

  test "register_skill rejects empty collections rather than emitting them as null" do
    for {field, value} <- [{"metadata", %{}}, {"x-tags", []}] do
      assert {:error, :invalid_skill_frontmatter} =
               API.skill_registrations("skill://empty-meta/SKILL.md", %{
                 frontmatter: %{
                   "name" => "empty-meta",
                   "description" => "Skill with an empty collection",
                   field => value
                 },
                 body: "\n# Body\n"
               })
    end

    assert {:error, :invalid_skill_frontmatter} =
             API.skill_registrations("skill://nested-empty/SKILL.md", %{
               frontmatter: %{
                 "name" => "nested-empty",
                 "description" => "Skill with a nested empty collection",
                 "x-extra" => %{"items" => [%{}]}
               },
               body: "\n# Body\n"
             })
  end

  @tag :yaml_interop
  test "generated frontmatter round-trips through a real YAML parser" do
    python = System.find_executable("python3") || System.find_executable("python")
    required? = System.get_env("ATTESTO_REQUIRE_YAML_INTEROP") in ["1", "true"]

    parser_available? =
      is_binary(python) and
        match?({_output, 0}, System.cmd(python, ["-c", "import yaml"], stderr_to_stdout: true))

    if required? or parser_available? do
      assert is_binary(python), "ATTESTO_REQUIRE_YAML_INTEROP requires Python"

      {:ok, server} = API.start_link([])
      uri = "skill://yaml-interop/SKILL.md"

      frontmatter = %{
        "name" => "yaml-interop",
        "description" => "Round-trip through PyYAML",
        "x-edge" => %{
          "trailing-dot" => "1.",
          "trailing-dot-exponent" => "1.e+5",
          "trailing-dot-unsigned-exponent" => "1.e5",
          "large-float" => 1.0e20,
          "equals" => "=",
          "merge" => "<<",
          "multiline" => "one\ntwo",
          "key: with colon" => "value"
        }
      }

      assert :ok =
               API.register_skill(server, uri, %{frontmatter: frontmatter, body: "\n# Body\n"})

      capabilities = %{"extensions" => %{@skills_extension => %{}}}

      assert %{"result" => %{"contents" => [%{"text" => skill_md}]}} =
               request(server, "resources/read", %{"uri" => uri}, capabilities)

      script = """
      import base64, json, sys, yaml
      content = base64.b64decode(sys.argv[1]).decode("utf-8")
      frontmatter = content.split("---", 2)[1]
      print(json.dumps(yaml.safe_load(frontmatter), sort_keys=True, separators=(",", ":")))
      """

      {encoded, status} =
        System.cmd(python, ["-c", script, Base.encode64(skill_md)], stderr_to_stdout: true)

      assert status == 0, encoded
      assert Jason.decode!(encoded) == frontmatter
    else
      assert required? == false
    end
  end

  test "skill frontmatter rejects structs, excessive depth, oversized keys, and YAML noncharacters" do
    base = %{
      "name" => "bounded-frontmatter",
      "description" => "Exercise frontmatter bounds"
    }

    invalid_frontmatter = [
      Map.put(base, "x-extra", URI.parse("https://example.test")),
      Map.put(base, "x-extra", Enum.reduce(1..40, "leaf", &%{"level-#{&1}" => &2})),
      Map.put(base, String.duplicate("k", 1_025), "value"),
      Map.put(base, "x-extra", "before\uFFFEafter"),
      Map.put(base, "x-extra", "before\uFFFFafter")
    ]

    for frontmatter <- invalid_frontmatter do
      assert {:error, :invalid_skill_frontmatter} =
               API.skill_registrations("skill://bounded-frontmatter/SKILL.md", %{
                 frontmatter: frontmatter,
                 body: "\n# Body\n"
               })
    end
  end

  test "direct invalid skill registration returns an error without terminating the server" do
    {:ok, server} = API.start_link([])
    uri = "skill://direct-invalid/SKILL.md"

    assert {:error, _reason} =
             API.register(server, :skill, uri, %{
               identity: uri,
               uri: uri,
               frontmatter: URI.parse("https://example.test"),
               resources: []
             })

    assert Process.alive?(server)
    assert API.snapshot(server).skill == %{}
  end

  # Mirrors agentskills `skills_ref.parser.parse_frontmatter` (strictyaml):
  # 1. Must start with "---" and split cleanly on "---" into 3 parts.
  # 2. Disallows flow collections ({}, []), tags (!), anchors/aliases (&, *),
  #    duplicate mapping keys, and inconsistent child mapping indentation.
  # 3. Preserves all scalars as strings (strictyaml default schema).
  defp parse_reference_frontmatter!(content) do
    unless String.starts_with?(content, "---") do
      flunk("SKILL.md must start with ---")
    end

    parts = String.split(content, "---", parts: 3)

    unless length(parts) == 3 do
      flunk("SKILL.md frontmatter not properly closed with ---")
    end

    [_, frontmatter_str, body] = parts

    lines =
      frontmatter_str
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reject(fn {line, _no} -> line == "" end)

    {parsed, []} = parse_yaml_block_mapping!(lines, 0)
    assert is_map(parsed)
    {parsed, String.trim(body)}
  end

  defp parse_yaml_block_mapping!(lines, indent) do
    {map, rest, _child_indent} = parse_yaml_mapping_entries!(lines, indent, %{}, nil)
    {map, rest}
  end

  defp parse_yaml_mapping_entries!([], _indent, acc, child_indent), do: {acc, [], child_indent}

  defp parse_yaml_mapping_entries!([{line, line_no} | rest] = all, indent, acc, child_indent) do
    line_indent = leading_spaces(line)

    cond do
      line_indent < indent ->
        {acc, all, child_indent}

      line_indent > indent ->
        flunk("inconsistent mapping indentation on line #{line_no}: #{inspect(line)}")

      true ->
        content = binary_part(line, indent, byte_size(line) - indent)
        {key, after_colon} = split_yaml_mapping_entry!(content, line_no)

        if Map.has_key?(acc, key) do
          flunk("duplicate YAML mapping key #{inspect(key)} on line #{line_no}")
        end

        {value, next_rest, next_child_indent} =
          parse_yaml_mapping_value!(after_colon, rest, indent, line_no, child_indent)

        parse_yaml_mapping_entries!(
          next_rest,
          indent,
          Map.put(acc, key, value),
          next_child_indent
        )
    end
  end

  defp parse_yaml_mapping_value!("", rest, indent, _line_no, child_indent) do
    case rest do
      [{next_line, next_no} | _] ->
        next_indent = leading_spaces(next_line)

        if next_indent > indent do
          trimmed = binary_part(next_line, next_indent, byte_size(next_line) - next_indent)

          if trimmed == "-" or String.starts_with?(trimmed, "- ") do
            {seq, after_seq} = parse_yaml_block_sequence!(rest, next_indent)
            {seq, after_seq, child_indent}
          else
            if child_indent != nil and child_indent != next_indent do
              flunk("inconsistent child mapping indentation on line #{next_no}")
            end

            {nested, after_nested} = parse_yaml_block_mapping!(rest, next_indent)
            {nested, after_nested, next_indent}
          end
        else
          {"", rest, child_indent}
        end

      [] ->
        {"", [], child_indent}
    end
  end

  defp parse_yaml_mapping_value!(raw_value, rest, indent, line_no, child_indent) do
    case parse_block_literal_header(raw_value) do
      {:ok, explicit_indent, chomp} ->
        {value, after_block} = parse_yaml_block_literal!(rest, indent, explicit_indent, chomp)
        {value, after_block, child_indent}

      :error ->
        {parse_yaml_inline_scalar!(raw_value, line_no), rest, child_indent}
    end
  end

  defp parse_yaml_block_sequence!(lines, indent) do
    parse_yaml_sequence_items!(lines, indent, [])
  end

  defp parse_yaml_sequence_items!([], _indent, acc), do: {Enum.reverse(acc), []}

  defp parse_yaml_sequence_items!([{line, line_no} | rest] = all, indent, acc) do
    line_indent = leading_spaces(line)

    cond do
      line_indent < indent ->
        {Enum.reverse(acc), all}

      line_indent > indent ->
        flunk("inconsistent sequence indentation on line #{line_no}: #{inspect(line)}")

      true ->
        content = binary_part(line, indent, byte_size(line) - indent)

        cond do
          content == "-" ->
            case rest do
              [{next_line, _} | _] ->
                next_indent = leading_spaces(next_line)

                if next_indent > indent do
                  next_trimmed =
                    binary_part(next_line, next_indent, byte_size(next_line) - next_indent)

                  if next_trimmed == "-" or String.starts_with?(next_trimmed, "- ") do
                    {nested_seq, after_seq} = parse_yaml_block_sequence!(rest, next_indent)
                    parse_yaml_sequence_items!(after_seq, indent, [nested_seq | acc])
                  else
                    {nested_map, after_map} = parse_yaml_block_mapping!(rest, next_indent)
                    parse_yaml_sequence_items!(after_map, indent, [nested_map | acc])
                  end
                else
                  parse_yaml_sequence_items!(rest, indent, ["" | acc])
                end

              [] ->
                parse_yaml_sequence_items!([], indent, ["" | acc])
            end

          String.starts_with?(content, "- ") ->
            item_str = binary_part(content, 2, byte_size(content) - 2)
            item_indent = indent + 2

            cond do
              match?({:ok, _, _}, parse_block_literal_header(item_str)) ->
                {:ok, explicit_indent, chomp} = parse_block_literal_header(item_str)

                {value, after_block} =
                  parse_yaml_block_literal!(rest, indent, explicit_indent, chomp)

                parse_yaml_sequence_items!(after_block, indent, [value | acc])

              inline_mapping_entry?(item_str) ->
                virtual_first = {String.duplicate(" ", item_indent) <> item_str, line_no}

                {nested_map, after_map} =
                  parse_yaml_block_mapping!([virtual_first | rest], item_indent)

                parse_yaml_sequence_items!(after_map, indent, [nested_map | acc])

              true ->
                value = parse_yaml_inline_scalar!(item_str, line_no)
                parse_yaml_sequence_items!(rest, indent, [value | acc])
            end

          true ->
            flunk("expected sequence item on line #{line_no}: #{inspect(line)}")
        end
    end
  end

  defp parse_block_literal_header(raw) do
    case Regex.run(~r/\A\|([1-9])?([-+])?\z/, raw) do
      [_full] -> {:ok, nil, :clip}
      [_full, "", "-"] -> {:ok, nil, :strip}
      [_full, "", "+"] -> {:ok, nil, :keep}
      [_full, digits] -> {:ok, String.to_integer(digits), :clip}
      [_full, digits, "-"] -> {:ok, String.to_integer(digits), :strip}
      [_full, digits, "+"] -> {:ok, String.to_integer(digits), :keep}
      _ -> :error
    end
  end

  defp parse_yaml_block_literal!(rest, parent_indent, explicit_indent, chomp) do
    # Reconstruct blank lines using line-number gaps from the original split.
    {block_lines, remaining, content_indent} =
      collect_block_literal_lines(rest, parent_indent, explicit_indent, nil, nil, [])

    text =
      block_lines
      |> Enum.reverse()
      |> Enum.map_join("\n", fn
        "" -> ""
        line -> binary_part(line, content_indent, byte_size(line) - content_indent)
      end)

    final =
      case chomp do
        :strip -> text
        :clip -> text <> "\n"
        :keep -> text <> "\n"
      end

    {final, remaining}
  end

  defp collect_block_literal_lines([], _parent_indent, _explicit, content_indent, _prev_no, acc) do
    {acc, [], content_indent || 0}
  end

  defp collect_block_literal_lines(
         [{line, line_no} | rest] = all,
         parent_indent,
         explicit_indent,
         content_indent,
         prev_no,
         acc
       ) do
    line_indent = leading_spaces(line)

    effective_indent =
      cond do
        content_indent != nil -> content_indent
        explicit_indent != nil -> parent_indent + explicit_indent
        line_indent > parent_indent -> line_indent
        true -> nil
      end

    if effective_indent != nil and line_indent >= effective_indent do
      blank_gap =
        if prev_no != nil and line_no > prev_no + 1 do
          List.duplicate("", line_no - prev_no - 1)
        else
          []
        end

      collect_block_literal_lines(
        rest,
        parent_indent,
        explicit_indent,
        effective_indent,
        line_no,
        [line | blank_gap ++ acc]
      )
    else
      {acc, all, effective_indent || 0}
    end
  end

  defp inline_mapping_entry?(str) do
    if String.starts_with?(str, "\"") do
      case parse_double_quoted_prefix(str) do
        {:ok, _key, ":" <> rest} -> rest == "" or String.starts_with?(rest, " ")
        _ -> false
      end
    else
      case String.split(str, ":", parts: 2) do
        [key, rest] when key != "" -> rest == "" or String.starts_with?(rest, " ")
        _ -> false
      end
    end
  end

  defp split_yaml_mapping_entry!(content, line_no) do
    if String.starts_with?(content, "\"") do
      case parse_double_quoted_prefix(content) do
        {:ok, key, ":"} -> {key, ""}
        {:ok, key, ": " <> value} -> {key, value}
        _ -> flunk("malformed quoted mapping key on line #{line_no}: #{inspect(content)}")
      end
    else
      case String.split(content, ":", parts: 2) do
        [key, ""] ->
          assert_no_strictyaml_forbidden_plain!(key, line_no)
          {key, ""}

        [key, " " <> value] ->
          assert_no_strictyaml_forbidden_plain!(key, line_no)
          {key, value}

        _ ->
          flunk("malformed mapping entry on line #{line_no}: #{inspect(content)}")
      end
    end
  end

  defp parse_yaml_inline_scalar!(raw, line_no) do
    cond do
      String.starts_with?(raw, "\"") ->
        case parse_double_quoted_prefix(raw) do
          {:ok, value, ""} -> value
          _ -> flunk("malformed double-quoted scalar on line #{line_no}: #{inspect(raw)}")
        end

      String.starts_with?(raw, ["{", "[", "!", "&", "*"]) ->
        flunk("disallowed strictyaml token on line #{line_no}: #{inspect(raw)}")

      true ->
        assert_no_strictyaml_forbidden_plain!(raw, line_no)
        raw
    end
  end

  defp assert_no_strictyaml_forbidden_plain!(raw, line_no) do
    if String.contains?(raw, [": ", " #"]) or String.ends_with?(raw, ":") do
      flunk("ambiguous plain scalar on line #{line_no}: #{inspect(raw)}")
    end
  end

  defp parse_double_quoted_prefix("\"" <> rest), do: decode_yaml_dq(rest, [])
  defp parse_double_quoted_prefix(_), do: :error

  defp decode_yaml_dq("", _acc), do: :error

  defp decode_yaml_dq("\"" <> rest, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp decode_yaml_dq("\\\\" <> rest, acc), do: decode_yaml_dq(rest, ["\\" | acc])
  defp decode_yaml_dq("\\\"" <> rest, acc), do: decode_yaml_dq(rest, ["\"" | acc])
  defp decode_yaml_dq("\\n" <> rest, acc), do: decode_yaml_dq(rest, ["\n" | acc])
  defp decode_yaml_dq("\\r" <> rest, acc), do: decode_yaml_dq(rest, ["\r" | acc])
  defp decode_yaml_dq("\\t" <> rest, acc), do: decode_yaml_dq(rest, ["\t" | acc])
  defp decode_yaml_dq("\\b" <> rest, acc), do: decode_yaml_dq(rest, ["\b" | acc])
  defp decode_yaml_dq("\\f" <> rest, acc), do: decode_yaml_dq(rest, ["\f" | acc])

  defp decode_yaml_dq(<<"\\u", hex::binary-size(4), rest::binary>>, acc) do
    case Integer.parse(hex, 16) do
      {cp, ""} -> decode_yaml_dq(rest, [<<cp::utf8>> | acc])
      _ -> :error
    end
  end

  defp decode_yaml_dq("\\" <> _rest, _acc), do: :error

  defp decode_yaml_dq(<<cp::utf8, rest::binary>>, acc),
    do: decode_yaml_dq(rest, [<<cp::utf8>> | acc])

  defp leading_spaces(line), do: byte_size(line) - byte_size(String.trim_leading(line, " "))

  defp request(server, method, params, client_capabilities) do
    params =
      Map.put(params, "_meta", %{
        "io.modelcontextprotocol/protocolVersion" => @modern,
        "io.modelcontextprotocol/clientCapabilities" => client_capabilities
      })

    {1, response} =
      API.dispatch(
        server,
        %{kind: :request, id: 1, method: method, params: params},
        %{principal: "owner"},
        version: @modern
      )

    response
  end

  defp legacy_request(server, session_id, method, params) do
    {1, response} =
      API.dispatch(
        server,
        %{kind: :request, id: 1, method: method, params: params},
        %{principal: "owner", session_id: session_id},
        version: @legacy
      )

    response
  end

  defp wire_request(id, method, params, capabilities) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" =>
        Map.put(params, "_meta", %{
          "io.modelcontextprotocol/protocolVersion" => @modern,
          "io.modelcontextprotocol/clientInfo" => %{"name" => "wire-test", "version" => "1"},
          "io.modelcontextprotocol/clientCapabilities" => capabilities
        })
    }
  end
end
