defmodule AttestoMCP.Server.MixProject do
  use Mix.Project

  @version "3.22.0"
  @source_url "https://github.com/XukuLLC/attesto_mcp_server"

  def project do
    [
      app: :attesto_mcp_server,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      build_embedded: true,
      deps: deps(),
      description: "Authenticated Attesto-native MCP server with HTTP and stdio transports",
      source_url: @source_url,
      homepage_url: @source_url,
      package: package(),
      docs: docs(),
      aliases: aliases(),
      dialyzer: [plt_add_apps: [:mix]],
      test_coverage: [
        output: System.get_env("MIX_COVERAGE_OUTPUT", "cover"),
        summary: [threshold: 75]
      ],
      test_ignore_filters: [&String.starts_with?(&1, "test/support/")]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto], mod: {AttestoMCP.Server.Application, []}]
  end

  defp deps do
    [
      attesto_dep(),
      attesto_mcp_dep(),
      # Security floor only: this package makes no JOSE calls of its own, but
      # every AttestoMCP release it admits verifies tokens through JOSE.
      {:jose, ">= 1.11.13 and < 2.0.0"},
      {:plug, ">= 1.21.0 and < 2.0.0"},
      {:jason, ">= 1.4.1 and < 2.0.0"},
      {:jsv, "~> 0.28.0"},
      # EEF-CVE-2026-117678: require idna's fix for overlong Punycode labels.
      {:idna, "~> 8.0"},
      {:telemetry, "~> 1.2"},
      # Optional: only needed by AttestoMCP.Server.SessionStore.Ecto. ETS is
      # the built-in default, so non-Ecto consumers do not pull persistence
      # dependencies into their runtime closure. 3.14.3 fixes CVE-2026-118391
      # (unbounded query cache growth from interpolated JSON paths and splice
      # lists).
      {:ecto, ">= 3.14.3 and < 4.0.0", optional: true},
      # Optional floor only: lib/ makes no direct DBConnection calls (it only
      # matches the exception struct module name in Phoenix helpers); host
      # applications reach db_connection through Ecto SQL adapters. 2.10.3 is a
      # hardening release for CVE-2026-133555 per its CHANGELOG.
      {:db_connection, ">= 2.10.3", optional: true},
      # Test-only SQL backend for the optional Ecto session-store tests. Host
      # applications supply ecto_sql and their own database driver.
      {:ecto_sql, "~> 3.10", only: :test},
      {:postgrex, ">= 0.23.1 and < 1.0.0", only: :test},
      {:igniter, ">= 0.6.0 and < 0.8.1 or >= 0.8.4 and < 1.0.0", optional: true, runtime: false},
      {:mint, ">= 1.12.2 and < 2.0.0", optional: true},
      {:bandit, ">= 1.16.0 and < 2.0.0", override: true, only: [:dev, :test], runtime: false},
      {:phoenix, "~> 1.7.26 or >= 1.8.19 and < 2.0.0", only: :test, runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: :dev, runtime: false}
    ]
  end

  # The server uses Attesto's core URI, claim, token, and telemetry helpers
  # directly. Keep that dependency explicit, and permit coordinated source
  # testing only when the caller opts in. Package tasks always resolve the Hex
  # requirement so a sibling checkout cannot leak into package metadata.
  defp attesto_dep do
    local_path = Path.expand("../attesto", __DIR__)

    if System.get_env("ATTESTO_PATH") in ~w(1 true) and source_checkout?(local_path) and
         not release_task?() do
      {:attesto, path: local_path, override: true}
    else
      {:attesto, ">= 2.44.0 and < 3.0.0"}
    end
  end

  # Opt in explicitly for source-linked Attesto-family development. Package
  # and publish tasks always resolve the Hex range, even if an
  # inherited shell environment still carries the development opt-in.
  defp attesto_mcp_dep do
    local_path =
      System.get_env("ATTESTO_MCP_SOURCE_PATH")
      |> case do
        path when is_binary(path) and path != "" -> Path.expand(path, __DIR__)
        _ -> nil
      end

    if release_task?() do
      hex_attesto_mcp_dep()
    else
      if System.get_env("ATTESTO_MCP_PATH") in ~w(1 true) do
        cond do
          source_checkout?(__DIR__) and source_checkout?(local_path) ->
            {:attesto_mcp, path: local_path, override: true}

          source_checkout?(__DIR__) ->
            Mix.raise("ATTESTO_MCP_PATH requires an explicit AttestoMCP source checkout")

          true ->
            hex_attesto_mcp_dep()
        end
      else
        hex_attesto_mcp_dep()
      end
    end
  end

  defp hex_attesto_mcp_dep, do: {:attesto_mcp, ">= 2.17.1 and < 3.0.0"}

  defp source_checkout?(path) when is_binary(path) do
    marker = Path.join(path, ".git")
    File.dir?(marker) or File.regular?(marker)
  end

  defp source_checkout?(_path), do: false

  defp release_task? do
    Enum.any?(System.argv(), &(&1 in ["hex.build", "hex.publish"]))
  end

  defp package do
    [
      name: "attesto_mcp_server",
      licenses: ["Apache-2.0"],
      links: %{
        "Changelog" => "https://hexdocs.pm/attesto_mcp_server/changelog.html",
        "Documentation" => "https://hexdocs.pm/attesto_mcp_server",
        "GitHub" => @source_url
      },
      # Keep generated consumer dependencies/build output and local coverage
      # artifacts out of the archive while retaining the runnable example.
      files:
        ~w(lib config test fixtures/*/*.exs fixtures/*/*.ex fixtures/*/config/*.exs fixtures/*/lib/**/*.ex fixtures/*/test/**/*.exs examples/bandit.exs examples/stdio.exs examples/conformance_server.exs examples/attesto_mcp_server.livemd scripts examples/consumer/mix.exs examples/consumer/lib examples/consumer/README.md docs LICENSE README.md CONFORMANCE.md CHANGELOG.md CONTRIBUTING.md SECURITY.md .formatter.exs mix.exs)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md",
        "docs/setup.md",
        "examples/attesto_mcp_server.livemd",
        "docs/phoenix.md",
        "docs/http.md",
        "docs/registration.md",
        "docs/authorization.md",
        "docs/testing.md",
        "docs/interactive.md",
        "docs/extensions.md",
        "docs/events.md",
        "docs/presentation.md",
        "docs/operations.md",
        "docs/protocol.md",
        "docs/migration.md",
        "CHANGELOG.md",
        "SECURITY.md",
        "CONFORMANCE.md",
        "docs/conformance.md",
        "docs/sbom.md",
        "CONTRIBUTING.md"
      ],
      groups_for_extras: [
        "Getting started": ["README.md", "docs/setup.md", "examples/attesto_mcp_server.livemd"],
        Transports: ["docs/phoenix.md", "docs/http.md", "docs/protocol.md"],
        "Building a server": [
          "docs/registration.md",
          "docs/authorization.md",
          "docs/testing.md",
          "docs/interactive.md",
          "docs/extensions.md",
          "docs/events.md",
          "docs/presentation.md"
        ],
        Operations: ["docs/operations.md", "SECURITY.md", "docs/sbom.md"],
        Upgrading: ["docs/migration.md", "CHANGELOG.md"],
        Reference: ["CONFORMANCE.md", "docs/conformance.md", "CONTRIBUTING.md"]
      ]
    ]
  end

  defp aliases do
    [
      "test.all": [
        "format --check-formatted",
        "compile --warnings-as-errors",
        &test_with_coverage/1,
        "dialyzer",
        &build_unpacked/1,
        &audit_hex/1
      ]
    ]
  end

  defp test_with_coverage(_args) do
    run_command!(
      "MIX_ENV=test mix do compile --warnings-as-errors + test --cover --warnings-as-errors",
      "coverage test"
    )
  end

  defp build_unpacked(_args) do
    output = Path.join(Mix.Project.build_path(), "hex_unpacked")
    File.rm_rf!(output)
    run_command!("mix hex.build --unpack -o #{output}", "package build")
    File.rm_rf!(output)
  end

  defp audit_hex(_args), do: run_command!("mix hex.audit", "Hex audit")

  defp run_command!(command, label) do
    case Mix.shell().cmd(command) do
      0 -> :ok
      status -> Mix.raise("#{label} command failed with status #{status}")
    end
  end
end
