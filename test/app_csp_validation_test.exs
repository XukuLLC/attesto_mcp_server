defmodule AttestoMCP.Server.AppCSPValidationTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server.API

  @base_app %{
    uri: "ui://example/csp-test",
    html: "<!doctype html><html lang=\"en\"><title>CSP</title></html>"
  }

  defp tool, do: %{handler: fn _, _ -> {:ok, "ok"} end}

  test "accepts valid https and wss origins with optional port and optional leading wildcard label" do
    valid_origins = [
      "https://api.example.test",
      "https://api.example.test:8443",
      "wss://realtime.example.test",
      "wss://realtime.example.test:443",
      "https://*.example.test",
      "https://*.sub.example.test:8443",
      "wss://*.example.test",
      "https://localhost:3000",
      "https://127.0.0.1:8443",
      "https://[::1]:8443"
    ]

    app =
      Map.put(@base_app, :csp, %{
        connect_domains: valid_origins,
        resource_domains: ["https://cdn.example.test", "https://*.assets.example.test"],
        frame_domains: ["https://embed.example.test:8443"],
        base_uri_domains: ["https://base.example.test"]
      })

    assert {:ok, [{:tool, "csp_ok", _}, {:resource, "ui://example/csp-test", resource}]} =
             API.app_registrations("csp_ok", tool(), app)

    assert resource[:_meta]["ui"]["csp"]["connectDomains"] == valid_origins
    assert is_list(API.app_registrations!("csp_ok", tool(), app))
  end

  test "rejects invalid CSP domain entries across all four CSP fields with field name and ArgumentError on bang" do
    invalid_entries = [
      "*",
      "https://*",
      "https://*.",
      "https://*.com",
      "https://*.*.example.test",
      "https://a.*.example.test",
      "https://foo*.example.test",
      "https://*.1.2.3",
      "https:",
      "http://a.example.test",
      "ws://a.example.test",
      "HTTPS://a.example.test",
      "data:",
      "blob:",
      "javascript:",
      "'unsafe-inline'",
      "'unsafe-eval'",
      "file:///etc",
      " ",
      "",
      "https://a.example.test/",
      "https://a.example.test/api",
      "https://a.example.test?x=1",
      "https://a.example.test#frag",
      "https://user@a.example.test",
      "https://a.example.test https://evil.example",
      "https://a.example.test; script-src *",
      "https://a.example.test:",
      "https://a.example.test:0",
      "https://a.example.test:0443",
      "https://a.example.test:65536",
      "https://a.example.test:*",
      "https://-bad.example.test",
      "https://a..example.test",
      "https://a.example.test."
    ]

    fields = [
      {:connect_domains, "connectDomains"},
      {:resource_domains, "resourceDomains"},
      {:frame_domains, "frameDomains"},
      {:base_uri_domains, "baseUriDomains"}
    ]

    for {input_key, canonical_field} <- fields do
      for bad <- invalid_entries do
        app = Map.put(@base_app, :csp, %{input_key => [bad]})

        assert {:error, {:invalid_app_csp, ^canonical_field}} =
                 API.app_registrations("csp_bad", tool(), app),
               "expected #{inspect(bad)} in #{canonical_field} to be rejected"

        error =
          assert_raise ArgumentError, fn ->
            API.app_registrations!("csp_bad", tool(), app)
          end

        assert Exception.message(error) =~ canonical_field
      end
    end
  end

  test "register_app refuses hostile CSP entries without mutating server catalog" do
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

    for bad <- ["*", "data:", "'unsafe-inline'", "https://a.example.test; script-src *"] do
      app = Map.put(@base_app, :csp, %{connect_domains: [bad]})

      assert {:error, {:invalid_app_csp, "connectDomains"}} =
               API.register_app(server, "hostile_app", tool(), app)
    end

    assert AttestoMCP.Server.snapshot(server).tool == %{}
    assert AttestoMCP.Server.snapshot(server).resource == %{}
  end
end
