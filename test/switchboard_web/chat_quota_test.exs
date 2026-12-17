defmodule SwitchboardWeb.ChatQuotaTest do
  use SwitchboardWeb.ConnCase, async: false
  import Switchboard.OAuthFixtures
  alias Switchboard.{Controls, PersonalTokens, RateLimit, RocketChat, Scope, Tools}
  alias Switchboard.RocketChat.Quota

  setup do
    user = user_fixture()
    scope = Scope.for_user(user)
    admin = Scope.for_user(%{user | admin: true})
    on_exit(fn -> :sys.replace_state(Quota, fn _ -> %{} end) end)
    {:ok, scope: scope, admin: admin}
  end

  test "bearer and MCP share policy, audit, personal overrides and a bucket without fetching chat",
       %{scope: scope, admin: admin, conn: conn} do
    {:ok, token, _} = PersonalTokens.create(scope, "reader", 30)
    assert get(conn, "/api/chat/quota").status == 401

    request = fn ->
      conn |> put_req_header("authorization", "Bearer " <> token) |> get("/api/chat/quota")
    end

    {:ok, _} = Controls.update_tool(admin, "chat_quota", %{rate_limit: 2})
    {:ok, _} = Controls.update_tool(admin, "chat_read", %{rate_limit: 1})
    :ok = RateLimit.take({scope.user.id, "chat_read"}, 1)
    assert {:error, message} = Tools.run(scope, "chat_read", %{})

    assert %{"wait_ms" => wait, "error" => "rate_limited"} =
             message |> String.split("\n") |> List.last() |> Jason.decode!()

    assert wait > 59_000
    before = :ets.lookup(RateLimit, {:rocketchat_route, "/api/v1/rooms.get"})

    call = %{
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: %{
        name: "chat_quota",
        arguments: %{},
        _meta: %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    response =
      conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/call")
      |> put_req_header("mcp-name", "chat_quota")
      |> post("/mcp", Jason.encode!(call))

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => md}]}} =
             json_response(response, 200)

    first = Jason.decode!(md)
    second = json_response(request.(), 200)

    for body <- [first, second] do
      assert %{"remaining" => 0, "limit" => 1, "routes" => routes} =
               Enum.find(body["tools"], &(&1["tool"] == "chat_read"))

      assert "chat.getThreadMessages" in routes
    end

    assert before == :ets.lookup(RateLimit, {:rocketchat_route, "/api/v1/rooms.get"})

    assert Enum.any?(
             Quota.snapshot(Scope.for_user(user_fixture())).tools,
             &(&1.tool == "chat_read" and &1.remaining == 1)
           )

    denied = request.()
    assert json_response(denied, 429)["wait_ms"] > 0
    assert [_] = get_resp_header(denied, "retry-after")
    {:ok, _} = Controls.update_tool(admin, "chat_quota", %{enabled: false})
    assert request.().status == 403
    assert {:error, _} = Tools.run(scope, "chat_quota", %{})

    assert 5 ==
             Enum.count(
               Switchboard.Audit.list(%{user_id: scope.user.id}),
               &(&1.action == "chat_quota")
             )
  end

  test "fixed windows are independent and a successful last response stops further requests", %{
    scope: scope
  } do
    reset = System.system_time(:millisecond) + 11_000
    parent = self()

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      send(parent, :upstream)

      conn
      |> put_resp_header("x-ratelimit-limit", "17")
      |> put_resp_header("x-ratelimit-remaining", "0")
      |> put_resp_header("x-ratelimit-reset", to_string(reset))
      |> Req.Test.json(%{messages: []})
    end)

    cred = %{"token" => "test", "user_id" => "user"}
    assert {:ok, [], nil} = RocketChat.thread_messages(cred, "thread", 1)

    assert {:error, {:chat_quota, "chat.getThreadMessages"}} =
             RocketChat.thread_messages(cred, "thread", 1)

    assert_received :upstream
    refute_received :upstream
    assert :ok = Quota.admit("/api/v1/rooms.get")
    sample = upstream(scope, "chat.getThreadMessages")
    assert sample.limit == 17 and sample.remaining == 0 and sample.window_ms == nil
    assert sample.reset_at == DateTime.to_iso8601(DateTime.from_unix!(reset, :millisecond))
    assert sample.wait_ms in 1..11000
  end

  test "429 honours later date or seconds, ignores malformed values and backs off without headers",
       %{scope: scope} do
    for {route, retry} <- [
          {"rooms.get", "39"},
          {"groups.history", Req.Utils.format_http_date(DateTime.add(DateTime.utc_now(), 40))}
        ] do
      headers = %{
        "x-ratelimit-reset" => to_string(System.system_time(:millisecond) + 1500),
        "retry-after" => retry
      }

      assert {:error, _} =
               Quota.record(
                 "/api/v1/" <> route,
                 {:ok, Req.Response.new(status: 429, headers: headers)}
               )

      assert upstream(scope, route).wait_ms > 35_000
    end

    Quota.record(
      "/api/v1/users.info",
      {:ok,
       Req.Response.new(
         status: 429,
         headers: %{"retry-after" => "bad", "x-ratelimit-limit" => "-1"}
       )}
    )

    assert %{limit: nil, fallback_backoff: true, status: "partial"} =
             upstream(scope, "users.info")

    assert {:error, _} = Quota.admit("/api/v1/users.info")

    Quota.record(
      "/api/v1/channels.history",
      {:ok, Req.Response.new(headers: %{"x-ratelimit-reset" => "111"})}
    )

    assert upstream(scope, "channels.history").status == "stale"
  end

  defp upstream(scope, route),
    do: Enum.find(Quota.snapshot(scope).routes, &(&1.route == route and &1.layer == "upstream"))
end
