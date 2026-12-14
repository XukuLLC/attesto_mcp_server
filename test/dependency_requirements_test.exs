defmodule AttestoMCP.Server.DependencyRequirementsTest do
  use ExUnit.Case, async: true

  # AttestoMCP 2.14.0 carries the DPoP-only mount policy through prepared
  # authentication, scope challenges, and protected-resource metadata; 2.15.0
  # enforces narrowed DPoP algorithms and keeps derived metadata on the mount's policy.
  test "AttestoMCP requires the 2.15 floor and stays on the 2.x line" do
    case dependency!(:attesto_mcp) do
      {:attesto_mcp, requirement} when is_binary(requirement) ->
        for version <- ~w(2.15.0 2.99.0) do
          assert Version.match?(version, requirement),
                 "expected #{inspect(requirement)} to admit #{version}"
        end

        refused =
          ~w(1.3.0 1.99.0 2.0.0 2.4.0 2.5.0 2.6.0 2.6.99 2.7.0 2.7.99) ++
            ~w(2.8.0 2.8.99 2.9.0 2.9.99 2.10.0 2.10.1 2.10.99 2.11.0 2.11.1 2.11.99 2.12.0 2.12.1 2.13.0 2.13.99 2.14.0 2.14.99 3.0.0)

        for version <- refused do
          refute Version.match?(version, requirement),
                 "expected #{inspect(requirement)} to reject #{version}"
        end

      {:attesto_mcp, opts} when is_list(opts) ->
        assert opts[:path], "expected the explicit source-development dependency"
    end
  end

  test "Attesto requires the 2.39 floor and stays on the 2.x line" do
    case dependency!(:attesto) do
      {:attesto, requirement} when is_binary(requirement) ->
        for version <- ~w(2.39.0 2.99.0) do
          assert Version.match?(version, requirement),
                 "expected #{inspect(requirement)} to admit #{version}"
        end

        for version <- ~w(2.36.0 2.36.99 2.37.0 2.38.0 2.38.99 3.0.0) do
          refute Version.match?(version, requirement),
                 "expected #{inspect(requirement)} to reject #{version}"
        end

      {:attesto, opts} when is_list(opts) ->
        assert opts[:path], "expected the explicit source-development dependency"
    end
  end

  test "Ecto admits the patched floor and rejects the next major" do
    {:ecto, requirement, opts} = dependency!(:ecto)
    assert opts[:optional]

    for version <- ~w(3.14.3 3.99.0) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(3.10.0 3.13.5 3.14.2 4.0.0) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  test "db_connection optional floor constrains hosts to 2.10.3 or later" do
    {:db_connection, requirement, opts} = dependency!(:db_connection)
    assert opts[:optional]
    refute Keyword.has_key?(opts, :only)

    for version <- ~w(2.10.3 2.99.0 3.0.0) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(2.9.0 2.10.0 2.10.2) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  test "JOSE admits the patched floor and rejects the next major" do
    {:jose, requirement} = dependency!(:jose)

    for version <- ~w(1.11.13 1.99.0) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(1.11.12 2.0.0) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  test "JSV requires 0.28.0 and stays on the 0.28 line" do
    {:jsv, requirement} = dependency!(:jsv)

    for version <- ~w(0.28.0 0.28.99) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(0.27.0 0.29.0) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  test "idna requires the patched floor and stays on the 8.x line" do
    {:idna, requirement} = dependency!(:idna)

    for version <- ~w(8.0.0 8.99.0) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(7.1.0 9.0.0) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  test "Bandit requires the 1.16.0 floor and stays on the 1.x line" do
    {:bandit, requirement, opts} = dependency!(:bandit)
    assert opts[:only] == [:dev, :test]

    for version <- ~w(1.16.0 1.99.0) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(1.6.0 1.14.0 1.14.1 1.15.0 2.0.0) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  test "Jason requires the 1.4.1 floor and stays on the 1.x line" do
    {:jason, requirement} = dependency!(:jason)

    for version <- ~w(1.4.1 1.4.5 1.99.0) do
      assert Version.match?(version, requirement),
             "expected #{inspect(requirement)} to admit #{version}"
    end

    for version <- ~w(1.3.0 1.4.0 2.0.0) do
      refute Version.match?(version, requirement),
             "expected #{inspect(requirement)} to reject #{version}"
    end
  end

  defp dependency!(app) do
    AttestoMCP.Server.MixProject.project()
    |> Keyword.fetch!(:deps)
    |> Enum.find(&(elem(&1, 0) == app))
  end
end
