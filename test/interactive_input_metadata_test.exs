defmodule AttestoMCP.Server.InteractiveInputMetadataTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server
  alias AttestoMCP.Server.Test, as: Client

  @meta %{"example.org/trace" => %{"id" => "example"}}
  @form %{
    "mode" => "form",
    "message" => "Enter a count",
    "requestedSchema" => %{
      "type" => "object",
      "properties" => %{"count" => %{"type" => "integer"}},
      "required" => ["count"]
    }
  }

  setup do
    %{server: start_supervised!({Server, []})}
  end

  test "CreateMessageRequestParams accepts _meta", %{server: server} do
    params = %{
      "maxTokens" => 64,
      "messages" => [
        %{"role" => "user", "content" => %{"type" => "text", "text" => "Count the items"}}
      ]
    }

    assert_request_metadata(server, "sampling/createMessage", params, %{"sampling" => %{}})
  end

  test "ElicitRequestFormParams accepts _meta", %{server: server} do
    assert_request_metadata(server, "elicitation/create", @form, %{
      "elicitation" => %{"form" => %{}}
    })
  end

  test "ElicitRequestURLParams accepts _meta", %{server: server} do
    params = %{"mode" => "url", "message" => "Approve", "url" => "https://example.org/approve"}

    assert_request_metadata(server, "elicitation/create", params, %{
      "elicitation" => %{"url" => %{}}
    })
  end

  test "ElicitResult accepts _meta", %{server: server} do
    assert_result_metadata(
      server,
      "elicitation/create",
      @form,
      %{"elicitation" => %{"form" => %{}}},
      %{"action" => "accept", "content" => %{"count" => 2}}
    )
  end

  test "ListRootsResult accepts _meta", %{server: server} do
    assert_result_metadata(
      server,
      "roots/list",
      %{},
      %{"roots" => %{}},
      %{"roots" => [%{"uri" => "file:///workspace", "name" => "workspace"}]}
    )
  end

  defp assert_request_metadata(server, method, params, capabilities) do
    params = Map.put(params, "_meta", @meta)

    assert %{
             "result" => %{
               "inputRequests" => %{"input" => %{"method" => ^method, "params" => ^params}}
             }
           } =
             request_input(server, method, params, capabilities)
  end

  defp assert_result_metadata(server, method, params, capabilities, response) do
    response = Map.put(response, "_meta", @meta)

    assert %{"result" => %{"requestState" => state}} =
             request_input(server, method, params, capabilities)

    assert %{"result" => %{"isError" => false}} =
             Client.call_tool(server, "request-input", %{},
               client_capabilities: capabilities,
               request_state: state,
               input_responses: %{"input" => response}
             )

    assert_received {:accepted_input, ^response}
  end

  defp request_input(server, method, params, capabilities) do
    parent = self()

    assert :ok =
             Server.register_tool(server, "request-input", %{
               handler: fn
                 %{"input" => response}, _context ->
                   send(parent, {:accepted_input, response})
                   {:ok, "accepted"}

                 _arguments, _context ->
                   {:input_required, %{"input" => %{"method" => method, "params" => params}}}
               end
             })

    Client.call_tool(server, "request-input", %{}, client_capabilities: capabilities)
  end
end
