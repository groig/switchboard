defmodule SwitchboardWeb.AdminLiveTest do
  use SwitchboardWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Switchboard.{Accounts, Controls, OAuth, Scope}

  setup %{conn: conn} do
    admin = user_fixture()
    admin = admin |> Ecto.Changeset.change(admin: true) |> Switchboard.Repo.update!()
    {:ok, conn: log_in_user(conn, admin), admin: admin}
  end

  test "non-admins get a 404 and never mount admin pages", %{conn: _conn} do
    conn = log_in_user(build_conn(), user_fixture())

    for path <- ~w(/admin /admin/audit /admin/people /admin/health /admin/onboarding /admin/stats) do
      assert conn |> get(path) |> response(404)
    end
  end

  test "onboarding: each person's steps, read-only", %{conn: conn} do
    pat = user_fixture()
    ana = user_fixture()

    Switchboard.Audit.log_tool(Scope.for_user(ana, client_name: "Codex"), "whoami", %{},
      outcome: "ok"
    )

    {:ok, view, _} = live(conn, ~p"/admin/onboarding")
    render_async(view, 2_000)
    assert has_element?(view, "#onboarding-#{pat.id}")
    refute has_element?(view, "#onboarding-#{pat.id}", "Codex")
    assert has_element?(view, "#onboarding-#{ana.id}", "Codex")
    assert has_element?(view, "#onboarding-#{ana.id}", "1/5")
    refute has_element?(view, "#onboarding button")
  end

  test "stats: tiles, charts and tables; period, anonymize and exclude in the URL", %{
    conn: conn,
    admin: admin
  } do
    ana = user_fixture(%{username: "ana-stats"})
    scope = Scope.for_user(ana, client_name: "Codex")
    Switchboard.Audit.log_tool(scope, "plane_get_item", %{}, outcome: "ok", duration_ms: 120)
    Switchboard.Audit.log_tool(scope, "plane_comment", %{}, outcome: "ok")
    Switchboard.Audit.log_tool(Scope.for_user(admin), "whoami", %{}, outcome: "ok")

    {:ok, view, _} = live(conn, ~p"/admin/stats")
    render_async(view, 2_000)

    for id <- ~w(stats-as-of tile-signups tile-active tile-calls tile-success tile-connections
                 tile-writes chart-calls chart-people top-tools top-people top-clients
                 top-systems top-cross top-errors),
        do: assert(has_element?(view, "##{id}"))

    assert has_element?(view, "#tile-calls", "3")
    assert has_element?(view, "#tile-writes", "1")
    assert has_element?(view, "#top-people", "@ana-stats")
    assert has_element?(view, "#top-clients", "Codex")

    view |> form("#stats-anon") |> render_change(%{"anon" => "true"})
    assert_patch(view, ~p"/admin/stats?period=launch&anon=1")
    refute has_element?(view, "#top-people", "@ana-stats")
    assert view |> element("#top-people") |> render() =~ ~r/(User|Persona) 1/

    view |> element(~s(#stats-period a[href*="period=7d"])) |> render_click()
    assert_patch(view, ~p"/admin/stats?period=7d&anon=1")
    render_async(view, 2_000)

    view
    |> form("#stats-exclude-form")
    |> render_change(%{"people" => %{admin.id => "true", ana.id => "false"}})

    assert_patch(view, ~p"/admin/stats?period=7d&exclude=#{admin.id}&anon=1")
    render_async(view, 2_000)
    assert has_element?(view, "#tile-calls", "2")

    assert view |> element("#stats-exclude-open") |> render() =~
             ~r/(Excluding|Excluye a) 1 (person|persona)/
  end

  test "stats displays only the redacted error reason", %{conn: conn, admin: admin} do
    for repo <- ["acme/widgets", "example/gadgets"] do
      Switchboard.Audit.log_tool(Scope.for_user(admin), "pr_status", %{},
        outcome: "error",
        error: "Could not fetch #{repo}"
      )
    end

    {:ok, view, _} = live(conn, ~p"/admin/stats")
    render_async(view, 2_000)

    assert has_element?(view, ~s(#top-errors td[title="Could not fetch ‹repo›"] + td), "2")
    refute has_element?(view, "#top-errors", "acme/widgets")
    refute has_element?(view, "#top-errors", "example/gadgets")
  end

  test "controls: read-only mode, maintenance message and tool switches", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin")
    render_async(view, 2_000)

    view
    |> form("#global-form", global: %{read_only: "true", maintenance_message: "Back at 18:00"})
    |> render_submit()

    assert Controls.read_only?()
    assert Controls.maintenance_message() == "Back at 18:00"
    assert has_element?(view, "#maintenance-banner")

    view |> element("#toggle-whoami") |> render_click()
    refute Controls.tool_enabled?("whoami")

    view |> form("#limit-whoami", %{"tool" => "whoami", "rate_limit" => "5"}) |> render_submit()
    assert Controls.rate_limit(Switchboard.Tools.Whoami) == 5
  end

  test "controls: workflows have their own switches and limits", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin")
    render_async(view, 2_000)

    assert has_element?(view, "#workflow-controls")
    assert has_element?(view, "#toggle-workflow-standup")

    view |> element("#toggle-workflow-standup") |> render_click()
    refute Controls.tool_enabled?("workflow:standup")
    assert Controls.tool_enabled?("workflow:next")

    view
    |> form("#limit-workflow-next", %{"tool" => "workflow:next", "rate_limit" => "3"})
    |> render_submit()

    assert Controls.rate_limit(Switchboard.Workflows.Next) == 3

    assert has_element?(
             view,
             ~s(#workflow-controls button[phx-value-tool="workflow:next"][phx-click="reset_tool"])
           )

    assert [%{action: "admin.tool_updated", args: %{"tool" => "workflow:standup"}} | _] =
             Switchboard.Audit.list(%{kind: "web"}) |> Enum.reverse()
  end

  test "audit log filters by person", %{conn: conn, admin: admin} do
    other = user_fixture()
    Switchboard.Audit.log_web(Scope.for_user(other), "login")
    Switchboard.Audit.log_web(Scope.for_user(admin), "logout")

    {:ok, view, _} = live(conn, ~p"/admin/audit?username=#{other.username}")
    render_async(view, 2_000)

    rows =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#audit li[id^='events-']")

    assert Enum.count(rows) == 1
    assert LazyHTML.text(rows) =~ other.username
  end

  test "people: revoke all disconnects clients and signs the person out", %{conn: conn} do
    {person, _client, %{"access_token" => access}} = token_fixture()

    {:ok, view, _} = live(conn, ~p"/admin/people")
    render_async(view, 2_000)
    view |> element("#revoke-all-#{person.id}") |> render_click()

    assert {:error, :invalid_token} = OAuth.verify_access_token(access)
    assert Accounts.get_user!(person.id).session_version == person.session_version + 1
  end

  test "new calls update the open usage and pilot views", %{conn: conn, admin: admin} do
    scope = Scope.for_user(admin, client_name: "Codex")
    {:ok, stats, _} = live(conn, ~p"/admin/stats?period=7d")
    {:ok, pilot, _} = live(conn, ~p"/admin/onboarding")
    render_async(stats, 2_000)
    render_async(pilot, 2_000)
    refute has_element?(pilot, "#onboarding-#{admin.id}", "Codex")

    Switchboard.Audit.log_tool(scope, "whoami", %{}, outcome: "ok")
    send(stats.pid, :refresh_stats)
    send(pilot.pid, :refresh_progress)
    render_async(stats, 2_000)
    render_async(pilot, 2_000)

    assert has_element?(stats, "#tile-calls", "1")
    assert has_element?(pilot, "#onboarding-#{admin.id}", "Codex")
    assert has_element?(pilot, "#pilot-active-count", "1")
  end

  test "health shows skeletons, upstream results and an inline retry", %{conn: conn} do
    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      Plug.Conn.send_resp(conn, if(conn.host == "plane.test", do: 503, else: 200), "")
    end)

    document = conn |> get(~p"/admin/health") |> html_response(200) |> LazyHTML.from_document()
    assert [_] = document |> LazyHTML.query("#health-skeleton-plane") |> Enum.to_list()
    assert [_] = document |> LazyHTML.query("#health-skeleton-argus") |> Enum.to_list()

    {:ok, view, _} = live(conn, ~p"/admin/health")
    render_async(view, 2_000)
    assert has_element?(view, "#health-argus", "HTTP 200")
    assert has_element?(view, "#health-plane", "HTTP 503")

    Req.Test.stub(Switchboard.Upstreams, &Plug.Conn.send_resp(&1, 200, ""))
    view |> element("#health-error-plane-retry") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#health-plane", "HTTP 200")
    refute has_element?(view, "#health-error-plane-retry")
  end
end
