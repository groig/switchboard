defmodule SwitchboardWeb.ProfileActivityLiveTest do
  use SwitchboardWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Switchboard.Scope

  setup %{conn: conn} do
    user = user_fixture()
    {:ok, conn: log_in_user(conn, user), user: user}
  end

  test "profile saves language and time zone; the UI follows the language", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/profile")

    view
    |> form("#profile-form", user: %{locale: "en", time_zone: "America/Havana", theme: "dark"})
    |> render_submit()

    user = Switchboard.Accounts.get_user!(user.id)
    assert {user.locale, user.time_zone, user.theme} == {"en", "America/Havana", "dark"}

    {:ok, _view, html} = live(conn, ~p"/profile")
    assert html =~ "Preferences"

    view
    |> form("#profile-form", user: %{locale: "es", time_zone: "Europe/Madrid", theme: "system"})
    |> render_submit()

    {:ok, _view, html} = live(conn, ~p"/profile")
    assert html =~ "Preferencias"
  end

  test "an unknown time zone is refused", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/profile")
    html = render_change(view, "validate", %{"user" => %{"time_zone" => "Mars/Olympus"}})
    assert html =~ "time zone" or html =~ "zona horaria"
  end

  test "an open profile reflects preferences saved in another tab", %{conn: conn, user: user} do
    {:ok, view, _} = live(conn, ~p"/profile")
    assert has_element?(view, "#user_theme option[value='system'][selected]")

    assert {:ok, _} =
             Switchboard.Accounts.update_profile(Scope.for_user(user), %{theme: "dark"})

    assert has_element?(view, "#user_theme option[value='dark'][selected]")
  end

  test "my activity streams only matching events for the signed-in person", %{
    conn: conn,
    user: user
  } do
    first =
      Switchboard.Audit.log_web(Scope.for_user(user), "connection.linked", %{system: "plane"})

    other = user_fixture()

    {:ok, view, _} = live(conn, ~p"/activity")
    render_async(view)
    assert has_element?(view, "#events-#{first.id}", "system=plane")

    view |> form("#activity-filters", filters: %{kind: "mcp", outcome: "ok"}) |> render_change()
    render_async(view)
    refute has_element?(view, "#events-#{first.id}")

    unrelated = Switchboard.Audit.log_tool(Scope.for_user(other), "whoami", %{}, outcome: "ok")
    failed = Switchboard.Audit.log_tool(Scope.for_user(user), "whoami", %{}, outcome: "error")
    new = Switchboard.Audit.log_tool(Scope.for_user(user), "whoami", %{}, outcome: "ok")

    assert has_element?(view, "#activity #events-#{new.id}", "whoami")
    refute has_element?(view, "#events-#{unrelated.id}")
    refute has_element?(view, "#events-#{failed.id}")
  end
end
