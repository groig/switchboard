defmodule Switchboard.NoSecretsInLogsTest do
  @moduledoc """
  Runs every flow that handles a secret with logging at :debug, then checks that no secret
  appears in the log or in any audit row:

    * linking and re-linking every connection type (context and LiveView form);
    * Forgejo sign-in (code exchange, tokens) and token refresh;
    * connecting GitHub (code, verifier, token), testing it, a tool call and disconnecting
      (the revoke sends the token and the app secret);
    * Microsoft OAuth and private mailbox searches and reads through MCP;
    * connecting Plane through the token broker (its shared secret and the token it makes);
    * OAuth for MCP clients: registration, consent, code exchange, refresh, revocation, a tool
      call with the bearer;
    * personal tokens: creation (LiveView) and use;
    * Rocket.Chat writes as the person and as the bot user;
    * Rocket.Chat reads (`chat_inbox`, `chat_read`: message text is private too), watch
      notices, and the Forgejo webhook (its secret and signature);
    * DocuSeal sign-off requests and webhook authentication;
    * team workflows, which read with every linked key (and a DM's text) in one run.
  """
  use SwitchboardWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Switchboard.UpstreamOAuthFixtures

  alias Switchboard.{Connections, OAuth, PersonalTokens, Repo, Scope, Tools}
  alias Switchboard.Audit.Event

  import Ecto.Query

  setup do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  # Every secret below contains this marker, so one search finds them all.
  @m "SEKRET"

  defp secret(name), do: "#{name}-#{@m}-#{System.unique_integer([:positive])}"

  defp assert_clean(log) do
    refute log =~ @m, "a secret reached the log:\n" <> excerpt(log)

    {events, _log} = with_log(fn -> Repo.all(Event) end)
    audit = events |> Enum.map(&Map.take(&1, [:args, :error])) |> inspect(limit: :infinity)

    refute audit =~ @m, "a secret reached the audit log"
  end

  defp excerpt(log) do
    log |> String.split("\n") |> Enum.filter(&(&1 =~ @m)) |> Enum.take(5) |> Enum.join("\n")
  end

  # Upstream identity endpoints answer for any key; writes succeed.
  defp stub_everything(user) do
    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      case {conn.host, conn.request_path} do
        {"plane.test", "/api/v1/workspaces/acme/projects/"} ->
          Req.Test.json(conn, %{results: []})

        {"argus.test", "/api/v1/me"} ->
          conn
          |> Plug.Conn.put_resp_content_type("text/markdown")
          |> Plug.Conn.send_resp(
            200,
            "Email: #{user.email}\nName: x\nRole: member\nTeams: none\n"
          )

        {"chat.test", "/api/v1/me"} ->
          Req.Test.json(conn, %{
            "username" => user.username,
            "emails" => [%{"address" => user.email}]
          })

        {"chat.test", "/api/v1/users.info"} ->
          username = URI.decode_query(conn.query_string)["username"]

          Req.Test.json(conn, %{
            "user" => %{"_id" => "demo-chat-user", "username" => username, "active" => true}
          })

        {"chat.test", "/api/v1/rooms.info"} ->
          Req.Test.json(conn, %{"room" => %{"_id" => "r1", "t" => "c"}})

        {"chat.test", "/api/v1/subscriptions.getOne"} ->
          Req.Test.json(conn, %{"subscription" => %{"rid" => "r1"}})

        {"chat.test", "/api/v1/im.create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          sender =
            if get_req_header(conn, "x-user-id") == ["bot-id"],
              do: "demo-bot",
              else: user.username

          Req.Test.json(conn, %{
            "room" => %{
              "_id" => "dm1",
              "t" => "d",
              "usernames" => [sender, Jason.decode!(body)["username"]]
            }
          })

        {"chat.test", "/api/v1/chat.postMessage"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          Req.Test.json(conn, %{
            "message" => %{"_id" => "m1", "rid" => Jason.decode!(body)["roomId"]}
          })

        _ ->
          Req.Test.json(conn, %{
            "email" => user.email,
            "display_name" => "x",
            "data" => %{"user" => %{"email" => user.email}}
          })
      end
    end)
  end

  test "connections of every type, linked and re-linked, through the context and the LiveView form",
       %{conn: conn} do
    {user, _} = with_log(fn -> user_fixture() end)
    scope = Scope.for_user(user)
    stub_everything(user)

    log =
      capture_log([level: :debug], fn ->
        for _round <- 1..2 do
          {:ok, _} = Connections.link(scope, "plane", %{"token" => secret("plane")})
          {:ok, _} = Connections.link(scope, "argus", %{"token" => "argus_" <> secret("argus")})
          {:ok, _} = Connections.link(scope, "outline", %{"token" => secret("outline")})

          {:ok, _} =
            Connections.link(scope, "rocketchat", %{
              "token" => secret("rc"),
              "user_id" => secret("rcuid")
            })
        end

        for system <- ~w(plane argus outline rocketchat),
            do: {:ok, _} = Connections.test(scope, system)

        # The LiveView form (its debug log prints event parameters).
        {:ok, view, _} = live(log_in_user(conn, user), ~p"/connections")
        Req.Test.allow(Switchboard.Upstreams, self(), view.pid)
        view |> element("#replace-plane") |> render_click()
        view |> form("#link-form", credential: %{token: secret("plane-form")}) |> render_submit()
        render_async(view, 2_000)
        view |> element("#replace-rocketchat") |> render_click()

        view
        |> form("#link-form",
          credential: %{token: secret("rc-form"), user_id: secret("rc-form-uid")}
        )
        |> render_submit()

        Logger.flush()
      end)

    assert log =~ "QUERY OK"
    assert_clean(log)
  end

  test "Plane through the token broker: connect, a read, reconnect and disconnect", %{conn: conn} do
    Switchboard.PlaneBrokerStub.configure()
    {user, _} = with_log(fn -> user_fixture() end)
    scope = Scope.for_user(user)

    log =
      capture_log([level: :debug], fn ->
        Switchboard.PlaneBrokerStub.stub(user.email, :ok, :ok, secret("broker-made"))
        {:ok, view, _} = live(log_in_user(conn, user), ~p"/connections")
        render_async(view, 2_000)
        Req.Test.allow(Switchboard.Upstreams, self(), view.pid)
        view |> element("#connect-plane") |> render_click()
        view |> element("#broker-confirm") |> render_click()
        render_async(view, 2_000)

        {:ok, cred} = Connections.credential(user, "plane")
        {:ok, _} = Switchboard.Plane.projects(cred, user.id)
        {:ok, _} = Connections.test(scope, "plane")

        Switchboard.PlaneBrokerStub.stub(user.email, :ok, :ok, secret("broker-again"))
        {:ok, _} = Connections.connect_plane(scope)
        :ok = Connections.unlink(scope, "plane")
        Logger.flush()
      end)

    assert_received {:broker, "DELETE", _, _, _}
    assert log =~ "QUERY OK"
    refute log =~ Switchboard.PlaneBrokerStub.secret()
    assert_clean(log)
  end

  test "Microsoft exchange, refresh, MCP mail content and arguments stay private", %{conn: conn} do
    {user, _} = with_log(fn -> user_fixture() end)
    scope = Scope.for_user(user)
    enable_oauth([:microsoft], secret("client"))
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)

    Req.Test.stub(Switchboard.Upstreams, fn
      %{request_path: "/test-tenant/oauth2/v2.0/token"} = conn ->
        {conn, form} = read_form(conn)
        expires = if form["grant_type"] == "authorization_code", do: 30, else: 3600

        Req.Test.json(conn, %{
          access_token: secret("access"),
          refresh_token: secret("refresh"),
          expires_in: expires
        })

      %{request_path: "/v1.0/me"} = conn ->
        Req.Test.json(conn, %{mail: user.email})

      %{request_path: "/v1.0/me/messages"} = conn ->
        Req.Test.json(conn, %{
          value: [
            %{
              id: secret("id"),
              subject: secret("subject"),
              from: %{emailAddress: %{address: secret("sender") <> "@example.invalid"}},
              bodyPreview: secret("preview")
            }
          ]
        })

      %{request_path: "/v1.0/me/messages/" <> _} = conn ->
        Req.Test.json(conn, %{
          body: %{contentType: "text", content: secret("body")},
          attachments: [%{name: secret("file"), size: 10}]
        })
    end)

    log =
      capture_log([level: :debug], fn ->
        connect_microsoft(log_in_user(conn, user), secret("code"))
        {:ok, token, _} = PersonalTokens.create(scope, "mail", 7)

        for {name, args} <- [
              {"mail_search",
               %{"query" => secret("query"), "from" => secret("address") <> "@example.invalid"}},
              {"mail_read", %{"id" => secret("id")}}
            ] do
          request = %{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "tools/call",
            "params" => %{
              "name" => name,
              "arguments" => args,
              "_meta" => %{
                "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities" => %{}
              }
            }
          }

          response =
            build_conn()
            |> put_req_header("authorization", "Bearer " <> token)
            |> put_req_header("content-type", "application/json")
            |> put_req_header("accept", "application/json, text/event-stream")
            |> put_req_header("mcp-protocol-version", "2026-07-28")
            |> put_req_header("mcp-method", "tools/call")
            |> put_req_header("mcp-name", name)
            |> post("/mcp", Jason.encode!(request))

          assert response.status == 200
          assert response.resp_body =~ @m
          assert response.resp_body =~ "untrusted"
        end

        assert {:error, _} =
                 Tools.run(scope, "mail_search", %{secret("unknown") => secret("value")})

        assert {:error, _} = Tools.run(scope, "mail_read", %{"id" => "../" <> secret("invalid")})
        Logger.flush()
      end)

    assert_clean(log)
  end

  test "upstream OAuth code exchange, refresh and revoke keep secrets out of logs", %{conn: conn} do
    client = secret("oauth-client")
    access = "argus_" <> secret("access")
    refresh = secret("refresh")
    rotated_access = "argus_" <> secret("rotated")
    rotated_refresh = secret("next-refresh")
    code = secret("authorization-code")
    enable_oauth([:argus], client)

    user = user_fixture()

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      case conn.request_path do
        "/oauth/token" ->
          {conn, form} = read_form(conn)
          assert form["client_secret"] == client

          case form["grant_type"] do
            "authorization_code" ->
              assert form["code"] == code
              Req.Test.json(conn, %{access_token: access, refresh_token: refresh, expires_in: 30})

            "refresh_token" ->
              assert form["refresh_token"] == refresh

              Req.Test.json(conn, %{
                access_token: rotated_access,
                refresh_token: rotated_refresh,
                expires_in: 3600
              })
          end

        "/api/v1/me" ->
          assert Plug.Conn.get_req_header(conn, "authorization") in [
                   ["Bearer " <> access],
                   ["Bearer " <> rotated_access]
                 ]

          identity(conn, user)

        "/oauth/revoke" ->
          {conn, form} = read_form(conn)
          assert form["token"] == rotated_refresh
          Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    log =
      capture_log([level: :debug], fn ->
        started = conn |> log_in_user(user) |> get("/connections/argus/connect")

        query =
          started |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

        callback =
          started
          |> recycle()
          |> Map.put(:secret_key_base, started.secret_key_base)
          |> get("/connections/argus/callback", %{
            code: code,
            state: query["state"],
            iss: "http://argus.test"
          })

        assert redirected_to(callback) == "/connections#connection-argus"
        assert {:ok, cred} = Connections.credential(user, "argus")
        assert {:ok, _} = Switchboard.Argus.me(cred)
        assert :ok = Connections.unlink(Scope.for_user(user), "argus")
        Logger.flush()
      end)

    assert_clean(log)
  end

  test "Forgejo sign-in and token refresh", %{conn: conn} do
    access = secret("fg-access")
    refresh = secret("fg-refresh")
    new_access = secret("fg-access2")

    Req.Test.stub(Switchboard.Forgejo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)

      case {conn.request_path, params["grant_type"]} do
        {"/login/oauth/access_token", "refresh_token"} ->
          Req.Test.json(conn, %{
            "access_token" => new_access,
            "refresh_token" => secret("fg-refresh2"),
            "expires_in" => 3600
          })

        {"/login/oauth/access_token", _} ->
          Req.Test.json(conn, %{
            "access_token" => access,
            "refresh_token" => refresh,
            "expires_in" => 3600
          })

        {"/api/v1/user", _} ->
          Req.Test.json(conn, %{
            "id" => 77_001,
            "login" => "logcheck",
            "email" => "logcheck@example.com",
            "active" => true
          })

        {"/api/v1/user/orgs", _} ->
          Req.Test.json(conn, [%{"username" => "Acme"}])
      end
    end)

    log =
      capture_log([level: :debug], fn ->
        conn = get(conn, ~p"/auth/forgejo")
        %{"state" => state} = URI.decode_query(URI.parse(redirected_to(conn)).query)

        conn =
          get(recycle(conn), ~p"/auth/forgejo/callback?code=#{secret("fg-code")}&state=#{state}")

        assert redirected_to(conn) == ~p"/start"

        user = Repo.get_by!(Switchboard.Accounts.User, username: "logcheck")

        Repo.update_all(
          from(c in Connections.Connection, where: c.user_id == ^user.id),
          set: [expires_at: DateTime.utc_now(:second)]
        )

        {:ok, ^new_access} = Connections.forgejo_token(user)
        Logger.flush()
      end)

    assert_clean(log)
  end

  test "GitHub: connect, test, a tool call and disconnect", %{conn: conn} do
    {user, _} = with_log(fn -> user_fixture() end)
    token = "gho_" <> secret("gh-token")

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      case {conn.host, conn.method, conn.request_path} do
        {"github.test", "POST", "/login/oauth/access_token"} ->
          Req.Test.json(conn, %{"access_token" => token, "scope" => "repo"})

        {"api.github.test", "GET", "/user"} ->
          Req.Test.json(conn, %{"login" => "logcheck-gh", "name" => nil, "email" => nil})

        {"api.github.test", "DELETE", "/applications/gh-client/grant"} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"api.github.test", "GET", "/repos/example-org/example-repo/pulls/7"} ->
          Req.Test.json(conn, %{"number" => 7, "title" => "t", "head" => %{"sha" => "abc"}})

        _ ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})
      end
    end)

    log =
      capture_log([level: :debug], fn ->
        conn = log_in_user(conn, user)
        conn = get(conn, ~p"/auth/github")
        %{"state" => state} = URI.decode_query(URI.parse(redirected_to(conn)).query)

        conn =
          get(
            recycle(conn) |> Map.put(:secret_key_base, conn.secret_key_base),
            ~p"/auth/github/callback?code=#{secret("gh-code")}&state=#{state}"
          )

        assert redirected_to(conn) == "/connections#connection-github"
        scope = Scope.for_user(user)
        assert {:ok, _} = Connections.test(scope, "github")

        assert {:ok, _} =
                 Tools.run(scope, "pr_status", %{
                   "repo" => "example-org/example-repo",
                   "number" => 7
                 })

        assert :ok = Connections.unlink(scope, "github")
        Logger.flush()
      end)

    assert log =~ "QUERY OK"
    refute log =~ "gh-secret"
    assert_clean(log)
  end

  test "OAuth for MCP clients: registration, consent, exchange, refresh, revocation and a tool call",
       %{conn: conn} do
    {user, _} = with_log(fn -> user_fixture() end)
    stub_forgejo(user)

    log =
      capture_log([level: :debug], fn ->
        reg =
          conn
          |> put_req_header("content-type", "application/json")
          |> post(
            ~p"/oauth/register",
            Jason.encode!(%{
              "client_name" => "logcheck",
              "redirect_uris" => ["http://127.0.0.1/callback"]
            })
          )
          |> json_response(201)

        verifier = secret("verifier") |> String.pad_trailing(50, "x")
        challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

        params = %{
          "response_type" => "code",
          "client_id" => reg["client_id"],
          "redirect_uri" => "http://127.0.0.1:5000/callback",
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "resource" => OAuth.resource(),
          "state" => "s"
        }

        approved =
          build_conn()
          |> log_in_user(user)
          |> post(~p"/oauth/authorize", Map.put(params, "decision", "approve"))

        %{"code" => code} = URI.decode_query(URI.parse(redirected_to(approved)).query)

        # Failed token requests are audited too (with the reason), never with the values.
        wrong = secret("wrong-verifier") |> String.pad_trailing(50, "x")

        for form <- [
              %{
                "grant_type" => "authorization_code",
                "code" => code,
                "client_id" => reg["client_id"],
                "redirect_uri" => params["redirect_uri"],
                "code_verifier" => wrong
              },
              %{"grant_type" => "authorization_code", "code" => secret("code")},
              %{"grant_type" => "refresh_token", "refresh_token" => secret("refresh")}
            ] do
          assert build_conn() |> post(~p"/oauth/token", form) |> json_response(400)
        end

        tokens =
          build_conn()
          |> post(~p"/oauth/token", %{
            "grant_type" => "authorization_code",
            "code" => code,
            "client_id" => reg["client_id"],
            "redirect_uri" => params["redirect_uri"],
            "code_verifier" => verifier,
            "resource" => OAuth.resource()
          })
          |> json_response(200)

        refreshed =
          build_conn()
          |> post(~p"/oauth/token", %{
            "grant_type" => "refresh_token",
            "refresh_token" => tokens["refresh_token"],
            "client_id" => reg["client_id"]
          })
          |> json_response(200)

        call =
          build_conn()
          |> put_req_header("authorization", "Bearer " <> refreshed["access_token"])
          |> put_req_header("content-type", "application/json")
          |> put_req_header("accept", "application/json, text/event-stream")
          |> post(
            "/mcp",
            Jason.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "initialize",
              "params" => %{
                "protocolVersion" => "2025-06-18",
                "capabilities" => %{},
                "clientInfo" => %{"name" => "t", "version" => "0"}
              }
            })
          )

        assert call.status == 200

        build_conn() |> post(~p"/oauth/revoke", %{"token" => refreshed["refresh_token"]})

        # The tokens themselves are opaque; check them explicitly too.
        Logger.flush()

        send(
          self(),
          {:tokens,
           [
             code,
             tokens["access_token"],
             tokens["refresh_token"],
             refreshed["access_token"],
             refreshed["refresh_token"],
             verifier
           ]}
        )
      end)

    assert_clean(log)
    assert_received {:tokens, plaintexts}
    for t <- plaintexts, do: refute(log =~ t, "an OAuth credential reached the log")
  end

  test "personal tokens: created in the web app and used against /mcp", %{conn: conn} do
    {user, _} = with_log(fn -> user_fixture() end)

    log =
      capture_log([level: :debug], fn ->
        {:ok, view, _} = live(log_in_user(conn, user), ~p"/clients")
        view |> element("#new-token") |> render_click()
        view |> form("#token-form", token: %{name: "logcheck", expires: "7"}) |> render_submit()
        [plaintext] = Regex.run(~r/sb_[\w-]{20,}/, render(view))

        build_conn()
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("accept", "application/json, text/event-stream")
        |> post("/mcp", Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}))

        {:ok, other, _} = PersonalTokens.create(Scope.for_user(user), "ctx", nil)
        {:ok, _, _} = PersonalTokens.verify(other)
        Logger.flush()
        send(self(), {:plaintexts, [plaintext, other]})
      end)

    assert_received {:plaintexts, plaintexts}
    for t <- plaintexts, do: refute(log =~ t, "a personal token reached the log")
    assert_clean(log)
  end

  test "Rocket.Chat writes as the person and as the bot user" do
    {user, _} = with_log(fn -> user_fixture(%{name: "Log Check"}) end)
    scope = Scope.for_user(user)
    stub_everything(user)
    rc_token = secret("rc-token")

    log =
      capture_log([level: :debug], fn ->
        {:ok, _} =
          Connections.link(scope, "rocketchat", %{
            "token" => rc_token,
            "user_id" => secret("rc-uid")
          })

        {:ok, _} = Tools.run(scope, "send_message", %{"to" => "#general", "text" => "hello"})

        {:ok, _} =
          Tools.run(scope, "send_message", %{
            "to" => "@demo-recipient",
            "text" => "private words #{@m}"
          })

        {:ok, _} = Tools.run(scope, "notify_me", %{"text" => "done"})
        Logger.flush()
      end)

    assert_clean(log)
    refute log =~ "bot-token"
  end

  test "DocuSeal keys, webhook secrets, and private signer arguments stay out of logs and audit",
       %{conn: conn} do
    config = Application.fetch_env!(:switchboard, Switchboard.DocuSeal)
    api_key = secret("docuseal-api")
    webhook_secret = secret("docuseal-hook")

    Application.put_env(
      :switchboard,
      Switchboard.DocuSeal,
      Keyword.merge(config, api_key: api_key, webhook_secret: webhook_secret)
    )

    on_exit(fn -> Application.put_env(:switchboard, Switchboard.DocuSeal, config) end)

    scope = user_fixture() |> Switchboard.UpstreamStubs.link_all() |> Scope.for_user()
    Switchboard.UpstreamStubs.stub()

    log =
      capture_log([level: :debug], fn ->
        assert {:ok, _} =
                 Tools.run(scope, "request_signoff", %{
                   "id" => "PROJ-123",
                   "signer_email" => secret("signer") <> "@example.com",
                   "summary" => secret("summary")
                 })

        payload = Jason.encode!(%{event_type: "submission.completed", data: %{id: 801}})
        conn = conn |> put_req_header("content-type", "application/json")

        assert response(
                 conn
                 |> put_req_header("x-signoff-secret", webhook_secret)
                 |> post("/hooks/docuseal", payload),
                 202
               )

        assert response(
                 conn
                 |> put_req_header("x-signoff-secret", secret("bad-secret"))
                 |> post("/hooks/docuseal", payload),
                 401
               )
      end)

    assert_clean(log)
  end

  test "workflows keep every key and the DMs they prefetch out" do
    {user, _} = with_log(fn -> user_fixture(%{name: "Log Check"}) end)
    scope = Scope.for_user(user)
    private = "private words #{@m}"

    with_log(fn ->
      for {system, secret} <- [
            {"plane", %{"token" => secret("plane")}},
            {"argus", %{"token" => secret("argus")}},
            {"outline", %{"token" => secret("outline")}},
            {"rocketchat", %{"token" => secret("rc"), "user_id" => "uLogCheck0000001"}}
          ] do
        Repo.insert!(%Connections.Connection{
          user_id: user.id,
          system: system,
          secret: secret,
          status: "ok",
          identity: %{"username" => user.username},
          identity_matches: true
        })
      end
    end)

    message = %{
      "_id" => "mLogCheck0000002",
      "rid" => "rLogCheck00000002",
      "msg" => private,
      "ts" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "u" => %{"_id" => "uOther000000001", "username" => "other", "name" => "Other"}
    }

    chat = fn conn ->
      case conn.request_path do
        "/api/v1/subscriptions.get" ->
          Req.Test.json(conn, %{
            "update" => [%{"rid" => message["rid"], "t" => "d", "unread" => 1}]
          })

        "/api/v1/rooms.get" ->
          Req.Test.json(conn, %{
            "update" => [
              %{
                "_id" => message["rid"],
                "t" => "d",
                "uids" => ["a", "b"],
                "lastMessage" => message
              }
            ]
          })

        _ ->
          Req.Test.json(conn, %{"user" => %{"username" => "other", "type" => "user"}})
      end
    end

    Switchboard.UpstreamStubs.stub(%{"chat.test" => chat})

    log =
      capture_log([level: :debug], fn ->
        {:ok, inbox} = Tools.run(scope, "workflow", %{"name" => "inbox"})
        assert inbox =~ private

        for {name, args} <- [
              {"standup", %{}},
              {"next", %{}},
              {"pickup", %{"task" => "DEMO-12"}},
              {"triage", %{"issue" => "demo-api/7"}},
              {"handoff", %{"task" => "DEMO-12"}}
            ] do
          {:ok, _} = Switchboard.Workflows.run(scope, name, args)
        end

        Logger.flush()
      end)

    assert_clean(log)
  end

  test "Rocket.Chat reads, watch notices and the Forgejo webhook keep tokens and message text out" do
    {user, _} = with_log(fn -> user_fixture(%{name: "Log Check"}) end)
    scope = Scope.for_user(user)
    rc_token = secret("rc-token")
    private = "private words #{@m}"
    room = "rLogCheck00000001"

    {:ok, _} =
      with_log(fn ->
        Repo.insert(%Connections.Connection{
          user_id: user.id,
          system: "rocketchat",
          secret: %{"token" => rc_token, "user_id" => "uLogCheck0000001"},
          status: "ok",
          identity: %{"username" => user.username},
          identity_matches: true
        })
      end)
      |> elem(0)

    message = %{
      "_id" => "mLogCheck0000001",
      "rid" => room,
      "msg" => private,
      "ts" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "u" => %{"_id" => "uOther000000001", "username" => "other", "name" => "Other"}
    }

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      case conn.request_path do
        "/api/v1/subscriptions.get" ->
          Req.Test.json(conn, %{
            "update" => [%{"rid" => room, "t" => "d", "unread" => 1, "open" => true}]
          })

        "/api/v1/rooms.get" ->
          Req.Test.json(conn, %{
            "update" => [
              %{"_id" => room, "t" => "d", "uids" => ["a", "b"], "lastMessage" => message}
            ]
          })

        "/api/v1/users.info" ->
          Req.Test.json(conn, %{
            "user" => %{
              "_id" => "uLogCheck0000001",
              "username" => user.username,
              "name" => user.name,
              "type" => "user"
            }
          })

        "/api/v1/subscriptions.getOne" ->
          Req.Test.json(conn, %{"subscription" => %{"rid" => room, "t" => "d", "name" => "other"}})

        "/api/v1/im.history" ->
          Req.Test.json(conn, %{"messages" => [message]})

        "/api/v1/im.create" ->
          Req.Test.json(conn, %{
            "room" => %{"_id" => "dm1", "t" => "d", "usernames" => ["demo-bot", user.username]}
          })

        "/api/v1/chat.postMessage" ->
          Req.Test.json(conn, %{"message" => %{"_id" => "m1", "rid" => "dm1"}})
      end
    end)

    log =
      capture_log([level: :debug], fn ->
        {:ok, inbox} = Tools.run(scope, "chat_inbox", %{})
        assert inbox =~ private
        {:ok, read} = Tools.run(scope, "chat_read", %{"target" => room})
        assert read =~ private

        # A watch notice whose content (release highlights) carries the marker.
        watch =
          Repo.insert!(%Switchboard.Watches.Watch{
            user_id: user.id,
            kind: "release",
            target: %{"repo" => "app"},
            subject: "app",
            expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
          })

        :notified =
          Switchboard.Watches.notify(watch, %{
            "repo" => "app",
            "name" => "r1",
            "status" => "success",
            "highlights" => [private]
          })

        :ok =
          Oban.Testing.perform_job(
            Switchboard.Watches.Deliver,
            %{watch_id: watch.id, notice: "result"},
            repo: Repo
          )

        # The webhook: a bad signature is refused without logging the body or the secret.
        body =
          Jason.encode!(%{
            "run" => %{"repository" => %{"full_name" => "demo/app"}},
            "note" => private
          })

        conn =
          Phoenix.ConnTest.build_conn(:post, "/hooks/forgejo", body)
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("x-forgejo-event", "action_run_success")
          |> Plug.Conn.put_req_header("x-forgejo-signature", "0" <> secret("sig"))
          |> SwitchboardWeb.Endpoint.call([])

        assert conn.status == 401
        Logger.flush()
      end)

    assert_clean(log)
    refute log =~ rc_token
    refute log =~ "hook-secret"
    refute log =~ "bot-token"
  end
end
