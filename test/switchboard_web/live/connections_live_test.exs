defmodule SwitchboardWeb.ConnectionsLiveTest do
  use SwitchboardWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Switchboard.UpstreamOAuthFixtures

  alias Switchboard.Connections.Connection
  alias Switchboard.{Repo, UpstreamStubs}

  setup %{conn: conn} do
    user = user_fixture(%{email: "ana@example.com"})
    {:ok, conn: log_in_user(conn, user), user: user}
  end

  test "requires a session" do
    assert {:error, {:redirect, %{to: "/"}}} = live(build_conn(), ~p"/connections")
  end

  test "each disconnected row shows one connect action and only offers configured alternatives",
       %{
         conn: conn
       } do
    enable_oauth([:argus, :outline, :rocketchat])
    {:ok, view, _} = live(conn, ~p"/connections")
    render_async(view, 2_000)

    assert_primary(view, "forgejo", "test-forgejo")
    assert_primary(view, "plane", "link-plane")
    assert_primary(view, "github", "connect-github")

    for system <- ~w(argus outline rocketchat) do
      assert_primary(view, system, "connect-#{system}")

      assert has_element?(
               view,
               "#actions-#{system}-menu > #link-#{system}[role=menuitem]:only-child"
             )
    end

    for system <- ~w(forgejo plane github), do: refute(has_element?(view, "#actions-#{system}"))
  end

  test "linked rows keep testing visible and put secondary actions in the menu", %{
    conn: conn,
    user: user
  } do
    enable_oauth([:argus, :outline, :rocketchat])
    UpstreamStubs.link_github(user)
    user = user |> Ecto.Changeset.change(locale: "en") |> Repo.update!()

    for {system, kind, status} <- [
          {"plane", "personal", "ok"},
          {"argus", "oauth", "ok"},
          {"outline", "personal", "ok"},
          {"rocketchat", "oauth", "needs_reconnect"}
        ] do
      Repo.insert!(%Connection{
        user_id: user.id,
        system: system,
        kind: kind,
        status: status,
        secret: %{"token" => "demo"},
        identity: %{"email" => "operator@example.test", "name" => "Example User"}
      })
    end

    {:ok, view, _} = live(log_in_user(conn, user), ~p"/connections")
    render_async(view, 2_000)

    for system <- ~w(forgejo plane argus outline github) do
      assert_primary(view, system, "test-#{system}")
    end

    assert_primary(view, "rocketchat", "reconnect-rocketchat")
    refute has_element?(view, "#actions-rocketchat-menu #reconnect-rocketchat")
    assert has_element?(view, "#actions-plane-menu #replace-plane", "Replace token")

    assert has_element?(
             view,
             "#actions-argus-menu #reconnect-argus[href='/connections/argus/connect']"
           )

    assert has_element?(view, "#actions-argus-menu #replace-argus", "Use a token instead")
    assert has_element?(view, "#actions-outline-menu #connect-outline", "Use OAuth instead")
    assert has_element?(view, "#actions-outline-menu #replace-outline", "Replace token")

    assert has_element?(
             view,
             "#actions-rocketchat-menu #replace-rocketchat",
             "Use a token instead"
           )

    assert has_element?(view, "#actions-github-menu #reconnect-github[href='/auth/github']")
    assert has_element?(view, "#connection-github #github-org-access")
    assert has_element?(view, "#connection-owner-argus", "Belongs to operator@example.test")
    refute has_element?(view, "#connection-owner-argus", "Example User")

    for system <- ~w(plane argus outline rocketchat github) do
      assert has_element?(
               view,
               "#actions-#{system}-trigger[aria-haspopup=menu][aria-expanded=false]"
             )

      selector =
        "#actions-#{system}-menu #remove-#{system}[role=menuitem][data-confirm]:last-child"

      assert has_element?(view, selector, "Disconnect")
    end

    refute has_element?(view, "#actions-forgejo")
  end

  defp assert_primary(view, system, action) do
    assert has_element?(view, "#connection-#{system} #primary-#{system} > ##{action}:only-child")
  end

  test "Plane checks the pasted key and workspace before storing it", %{conn: conn, user: user} do
    valid = "demo-valid-#{user.id}"
    wrong_workspace = "demo-workspace-#{user.id}"
    wrong_identity = "demo-owner-#{user.id}"

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      [token] = Plug.Conn.get_req_header(conn, "x-api-key")

      case {conn.request_path, token} do
        {"/api/v1/users/me/", ^wrong_identity} ->
          Req.Test.json(conn, %{email: "other@example.test"})

        {"/api/v1/users/me/", key} when key in [valid, wrong_workspace] ->
          Req.Test.json(conn, %{email: user.email})

        {"/api/v1/workspaces/acme/projects/", ^valid} ->
          assert URI.decode_query(conn.query_string)["per_page"] == "1"
          Req.Test.json(conn, %{results: []})

        {"/api/v1/workspaces/acme/projects/", ^wrong_workspace} ->
          Plug.Conn.send_resp(conn, 403, "")

        _ ->
          Plug.Conn.send_resp(conn, 401, "")
      end
    end)

    user = user |> Ecto.Changeset.change(locale: "en") |> Switchboard.Repo.update!()
    {:ok, view, _} = live(log_in_user(conn, user), ~p"/connections")
    render_async(view, 2_000)
    view |> element("#link-plane") |> render_click()
    assert has_element?(view, "#key-url[href$='/settings/profile/api-tokens']")
    assert has_element?(view, "#link-form input[phx-change='check_plane'][type='password']")

    render_change(view, "check_plane", %{"credential" => %{"token" => wrong_identity}})
    render_async(view, 2_000)
    assert has_element?(view, "#plane-token-check", "different account")

    render_change(view, "check_plane", %{"credential" => %{"token" => wrong_workspace}})
    render_async(view, 2_000)
    assert has_element?(view, "#plane-token-check", "cannot access the Plane workspace")

    render_change(view, "check_plane", %{"credential" => %{"token" => valid}})
    render_async(view, 2_000)
    assert has_element?(view, "#plane-token-check", "can access acme")
    refute Switchboard.Connections.get(user, "plane")

    # A prior successful check does not approve a different token on submit.
    view |> form("#link-form", credential: %{token: wrong_workspace}) |> render_submit()
    render_async(view, 2_000)
    assert has_element?(view, "#link-error", "cannot access")
    refute Switchboard.Connections.get(user, "plane")
    refute render(view) =~ wrong_workspace

    view |> form("#link-form", credential: %{token: valid}) |> render_submit()
    render_async(view, 2_000)
    render_async(view, 2_000)
    refute has_element?(view, "#link-form")
    assert has_element?(view, "#test-plane")
    assert %{identity_matches: true} = Switchboard.Connections.get(user, "plane")
    refute render(view) =~ valid
  end

  test "testing and removing a key", %{conn: conn, user: user} do
    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      Req.Test.json(conn, %{"email" => "ana@example.com", "display_name" => "ana"})
    end)

    {:ok, _} =
      Switchboard.Connections.link(Switchboard.Scope.for_user(user), "plane", %{"token" => "k"})

    {:ok, view, _} = live(conn, ~p"/connections")
    render_async(view, 2_000)
    Req.Test.allow(Switchboard.Upstreams, self(), view.pid)

    view |> element("#test-plane") |> render_click()
    assert render_async(view, 2_000) =~ "flash"

    view |> element("#remove-plane") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#link-plane")
  end

  test "OAuth linking refreshes an already open connections tab", %{conn: conn, user: user} do
    {:ok, view, _} = live(conn, ~p"/connections")
    render_async(view, 2_000)
    assert has_element?(view, "#connect-github")

    assert {:ok, _} =
             Switchboard.Connections.store_github(
               Switchboard.Scope.for_user(user),
               "demo-token",
               %{
                 "username" => "demo-account"
               }
             )

    render_async(view, 2_000)
    assert_primary(view, "github", "test-github")
    assert has_element?(view, "#actions-github-menu #reconnect-github")
    assert has_element?(view, "#linked-cue-github")
    refute has_element?(view, "#connect-github")
  end
end
