defmodule AttestoMCP.Server.ToolSchemaErrorsAsResultsTest do
  alias AttestoMCP.Server
  alias AttestoMCP.Server.{JSONRPC, Protocol}

  use ExUnit.Case, async: true, parameterize: Enum.map(Protocol.versions(), &%{version: &1})

  @date_schema %{"type" => "string", "format" => "date"}
  @input_schema %{
    "type" => "object",
    "required" => ["date"],
    "properties" => %{
      "date" => @date_schema,
      "details" => %{"type" => "object", "properties" => %{"a/b~c" => %{"type" => "integer"}}},
      "rows" => %{"type" => "array", "items" => %{"type" => "integer"}}
    }
  }
  @private_value "private fixture value"
  @invalid_arguments %{"date" => @private_value, "details" => %{"a/b~c" => @private_value}}

  test "schema failures use the existing protocol error by default", %{version: version} do
    server = start_server([])

    for params <- [
          %{"arguments" => @invalid_arguments},
          %{},
          %{"arguments" => many_violations()}
        ] do
      response = call(server, version, Map.put(params, "name", "validate"))
      assert_invalid_params(response, "tool_arguments_invalid")
      refute Jason.encode!(response) =~ @private_value
    end
  end

  test "opted-in errors name the failing pointers and keywords without argument values", %{
    version: version
  } do
    server = start_server(tool_schema_errors_as_results: true)
    response = call(server, version, %{"name" => "validate", "arguments" => @invalid_arguments})

    text = tool_error_text(response, version)
    assert Enum.sort(String.split(text, "\n")) == ["/date: format", "/details/a~1b~0c: type"]
    refute Jason.encode!(response) =~ @private_value
  end

  test "omitted arguments report the missing required property when opted in", %{
    version: version
  } do
    server = start_server(tool_schema_errors_as_results: true)
    response = call(server, version, %{"name" => "validate"})
    assert tool_error_text(response, version) == "/date: required"
  end

  test "opted-in errors cap the number of violation lines and count the rest", %{
    version: version
  } do
    server = start_server(tool_schema_errors_as_results: true)
    response = call(server, version, %{"name" => "validate", "arguments" => many_violations()})

    lines = response |> tool_error_text(version) |> String.split("\n")
    {violations, [summary]} = Enum.split(lines, 19)
    assert Enum.all?(violations, &Regex.match?(~r{^/rows/\d+: type$}, &1))
    assert length(Enum.uniq(violations)) == 19
    assert summary == "4 more violations."
    refute Jason.encode!(response) =~ @private_value
  end

  test "opted-in errors cap UTF-8 bytes and count the omitted violations", %{version: version} do
    keys = for index <- 1..7, do: String.duplicate("é", 350) <> Integer.to_string(index)
    schema = %{"type" => "object", "required" => keys}
    server = start_server([tool_schema_errors_as_results: true], schema)

    text = server |> call(version, %{"name" => "validate"}) |> tool_error_text(version)
    assert byte_size(text) <= 2_048
    {violations, [summary]} = text |> String.split("\n") |> Enum.split(-1)
    assert violations != []
    expected = Enum.map(keys, &"/#{&1}: required")
    assert Enum.all?(violations, &(&1 in expected))
    assert summary == "#{length(keys) - length(violations)} more violations."
  end

  test "a pointer larger than the byte cap leaves room for other violations", %{version: version} do
    schema = %{"type" => "object", "required" => [String.duplicate("x", 2_048), "date"]}
    server = start_server([tool_schema_errors_as_results: true], schema)

    assert server |> call(version, %{"name" => "validate"}) |> tool_error_text(version) ==
             "/date: required\n1 more violation."
  end

  test "non-object arguments, missing or invalid names, and unknown tools use protocol errors",
       %{version: version} do
    for opts <- [[tool_schema_errors_as_results: false], [tool_schema_errors_as_results: true]] do
      server = start_server(opts)

      for arguments <- [[], "text", 1, true, false, nil] do
        response = call(server, version, %{"name" => "validate", "arguments" => arguments})
        assert_invalid_params(response, "tool_arguments_invalid")
      end

      for params <- [%{"arguments" => @invalid_arguments}, %{"name" => 1}] do
        assert_invalid_params(call(server, version, params), "tool_arguments_invalid")
      end

      response = call(server, version, %{"name" => "unknown", "arguments" => @invalid_arguments})
      assert_invalid_params(response, "unknown_tool")
    end
  end

  test "explicit null and false are invalid even if an empty object would pass when opted in", %{
    version: version
  } do
    server = start_server([tool_schema_errors_as_results: true], %{"type" => "object"})

    for arguments <- [nil, false] do
      response = call(server, version, %{"name" => "validate", "arguments" => arguments})
      assert_invalid_params(response, "tool_arguments_invalid")
    end
  end

  test "control characters in property names use JSON pointer fragment encoding", %{
    version: version
  } do
    schema = %{"type" => "object", "additionalProperties" => false}

    server =
      start_server([tool_schema_errors_as_results: true, display_text_policy: :reject], schema)

    params = %{"name" => "validate", "arguments" => %{"line\nbreak" => @private_value}}

    assert server |> call(version, params) |> tool_error_text(version) ==
             "#/line%0Abreak: additionalProperties"
  end

  test "the fixed message fits when the detailed result exceeds the response budget", %{
    version: version
  } do
    key = String.duplicate("x", 40)
    schema = %{"type" => "object", "properties" => %{key => %{"items" => %{"type" => "integer"}}}}
    params = %{"name" => "validate", "arguments" => %{key => List.duplicate(false, 16)}}

    for {server_opts, dispatch_opts} <- [
          {[max_json_bytes: 512], []},
          {[], [max_response_bytes: 512]}
        ] do
      server = start_server([tool_schema_errors_as_results: true] ++ server_opts, schema)
      response = call(server, version, params, dispatch_opts)
      assert tool_error_text(response, version) == "Tool arguments failed inputSchema validation."
      assert byte_size(Jason.encode!(response)) + 1 <= 512
    end
  end

  defp start_server(opts, schema \\ @input_schema) do
    server = start_supervised!({Server, opts}, id: make_ref())
    parent = self()

    :ok =
      Server.register_tool(server, "validate", %{
        input_schema: schema,
        handler: fn _, _ ->
          send(parent, :tool_handler_called)
          {:ok, "called"}
        end
      })

    server
  end

  defp many_violations do
    %{"date" => "2026-12-15", "rows" => List.duplicate(@private_value, 23)}
  end

  defp call(server, version, params, opts \\ []) do
    params =
      if version == Protocol.modern() do
        Map.put(params, "_meta", %{
          "io.modelcontextprotocol/protocolVersion" => version,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        })
      else
        params
      end

    assert {:ok, request} =
             JSONRPC.decode(%{
               "jsonrpc" => "2.0",
               "id" => 1,
               "method" => "tools/call",
               "params" => params
             })

    assert {1, %{"jsonrpc" => "2.0", "id" => 1} = response} =
             Server.dispatch(
               server,
               request,
               %{principal: "test-user"},
               [version: version] ++ opts
             )

    refute_received :tool_handler_called
    response
  end

  defp assert_invalid_params(response, reason) do
    assert %{
             "error" => %{
               "code" => -32602,
               "message" => "Invalid params",
               "data" => %{"reason" => ^reason}
             }
           } = response

    refute Map.has_key?(response, "result")
  end

  defp tool_error_text(response, version) do
    assert %{
             "result" =>
               %{
                 "content" => [%{"type" => "text", "text" => text}],
                 "isError" => true
               } = result
           } = response

    expected = %{"content" => [%{"type" => "text", "text" => text}], "isError" => true}
    assert_result(result, expected, version)
    refute Map.has_key?(response, "error")
    text
  end

  defp assert_result(result, expected, "2026-07-28") do
    assert %{"_meta" => %{"io.modelcontextprotocol/serverInfo" => %{"name" => _}}} = result
    assert Map.delete(result, "_meta") == Map.put(expected, "resultType", "complete")
  end

  defp assert_result(result, expected, _legacy), do: assert(result == expected)
end
