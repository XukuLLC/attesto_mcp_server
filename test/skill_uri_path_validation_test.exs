defmodule AttestoMCP.Server.SkillURIPathValidationTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server.API

  @valid_frontmatter %{
    name: "ok-name",
    description: "Valid skill for URI and path tests"
  }

  test "accepts skill:// URIs and normal supporting file paths" do
    for uri <- [
          "skill://ok-name/SKILL.md",
          "skill://org/ok-name/SKILL.md"
        ] do
      assert {:ok, registrations} =
               API.skill_registrations(uri, %{
                 frontmatter: @valid_frontmatter,
                 body: "\n# Body\n",
                 files: %{
                   "references/TOOLS.md" => "# Tools\n",
                   "config.md" => "ok",
                   "console/null.md" => "ok"
                 }
               })

      assert length(registrations) == 5
    end
  end

  test "refuses non-skill:// URI schemes and malformed skill:// roots" do
    for bad_uri <- [
          "file:///etc/ok-name/SKILL.md",
          "https://example.test/ok-name/SKILL.md",
          "http://example.test/ok-name/SKILL.md",
          "urn:skills/ok-name/SKILL.md",
          "/ok-name/SKILL.md",
          "SKILL://ok-name/SKILL.md",
          "skill:ok-name/SKILL.md",
          "skill:///ok-name/SKILL.md",
          "skill://a//ok-name/SKILL.md",
          "skill://a/./ok-name/SKILL.md"
        ] do
      assert {:error, :invalid_skill_uri} =
               API.skill_registrations(bad_uri, %{
                 frontmatter: @valid_frontmatter,
                 body: "\n# Body\n"
               }),
             "expected #{inspect(bad_uri)} to be refused"

      assert_raise ArgumentError, fn ->
        API.skill_registrations!(bad_uri, %{
          frontmatter: @valid_frontmatter,
          body: "\n# Body\n"
        })
      end
    end
  end

  test "refuses direct :skill registrations with non-skill:// URI or unsafe manifest paths" do
    {:ok, server} = API.start_link([])

    on_exit(fn ->
      if Process.alive?(server) do
        try do
          GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    digest = "sha256:" <> String.duplicate("a", 64)

    assert {:error, :invalid_skill_uri} =
             AttestoMCP.Server.register(
               server,
               :skill,
               "https://example.test/ok-name/SKILL.md",
               %{
                 frontmatter: @valid_frontmatter,
                 resources: [
                   %{
                     "uri" => "https://example.test/ok-name/SKILL.md",
                     "digest" => digest,
                     "size" => 10
                   }
                 ]
               }
             )

    for bad_rel <- ["%2e%2e/x.md", "a%2Fb.md", "C:/x.md", "refs/CON.md", "NUL"] do
      assert {:error, {:invalid_definition, :resources}} =
               AttestoMCP.Server.register(server, :skill, "skill://ok-name/SKILL.md", %{
                 frontmatter: @valid_frontmatter,
                 resources: [
                   %{"uri" => "skill://ok-name/SKILL.md", "digest" => digest, "size" => 10},
                   %{
                     "uri" => "skill://ok-name/" <> bad_rel,
                     "digest" => digest,
                     "size" => 10
                   }
                 ]
               }),
             "expected manifest relative path #{inspect(bad_rel)} to be refused"
    end
  end

  test "refuses skill file paths with percent-encoded dot/slash, backslashes, drive letters, or Windows device names" do
    bad_paths = [
      "%2e%2e/x",
      "%2E%2E/x",
      "a%2e%2e/b",
      "refs/a%2Emd",
      "a%2fb",
      "a%2Fb",
      "refs/sub%2ffile.md",
      "a\\b.md",
      "refs\\sub\\a.md",
      "C:/x.md",
      "c:/x.md",
      "D:file.md",
      "refs/C:/x.md",
      "CON",
      "con",
      "CON.md",
      "refs/prn.txt",
      "refs/AUX.tar.gz",
      "NUL",
      "refs/nul.md",
      "COM1",
      "com9.txt",
      "LPT1",
      "refs/lpt9.json",
      "CON /a.md"
    ]

    for bad_path <- bad_paths do
      assert {:error, :invalid_skill_file_path} =
               API.skill_registrations("skill://ok-name/SKILL.md", %{
                 frontmatter: @valid_frontmatter,
                 body: "\n# Body\n",
                 files: %{bad_path => "content"}
               }),
             "expected file path #{inspect(bad_path)} to be refused"
    end
  end
end
