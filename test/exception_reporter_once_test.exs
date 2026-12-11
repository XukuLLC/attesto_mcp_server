defmodule AttestoMCP.Server.ExceptionReporterOnceTest do
  use ExUnit.Case, async: false

  alias AttestoMCP.Server

  @modern "2026-07-28"

  test "exception_reporter is called exactly once per raising, throwing, or exiting tool handler" do
    parent = self()

    {:ok, server} =
      Server.start_link(
        exception_reporter: fn report ->
          send(parent, {:exception_report, report})
        end
      )

    on_exit(fn ->
      if Process.alive?(server) do
        try do
          GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    assert :ok =
             Server.register_tool(server, "raises", %{
               input_schema: %{"type" => "object"},
               handler: fn _args, _ctx -> raise "tool boom" end
             })

    assert :ok =
             Server.register_tool(server, "throws", %{
               input_schema: %{"type" => "object"},
               handler: fn _args, _ctx -> throw(:tool_thrown) end
             })

    assert :ok =
             Server.register_tool(server, "exits", %{
               input_schema: %{"type" => "object"},
               handler: fn _args, _ctx -> exit(:tool_exited) end
             })

    assert :ok =
             Server.register_resource(server, "urn:boom", %{
               handler: fn _args, _ctx -> raise "resource boom" end
             })

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    for {id, method, params, expected_kind} <- [
          {1, "tools/call", %{"name" => "raises", "arguments" => %{}, "_meta" => meta}, :error},
          {2, "tools/call", %{"name" => "throws", "arguments" => %{}, "_meta" => meta}, :throw},
          {3, "tools/call", %{"name" => "exits", "arguments" => %{}, "_meta" => meta}, :exit},
          {4, "resources/read", %{"uri" => "urn:boom", "_meta" => meta}, :error}
        ] do
      assert {^id, %{"error" => %{"code" => -32_603, "data" => %{"reason" => "handler_failure"}}}} =
               Server.dispatch(
                 server,
                 %{kind: :request, id: id, method: method, params: params},
                 %{principal: "d12a"},
                 version: @modern
               )

      assert_receive {:exception_report, %{source: :handler, kind: ^expected_kind}}, 500
      refute_receive {:exception_report, _duplicate}, 100
    end
  end
end
