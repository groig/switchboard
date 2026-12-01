defmodule SwitchboardWeb.ConnectionOAuthControllerTest do
  use SwitchboardWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Switchboard.UpstreamOAuthFixtures

  alias Switchboard.{Audit, Connections, Repo, Scope, Upstreams}
  alias Switchboard.Connections.{Connection, OAuthCredential}

  @providers [
    {"outline", :outline, "https://outline.test", "read write"},
    {"argus", :argus, "http://argus.test", "errors:read errors:write"},
    {"rocketchat", :rocketchat, "http://chat.test", nil}
  ]
  @initial "argus_demo-access"
  @rotated "argus_demo-rotated"
  @resource %{outline: "/api/auth.info", argus: "/api/v1/me", rocketchat: "/api/v1/me"}

  setup %{conn: conn} do
    # Each case opts in below. Without credentials the personal-token flow remains available.
    user = user_fixture() |> Ecto.Changeset.change(locale: "en") |> Repo.update!()
    %{conn: log_in_user(conn, user), user: user}
  end

  defp start_flow(conn, system) do
    started = get(conn, "/connections/#{system}/connect")
    authorize = URI.parse(redirected_to(started, 302))
    {started, authorize, URI.decode_query(authorize.query)}
  end

  defp callback(started, system, params) do
    started
    |> recycle()
    |> Map.put(:secret_key_base, started.secret_key_base)
    |> get("/connections/#{system}/callback", params)
  end

  defp callback_params("argus", state),
    do: %{"state" => state, "code" => "demo-code", "iss" => "http://argus.test"}

  defp callback_params(_, state), do: %{"state" => state, "code" => "demo-code"}

  defp connect_user(conn, system) do
    {started, _, query} = start_flow(conn, system)
    callback(started, system, callback_params(system, query["state"]))
  end

  defp stub_provider(user, opts \\ []) do
    test = self()

    Req.Test.stub(Upstreams, fn conn ->
      case conn.request_path do
        "/oauth/token" ->
          {conn, form} = read_form(conn)
          send(test, {:token_request, conn.host, form})
          token_reply(conn, form["grant_type"], opts)

        "/oauth/revoke" ->
          {conn, form} = read_form(conn)
          send(test, {:revoked, conn.host, form})
          Plug.Conn.send_resp(conn, opts[:revoke_status] || 200, "")

        path when path in ["/api/v1/me", "/api/auth.info"] ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          send(test, {:identity, conn.host, auth, Plug.Conn.get_req_header(conn, "x-auth-token")})

          if opts[:reject_access] && auth == ["Bearer #{@initial}"] &&
               :atomics.add_get(opts[:reject_access], 1, 1) > 1 do
            Plug.Conn.send_resp(conn, 401, "")
          else
            identity(conn, opts[:identity] || user)
          end

        path when path in ["/api/v1/subscriptions.get", "/api/v1/rooms.get"] ->
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@rotated}"]
          assert Plug.Conn.get_req_header(conn, "x-auth-token") == []
          Req.Test.json(conn, %{update: []})

        _ ->
          Plug.Conn.send_resp(conn, 200, "")
      end
    end)
  end

  defp token_reply(conn, "authorization_code", opts) do
    if opts[:exchange_status] do
      Plug.Conn.send_resp(conn, opts[:exchange_status], "")
    else
      token = %{access_token: @initial, token_type: "Bearer"}

      token =
        if opts[:without_refresh], do: token, else: Map.put(token, :refresh_token, "demo-refresh")

      token = if opts[:without_expiry], do: token, else: Map.put(token, :expires_in, 3600)
      Req.Test.json(conn, token)
    end
  end

  defp token_reply(conn, "refresh_token", opts) do
    if opts[:refresh_status] do
      Plug.Conn.send_resp(conn, opts[:refresh_status], "")
    else
      Req.Test.json(conn, %{
        access_token: @rotated,
        refresh_token: "demo-rotated-refresh",
        expires_in: "3600"
      })
    end
  end

  for {system, atom, _base, scope} <- @providers do
    test "#{system} authorizes, tests identity, stores encrypted tokens and disconnects", %{
      conn: conn,
      user: user
    } do
      system = unquote(system)
      atom = unquote(atom)
      scope = unquote(scope)
      enable_oauth([atom])
      stub_provider(user)

      {started, authorize, query} = start_flow(conn, system)
      assert authorize.host == URI.parse(Upstreams.base_url(atom)).host
      assert authorize.path == "/oauth/authorize"
      assert query["client_id"] == "demo-client"
      assert query["scope"] == scope
      assert query["response_type"] == "code"
      assert query["redirect_uri"] == "http://localhost:4002/connections/#{system}/callback"
      assert byte_size(query["state"]) >= 43

      if system == "rocketchat" do
        refute Map.has_key?(query, "code_challenge")
      else
        assert query["code_challenge_method"] == "S256"
      end

      params = callback_params(system, query["state"])
      completed = callback(started, system, params)
      assert redirected_to(completed) == "/connections#connection-#{system}"
      assert Phoenix.Flash.get(completed.assigns.flash, :info) =~ "connected"

      host = authorize.host

      assert_received {:token_request, ^host,
                       %{
                         "grant_type" => "authorization_code",
                         "client_secret" => "demo-client-secret"
                       } = form}

      assert form["redirect_uri"] == query["redirect_uri"]

      if system == "rocketchat" do
        refute Map.has_key?(form, "code_verifier")
      else
        challenge =
          :crypto.hash(:sha256, form["code_verifier"]) |> Base.url_encode64(padding: false)

        assert query["code_challenge"] == challenge
      end

      assert_received {:identity, _, ["Bearer " <> @initial], []}

      assert %{id: id, kind: "oauth", identity_matches: true, expires_at: %DateTime{}} =
               Connections.get(user, system)

      assert {:ok, %OAuthCredential{connection_id: ^id}} = Connections.credential(user, system)

      [[raw]] =
        Repo.query!("SELECT secret FROM connections WHERE id = $1", [Ecto.UUID.dump!(id)]).rows

      refute raw =~ @initial
      refute raw =~ "demo-refresh"

      result = Connections.unlink(Scope.for_user(user), system)

      if system == "rocketchat" do
        assert {:ok, :revocation_unsupported} = result
        refute_received {:revoked, _, _}
      else
        assert :ok = result

        assert_received {:revoked, _,
                         %{"token" => "demo-refresh", "token_type_hint" => "refresh_token"} =
                           revoke}

        assert Map.has_key?(revoke, "client_secret") == (system == "argus")
      end

      refute Connections.get(user, system)
    end

    test "#{system} rejects a mismatched OAuth identity and keeps the personal-token option", %{
      conn: conn,
      user: user
    } do
      system = unquote(system)
      enable_oauth([unquote(atom)])
      stub_provider(user, identity: %{user | email: "other@example.test"})

      failed = connect_user(conn, system)
      assert Phoenix.Flash.get(failed.assigns.flash, :error) =~ "does not match"
      refute Connections.get(user, system)

      stub_provider(user)
      params = %{"token" => "argus_personal-demo", "user_id" => "demo-id"}

      assert {:ok, %Connection{kind: "personal", identity_matches: true}} =
               Connections.link(Scope.for_user(user), system, params)

      assert {:ok, %{"token" => "argus_personal-demo"}} = Connections.credential(user, system)
    end
  end

  test "disabled apps keep token-only controls and never exchange codes", %{conn: conn} do
    {:ok, page, _} = live(conn, ~p"/connections")
    render_async(page, 2_000)
    assert has_element?(page, "#link-outline")
    refute has_element?(page, "#connect-outline")
    assert get(conn, "/connections/outline/connect") |> redirected_to() == ~p"/connections"
  end

  test "a forged, stale or mismatched issuer state is refused and an accepted state is single use",
       %{conn: conn, user: user} do
    enable_oauth([:argus])
    stub_provider(user)

    {started, _, query} = start_flow(conn, "argus")
    params = callback_params("argus", query["state"])

    assert callback(started, "argus", %{params | "state" => "bad"}).assigns.flash["error"] =~
             "expired"

    assert callback(started, "argus", %{params | "iss" => "https://other.example.test"}).assigns.flash[
             "error"
           ] =~ "failed"

    assert callback(started, "argus", params).assigns.flash["error"] =~ "expired"
    refute_received {:token_request, _, _}

    {started, _, query} = start_flow(recycle(conn) |> log_in_user(user), "argus")
    params = callback_params("argus", query["state"])
    assert callback(started, "argus", params).assigns.flash["info"] =~ "connected"
    assert_received {:token_request, _, _}
    assert callback(started, "argus", params).assigns.flash["error"] =~ "expired"
    refute_received {:token_request, _, _}
  end

  test "a failed code exchange records a safe error without creating a connection", %{
    conn: conn,
    user: user
  } do
    enable_oauth([:outline])
    stub_provider(user, exchange_status: 400)
    failed = connect_user(conn, "outline")
    assert Phoenix.Flash.get(failed.assigns.flash, :error) =~ "failed"
    refute Connections.get(user, "outline")

    assert [%{action: "connection.oauth_failed", error: "token_exchange_failed"} | _] =
             Audit.list(%{user_id: user.id})
  end

  test "refreshes an about-to-expire token before the API request", %{conn: conn, user: user} do
    enable_oauth([:outline])
    stub_provider(user)
    connect_user(conn, "outline")
    assert_received {:token_request, _, %{"grant_type" => "authorization_code"}}
    assert_received {:identity, _, _, _}

    update_expiry(user, "outline")
    assert {:ok, ref} = Connections.credential(user, "outline")

    assert {:ok, _} =
             Upstreams.request_as(:outline, ref, method: :post, url: @resource.outline, json: %{})

    assert_received {:token_request, _,
                     %{"grant_type" => "refresh_token", "refresh_token" => "demo-refresh"}}

    assert_received {:identity, _, ["Bearer " <> @rotated], []}

    assert %{secret: %{"refresh_token" => "demo-rotated-refresh"}} =
             Connections.get(user, "outline")

    assert {:ok, _} =
             Upstreams.request_as(:outline, ref, method: :post, url: @resource.outline, json: %{})

    refute_received {:token_request, _, _}
  end

  test "refreshes a 401 and retries the exact API call with the rotated token", %{
    conn: conn,
    user: user
  } do
    enable_oauth([:rocketchat])
    stub_provider(user, reject_access: :atomics.new(1, []), without_expiry: true)
    connect_user(conn, "rocketchat")
    assert_received {:token_request, _, %{"grant_type" => "authorization_code"}}
    assert_received {:identity, _, _, _}

    assert {:ok, ref} = Connections.credential(user, "rocketchat")
    assert Switchboard.RocketChat.user_id(ref) == "demo-id"
    assert {:ok, %{}} = Switchboard.RocketChat.me(ref)
    assert_received {:identity, _, ["Bearer " <> @initial], []}
    assert_received {:token_request, _, %{"grant_type" => "refresh_token"}}
    assert_received {:identity, _, ["Bearer " <> @rotated], []}
    refute_received {:token_request, _, _}
    assert {:ok, 0} = Switchboard.Tools.ChatInbox.waiting_count(Scope.for_user(user))
  end

  test "a second 401 is never retried again", %{conn: conn, user: user} do
    enable_oauth([:outline])
    parent = self()
    stub_provider(user)
    connect_user(conn, "outline")
    assert_received {:token_request, _, %{"grant_type" => "authorization_code"}}

    Req.Test.stub(Upstreams, fn conn ->
      case conn.request_path do
        "/oauth/token" ->
          send(parent, :refresh)
          token_reply(conn, "refresh_token", [])

        "/api/auth.info" ->
          send(parent, :api_request)
          Plug.Conn.send_resp(conn, 401, "")
      end
    end)

    assert {:ok, ref} = Connections.credential(user, "outline")

    assert {:error, :needs_reconnect} =
             Upstreams.request_as(:outline, ref, method: :post, url: @resource.outline, json: %{})

    assert_received :api_request
    assert_received :refresh
    assert_received :api_request
    refute_received :api_request
    refute_received :refresh
  end

  test "a failed refresh marks the connection and the Start page and help offer a reconnect link",
       %{conn: conn, user: user} do
    enable_oauth([:argus])
    stub_provider(user, refresh_status: 400)
    authenticated = connect_user(conn, "argus")
    update_expiry(user, "argus")

    scope = Scope.for_user(user)
    assert {:ok, ref} = Connections.credential(user, "argus")
    assert {:error, :needs_reconnect} = Switchboard.Argus.me(ref)
    assert %{status: "needs_reconnect"} = Connections.get(user, "argus")
    assert {:error, :needs_reconnect} = Connections.credential(user, "argus")

    {:ok, view, _} = live(recycle(authenticated), ~p"/start")
    render_async(view, 2_000)

    assert has_element?(
             view,
             "#start-connect-argus[href='/connections/argus/connect']",
             "Reconnect"
           )

    assert has_element?(view, "#start-token-argus", "Use a token instead")

    assert {:ok, %{facts: facts}} = Switchboard.Workflows.Help.build(scope, %{}, %{})
    assert facts =~ "[Reconnect](http://localhost:4002/connections/argus/connect)"
  end

  test "a Rocket.Chat bearer with no expiry or refresh token works until a 401", %{
    conn: conn,
    user: user
  } do
    enable_oauth([:rocketchat])

    stub_provider(user,
      without_refresh: true,
      without_expiry: true,
      reject_access: :atomics.new(1, [])
    )

    connect_user(conn, "rocketchat")
    assert_received {:token_request, _, %{"grant_type" => "authorization_code"}}
    assert {:ok, ref} = Connections.credential(user, "rocketchat")
    assert {:error, :needs_reconnect} = Switchboard.RocketChat.me(ref)
    assert %{expires_at: nil, status: "needs_reconnect"} = Connections.get(user, "rocketchat")
    refute_received {:token_request, _, _}
  end

  defp update_expiry(user, system) do
    user
    |> Connections.get(system)
    |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(:second), 15))
    |> Repo.update!()
  end
end
