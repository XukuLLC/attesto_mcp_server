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
    uri = "skill://enaia-workflows/SKILL.md"

    assert :ok =
             API.register_skill(server, uri, %{
               frontmatter: %{
                 name: "enaia-workflows",
                 description: "Use Enaia tools for commercial real estate workflows",
                 metadata: %{owner: "enaia"}
               },
               body: "\n# Enaia workflows\n\nRead `references/TOOLS.md` when selecting a tool.\n",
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
                     "name" => "enaia-workflows",
                     "metadata" => %{"owner" => "enaia"}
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

    assert skill_md =~ "# Enaia workflows"

    supporting_uri = "skill://enaia-workflows/references/TOOLS.md"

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
  end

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
