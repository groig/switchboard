defmodule SwitchboardWeb.MicrosoftAuthControllerTest do
  use SwitchboardWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Switchboard.UpstreamOAuthFixtures

  alias Switchboard.{Audit, Connections, Microsoft, Repo, Scope, Upstreams}
  alias Switchboard.Connections.OAuthClient
  alias Switchboard.Workflows.Help

  @scope "openid email offline_access User.Read Mail.Read"

  setup %{conn: conn} do
    user = user_fixture()
    %{conn: log_in_user(conn, user), user: user, scope: Scope.for_user(user)}
  end

  defp provider(user, opts \\ []) do
    enable_oauth([:microsoft])
    test = self()

    Req.Test.stub(Upstreams, fn conn ->
      case {conn.method, conn.host, conn.request_path} do
        {"POST", "login.microsoftonline.com", "/test-tenant/oauth2/v2.0/token"} ->
          {conn, form} = read_form(conn)
          send(test, {:token, form})

          case form["grant_type"] do
            "authorization_code" ->
              Req.Test.json(conn, %{
                access_token: "test-access",
                refresh_token: "test-refresh",
                expires_in: 60
              })

            "refresh_token" ->
              if opts[:reject] do
                send_resp(conn, 400, "")
              else
                Req.Test.json(conn, %{
                  access_token: "new-access",
                  refresh_token: "new-refresh",
                  expires_in: 3600
                })
              end
          end

        {"GET", "graph.microsoft.com", "/v1.0/me"} ->
          send(test, {:profile, get_req_header(conn, "authorization")})
          Req.Test.json(conn, %{mail: user.email, id: "test-id"})
      end
    end)
  end

  test "only a complete single-tenant configuration enables the connection", %{
    conn: conn,
    scope: scope
  } do
    assert redirected_to(get(conn, ~p"/auth/microsoft")) == "/connections"
    assert redirected_to(get(conn, ~p"/auth/microsoft/callback")) == "/connections"
    {:ok, page, _} = live(conn, ~p"/connections")
    render_async(page)
    refute has_element?(page, "#connection-microsoft")
    assert {:ok, %{facts: facts}} = Help.build(scope, %{}, %{})
    refute facts =~ "Microsoft"

    enable_oauth([:microsoft])
    config = Application.fetch_env!(:switchboard, Upstreams)

    for {key, value} <- [
          tenant_id: nil,
          oauth_client_id: "",
          oauth_client_secret: nil,
          oauth_client_secret: "   ",
          tenant_id: "common",
          tenant_id: "../other"
        ] do
      Application.put_env(:switchboard, Upstreams, put_in(config, [:microsoft, key], value))
      refute "microsoft" in Upstreams.systems()
      refute OAuthClient.connect_path("microsoft")
    end
  end

  test "connects from the signed-in page with state and S256, checks identity and encrypts both tokens",
       %{conn: conn, user: user, scope: scope} do
    provider(user)
    {:ok, page, _} = live(conn, ~p"/connections")
    render_async(page)
    assert has_element?(page, "#connect-microsoft[href='/auth/microsoft']")
    refute has_element?(page, "#link-microsoft")
    assert {:error, :not_linkable} = Connections.link(scope, "microsoft", %{})
    assert {:ok, %{facts: facts}} = Help.build(scope, %{}, %{})
    assert facts =~ "connections#connection-microsoft"

    started = get(conn, ~p"/auth/microsoft", %{"system" => "outline"})
    url = URI.parse(redirected_to(started))
    assert url.scheme == "https"
    assert url.host == "login.microsoftonline.com"
    assert url.path == "/test-tenant/oauth2/v2.0/authorize"
    query = URI.decode_query(url.query)
    assert query["scope"] == @scope
    assert query["client_id"] == "demo-client"
    assert query["redirect_uri"] == Switchboard.OAuth.issuer() <> "/auth/microsoft/callback"
    assert query["response_type"] == "code"
    assert query["code_challenge_method"] == "S256"
    assert byte_size(query["state"]) >= 43
    refute query["client_secret"]

    finish = fn state ->
      recycle(started)
      |> Map.put(:secret_key_base, started.secret_key_base)
      |> get(~p"/auth/microsoft/callback", %{"state" => state, "code" => "test-code"})
    end

    finish.("wrong")
    refute_received {:token, _}
    assert redirected_to(finish.(query["state"])) == "/connections#connection-microsoft"

    assert_received {:token,
                     %{
                       "grant_type" => "authorization_code",
                       "code" => "test-code",
                       "client_id" => "demo-client",
                       "client_secret" => "demo-client-secret",
                       "scope" => @scope
                     } = form}

    assert form["redirect_uri"] == query["redirect_uri"]

    assert query["code_challenge"] ==
             OAuthClient.pkce_params(form["code_verifier"])["code_challenge"]

    assert_received {:profile, ["Bearer test-access"]}
    finish.(query["state"])
    refute_received {:token, _}

    assert %{id: id, kind: "oauth", status: "ok", identity_matches: true} =
             Connections.get(user, "microsoft")

    [[raw]] =
      Repo.query!("SELECT secret FROM connections WHERE id = $1", [Ecto.UUID.dump!(id)]).rows

    refute raw =~ "test-access"
    refute raw =~ "test-refresh"
    assert {:ok, %{facts: facts}} = Help.build(scope, %{}, %{})
    assert facts =~ "| Microsoft | linked |"
    assert {:ok, :revocation_unsupported} = Connections.unlink(scope, "microsoft")
    refute Connections.get(user, "microsoft")
  end

  test "refuses another account", %{conn: conn, user: user, scope: scope} do
    provider(user_fixture())
    connect_microsoft(conn)
    refute Connections.get(user, "microsoft")

    assert [%{action: "connection.oauth_failed", error: "identity_mismatch"} | _] =
             Audit.list_mine(scope)
  end

  test "refreshes before expiry and only sends delegated requests to the caller's profile and mailbox",
       %{conn: conn, user: user} do
    provider(user)
    connect_microsoft(conn)
    assert {:ok, cred} = Connections.credential(user, "microsoft")

    for path <- [
          "/v1.0/users/other/messages",
          "/api/messages",
          "/v1.0/me/../users",
          "https://example.invalid/"
        ] do
      assert {:error, :unauthorized} = Upstreams.request_as(:microsoft, cred, url: path)
    end

    assert {:error, :unauthorized} =
             Upstreams.request_as(:microsoft, cred, url: "/v1.0/me/messages", method: :post)

    assert {:ok, _} = Microsoft.identity(cred)

    assert_received {:token,
                     %{
                       "grant_type" => "refresh_token",
                       "refresh_token" => "test-refresh",
                       "scope" => @scope
                     }}

    assert_received {:profile, ["Bearer new-access"]}
    assert %{secret: %{"refresh_token" => "new-refresh"}} = Connections.get(user, "microsoft")
    assert {:ok, _} = Microsoft.identity(cred)
    refute_received {:token, %{"grant_type" => "refresh_token"}}
  end

  test "refresh failure persists reconnect status and shows the OAuth link", %{
    conn: conn,
    user: user,
    scope: scope
  } do
    provider(user, reject: true)
    connected = connect_microsoft(conn)
    assert {:ok, cred} = Connections.credential(user, "microsoft")
    assert {:error, :needs_reconnect} = Microsoft.identity(cred)
    assert %{status: "needs_reconnect"} = Connections.get(user, "microsoft")
    assert {:error, :needs_reconnect} = Connections.credential(user, "microsoft")
    assert {:ok, %{facts: facts}} = Help.build(scope, %{}, %{})
    assert facts =~ "/auth/microsoft)"
    {:ok, view, _} = live(recycle(connected), ~p"/start")
    render_async(view)
    assert has_element?(view, "#start-connect-microsoft[href='/auth/microsoft']")
    refute has_element?(view, "#start-token-microsoft")
  end
end
