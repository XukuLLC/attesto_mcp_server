defmodule AttestoMCP.Server.WWWAuthenticateTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server.WWWAuthenticate

  test "extracts scope regardless of parameter position" do
    first =
      ~s(DPoP scope="mcp:tools:call", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", algs="ES256 ES384")

    middle =
      ~s(DPoP resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:tools:call reports:read", algs="ES256 ES384")

    last =
      ~s(Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:tools:call")

    assert WWWAuthenticate.param(first, "scope") == {:ok, "mcp:tools:call"}
    assert WWWAuthenticate.param(middle, "scope") == {:ok, "mcp:tools:call reports:read"}
    assert WWWAuthenticate.param(last, "scope") == {:ok, "mcp:tools:call"}
  end

  test "ignores scope substrings inside another quoted parameter value" do
    in_resource_metadata =
      ~s(DPoP resource_metadata="https://mcp.example.com/meta?hint=, scope=\\"x\\"", algs="ES256")

    in_error_description =
      ~s(DPoP error="invalid_token", error_description="missing token, scope=\\"x\\"", algs="ES256")

    in_description_unquoted =
      ~s(DPoP error="invalid_token", error_description="missing token, scope=x", algs="ES256")

    followed_by_real_scope =
      ~s(DPoP error_description="bad \\"token\\", scope=\\"x\\"", scope="real:scope", algs="ES256")

    assert WWWAuthenticate.param(in_resource_metadata, "scope") == :error
    assert WWWAuthenticate.param(in_error_description, "scope") == :error
    assert WWWAuthenticate.param(in_description_unquoted, "scope") == :error
    assert WWWAuthenticate.param(followed_by_real_scope, "scope") == {:ok, "real:scope"}

    assert WWWAuthenticate.parse_challenge(in_resource_metadata) ==
             {:ok,
              {"DPoP",
               [
                 {"resource_metadata", ~s(https://mcp.example.com/meta?hint=, scope="x")},
                 {"algs", "ES256"}
               ]}}
  end

  test "handles RFC 9110 quoted-pair escapes, token values, BWS, and case-insensitive names" do
    trailing_escaped_backslash =
      ~s(DPoP error_description="trailing\\\\", scope="after:backslash", algs="ES256")

    escaped_backslash_then_quote =
      ~s(DPoP error_description="stay\\\\\\", scope=\\"x\\"", algs="ES256")

    token_value_and_case =
      ~s(DPoP resource_metadata = "https://mcp.example.com/meta" , , SCOPE = reports.read , algs = "ES256")

    assert WWWAuthenticate.param(trailing_escaped_backslash, "scope") == {:ok, "after:backslash"}
    assert WWWAuthenticate.param(escaped_backslash_then_quote, "scope") == :error
    assert WWWAuthenticate.param(token_value_and_case, "scope") == {:ok, "reports.read"}
    assert WWWAuthenticate.parse_challenge("DPoP") == {:ok, {"DPoP", []}}
    assert WWWAuthenticate.param("DPoP", "scope") == :error
  end

  test "rejects malformed challenges, duplicate parameters, and multi-challenge headers" do
    invalid_challenges = [
      "",
      nil,
      "Bearer\tscope=\"x\"",
      ~s(DPoP scope=mcp:read, algs="ES256"),
      ~s(DPoP resource_metadata="unclosed),
      ~s(DPoP resource_metadata="dangling\\),
      ~s(DPoP resource_metadata="https://mcp.example.com/?a=, scope="x"", algs="ES256"),
      ~s(DPoP scope="a" algs="ES256"),
      ~s(DPoP scope="a", scope="b"),
      ~s(DPoP scope="a", SCOPE="b"),
      ~s(DPoP algs="ES256", Bearer scope="x"),
      "DPoP error_description=\"bad\r\nline\", scope=\"x\"",
      "DPoP error_description=\"bad\x7f\", scope=\"x\""
    ]

    for challenge <- invalid_challenges do
      assert WWWAuthenticate.parse_challenge(challenge) == :error
      assert WWWAuthenticate.param(challenge, "scope") == :error
    end
  end
end
