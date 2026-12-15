defmodule Switchboard.WriteToolsTest do
  # Write tools and notify_me against synthetic upstreams, plus the policy matrix.
  use Switchboard.DataCase, async: true

  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs, only: [stub: 0, stub: 1, link_all: 1]

  alias Switchboard.{Controls, Scope, Tools}
  alias Switchboard.Connections.Connection

  setup do
    user =
      user_fixture(%{
        username: "ana",
        name: "Ana García",
        forgejo_id: 800_000 + System.unique_integer([:positive])
      })
      |> link_all()

    Repo.insert!(%Connection{
      user_id: user.id,
      system: "rocketchat",
      secret: %{"token" => "rc-personal-#{user.id}", "user_id" => "rc-uid-ana"},
      status: "ok",
      identity: %{"username" => "ana"},
      identity_matches: true
    })

    admin = %{user_fixture() | admin: true}

    {:ok,
     scope: Scope.for_user(user, client_name: "test"), user: user, admin: Scope.for_user(admin)}
  end

  @writes %{
    "plane_comment" => {%{"id" => "DEMO-12", "text" => "Ready for QA"}, :plane},
    "plane_set_state" => {%{"id" => "DEMO-12", "state" => "in review"}, :plane},
    "plane_create_item" =>
      {%{"project" => "DEMO", "title" => "New thing", "description" => "Body"}, :plane},
    "plane_update_item" => {%{"id" => "DEMO-12", "priority" => "urgent"}, :plane},
    "request_signoff" =>
      {%{"id" => "PROJ-123", "signer_email" => "requester@example.com"}, :plane},
    "error_resolve" => {%{"project" => "demo-api", "id" => "7"}, :argus},
    "error_ignore" => {%{"project" => "demo-api", "id" => "7"}, :argus},
    "docs_draft" => {%{"title" => "QA handoff", "text" => "## Steps"}, :outline},
    "docs_update" =>
      {%{
         "id" => "s3c710nDoc",
         "mode" => "append",
         "text" => "More",
         "confirm" => true,
         "revision" => 7
       }, :outline},
    "docs_publish" => {%{"id" => "x1Y2z3W4v5"}, :outline},
    "send_message" => {%{"to" => "#demo-dev", "text" => "Ready for QA"}, :rocketchat},
    "notify_me" => {%{"text" => "CI passed"}, nil}
  }

  # Writes that only affect the caller (Switchboard's own watches): no upstream write, no
  # "confirm first" text, but the same read-only mode, kill switches and own-credential rule.
  @local %{
    "watch_ci" => {%{"repo" => "demo/app", "pr" => 42, "next_run" => true}, :forgejo},
    "watch_task" => {%{"id" => "DEMO-12"}, :plane},
    "watch_release" => {%{"repo" => "app"}, nil},
    "cancel_watch" => {%{"id" => "00000000-0000-0000-0000-000000000000"}, nil}
  }

  @all Map.merge(@writes, @local)

  test "every write tool in the registry is covered by the policy matrix below" do
    writes =
      for mod <- Tools.all(),
          not mod.annotations()[:read_only],
          not String.starts_with?(mod.name(), "test_"),
          do: mod.name()

    assert Enum.sort(writes) == Enum.sort(Map.keys(@all))
  end

  describe "policy matrix" do
    for {tool, {args, system}} <- @all do
      if system do
        test "#{tool} refuses without the person's own #{system} connection and never falls back",
             %{user: user} do
          stub()

          Repo.delete_all(
            from c in Connection,
              where: c.user_id == ^user.id and c.system == ^Atom.to_string(unquote(system))
          )

          scope = Scope.for_user(user)

          assert {:error, msg} = Tools.run(scope, unquote(tool), unquote(Macro.escape(args)))
          assert msg =~ "not connected"
          refute_received {:upstream_write, _, _, _, _, _}
        end
      end

      test "#{tool} is blocked by read-only mode", %{scope: scope, admin: admin} do
        stub()
        {:ok, _} = Controls.update_global(admin, %{read_only: true})
        assert {:error, msg} = Tools.run(scope, unquote(tool), unquote(Macro.escape(args)))
        assert msg =~ "read-only"
        refute_received {:upstream_write, _, _, _, _, _}
        refute Enum.any?(Tools.available(scope), &(&1.name() == unquote(tool)))
      end

      test "#{tool} is blocked by its kill switch", %{scope: scope, admin: admin} do
        stub()
        {:ok, _} = Controls.update_tool(admin, unquote(tool), %{enabled: false})
        assert {:error, msg} = Tools.run(scope, unquote(tool), unquote(Macro.escape(args)))
        assert msg =~ "turned off"
        refute_received {:upstream_write, _, _, _, _, _}
      end

      if Map.has_key?(@writes, tool) do
        test "#{tool} writes with the person's own credential only (or, for notify_me, only to the caller)",
             %{scope: scope, user: user} do
          stub()
          assert {:ok, _} = Tools.run(scope, unquote(tool), unquote(Macro.escape(args)))

          if unquote(tool) == "request_signoff" do
            assert_received {:upstream_write, "sign.example.test", "POST", "/api/submissions", _,
                             _}
          end

          assert_received {:upstream_write, host, _method, _path, creds, body}

          case unquote(system) do
            :plane -> assert creds["x-api-key"] == "plane-key-#{user.id}"
            :argus -> assert creds["authorization"] == "Bearer argus_key"
            :outline -> assert creds["authorization"] == "Bearer ol-key"
            :rocketchat -> assert creds["x-auth-token"] == "rc-personal-#{user.id}"
            nil -> assert creds["x-auth-token"] == "bot-token" and body["username"] == "ana"
          end

          # Nothing anywhere uses the bot token except notify_me.
          if unquote(system), do: refute(Enum.any?(Map.values(creds), &(&1 =~ "bot-token")))
          assert host in ~w(plane.test argus.test outline.test chat.test)
        end
      end
    end

    for {tool, {args, _system}} <- @local do
      test "#{tool} changes only the caller's own watches and writes nothing upstream", %{
        scope: scope,
        user: user
      } do
        stub()
        other = user_fixture()

        other_watch =
          Repo.insert!(%Switchboard.Watches.Watch{
            user_id: other.id,
            kind: "task",
            target: %{"id" => "DEMO-1"},
            subject: "DEMO-1",
            expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
          })

        args =
          if unquote(tool) == "cancel_watch" do
            # Someone else's watch can't be cancelled; the caller's own can.
            assert {:error, _} = Tools.run(scope, "cancel_watch", %{"id" => other_watch.id})

            own =
              Repo.insert!(%Switchboard.Watches.Watch{
                user_id: user.id,
                kind: "task",
                target: %{"id" => "DEMO-2"},
                subject: "DEMO-2",
                expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
              })

            %{"id" => own.id}
          else
            unquote(Macro.escape(args))
          end

        assert {:ok, _} = Tools.run(scope, unquote(tool), args)
        refute_received {:upstream_write, _, _, _, _, _}
        refute_received {:forgejo_write, _, _}
        assert Repo.get!(Switchboard.Watches.Watch, other_watch.id).status == "active"
      end
    end

    test "watch tools say they only affect the caller instead of asking for confirmation" do
      for name <- Map.keys(@local) do
        {:ok, mod} = Tools.fetch(name)
        refute mod.annotations()[:read_only]
        assert mod.description() =~ ~r/only (notifies|affects) the user who asked/i
      end
    end

    test "every write tool description asks for confirmation and annotates as a write" do
      for name <- Map.keys(@writes) do
        {:ok, mod} = Tools.fetch(name)
        refute mod.annotations()[:read_only]
        assert mod.description() =~ ~r/confirm/i
      end
    end
  end

  describe "plane" do
    test "plane_comment posts escaped HTML to the right item", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               Tools.run(scope, "plane_comment", %{"id" => "demo-12", "text" => "a <b>\n\nsecond"})

      assert msg =~ "Commented on DEMO-12"
      assert_received {:upstream_write, "plane.test", "POST", path, _, %{"comment_html" => html}}
      assert path =~ "/work-items/i-12/comments/"
      assert html == "<p>a &lt;b&gt;</p><p>second</p>"
    end

    test "plane_set_state validates the name and returns old and new state", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               Tools.run(scope, "plane_set_state", %{"id" => "DEMO-12", "state" => "In Review"})

      assert msg =~ "In Progress → **In Review**"
      assert_received {:upstream_write, "plane.test", "PATCH", _, _, %{"state" => "s-review"}}

      assert {:error, msg} =
               Tools.run(scope, "plane_set_state", %{"id" => "DEMO-12", "state" => "Shipped"})

      assert msg =~
               "is not a state of this project. Its states: Todo, In Progress, In Review, Done."

      assert {:ok, msg} =
               Tools.run(scope, "plane_set_state", %{"id" => "DEMO-12", "state" => "in progress"})

      assert msg =~ "already in **In Progress**"
    end

    test "a Plane 429 is explained plainly", %{scope: scope} do
      Switchboard.UpstreamStubs.stub(%{"plane.test" => {:status, 429}})
      assert {:error, msg} = Tools.run(scope, "plane_my_items", %{})
      assert msg =~ "rate limit is used up"
    end

    test "repeated reads are served from the per-person cache; writes clear it", %{scope: scope} do
      stub()
      assert {:ok, first} = Tools.run(scope, "plane_my_items", %{})

      # Within the cache window Plane isn't called again.
      Req.Test.stub(Switchboard.Upstreams, fn _conn -> raise "Plane must not be called again" end)
      assert {:ok, ^first} = Tools.run(scope, "plane_my_items", %{})

      # A write drops the person's cached reads: the next read goes to Plane.
      stub()
      assert {:ok, _} = Tools.run(scope, "plane_comment", %{"id" => "DEMO-12", "text" => "x"})
      test = self()

      Req.Test.stub(Switchboard.Upstreams, fn conn ->
        send(test, {:plane_called, conn.request_path})
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{})
      end)

      Tools.run(scope, "plane_my_items", %{})
      assert_received {:plane_called, _}
    end
  end

  describe "argus, outline" do
    test "error_resolve and error_ignore", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               Tools.run(scope, "error_resolve", %{"project" => "demo-api", "id" => "7"})

      assert msg =~ "now **resolved**"

      assert_received {:upstream_write, "argus.test", "POST",
                       "/api/v1/projects/demo-api/issues/7/resolve", _, _}

      assert {:ok, msg} =
               Tools.run(scope, "error_ignore", %{"project" => "demo-api", "id" => "7"})

      assert msg =~ "now **ignored**"

      assert {:error, _} =
               Tools.run(scope, "error_ignore", %{"project" => "demo-api", "id" => "../x"})
    end

    test "error_resolve in bulk is a dry run until confirmed", %{scope: scope} do
      stub()
      args = %{"project" => "demo-api", "before" => "2026-11-18"}

      assert {:ok, msg} = Tools.run(scope, "error_resolve", args)
      assert msg =~ "Dry run, nothing was resolved"
      assert msg =~ "2 unresolved issues in Argus demo-api would be resolved"
      assert msg =~ "3 more match"
      assert msg =~ "`confirm: true`"
      assert msg =~ "<untrusted"
      assert msg =~ "KeyError: key :id not found"

      assert_received {:upstream_write, "argus.test", "POST",
                       "/api/v1/projects/demo-api/issues/resolve", _,
                       %{"last_seen_before" => "2026-11-18", "dry_run" => true} = body}

      refute Map.has_key?(body, "ids")

      assert {:ok, msg} = Tools.run(scope, "error_resolve", Map.put(args, "confirm", true))
      assert msg =~ "**2 issues resolved**"
      assert msg =~ "reopen"
      assert msg =~ "run the dry run again"

      assert_received {:upstream_write, "argus.test", "POST",
                       "/api/v1/projects/demo-api/issues/resolve", _, %{"dry_run" => false}}
    end

    test "error_resolve in bulk by ids, and with both selectors", %{scope: scope} do
      stub()

      assert {:ok, _} =
               Tools.run(scope, "error_resolve", %{"project" => "demo-api", "ids" => ["11", 12]})

      assert_received {:upstream_write, "argus.test", "POST", _, _,
                       %{"ids" => [11, 12], "dry_run" => true} = body}

      refute Map.has_key?(body, "last_seen_before")

      assert {:ok, _} =
               Tools.run(scope, "error_resolve", %{
                 "project" => "demo-api",
                 "issue_ids" => [11],
                 "last_seen_before" => "2026-11-18T00:00:00Z",
                 "confirm" => true
               })

      assert_received {:upstream_write, "argus.test", "POST", _, _,
                       %{
                         "ids" => [11],
                         "last_seen_before" => "2026-11-18T00:00:00Z",
                         "dry_run" => false
                       }}
    end

    test "error_resolve refuses unclear bulk arguments before calling Argus", %{scope: scope} do
      stub()

      for {args, message} <- [
            {%{"id" => "7", "before" => "2026-11-18"}, "not both"},
            {%{"id" => "7", "confirm" => true}, "only for bulk"},
            {%{}, "Pass `id`"},
            {%{"confirm" => true}, "only for bulk"},
            {%{"before" => "two weeks ago"}, "ISO 8601"},
            {%{"ids" => []}, "empty"},
            {%{"ids" => ["7", "x"]}, "positive integers"},
            {%{"ids" => [0]}, "positive integers"},
            {%{"ids" => Enum.to_list(1..501)}, "at most 500"},
            {%{"before" => "2026-11-18", "project" => "../x"}, "project looks wrong"}
          ] do
        # Straight to the tool: through Tools.run this many calls would hit the rate limit.
        args = Map.merge(%{"project" => "demo-api"}, args)
        assert {:error, msg} = Tools.ErrorResolve.call(scope, args)
        assert msg =~ message
      end

      assert {:error, msg} =
               Tools.run(scope, "error_resolve", %{"project" => "demo-api", "ids" => "7"})

      assert msg =~ "Invalid arguments"

      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "error_resolve in bulk explains Argus's refusals", %{scope: scope} do
      path = "/api/v1/projects/demo-api/issues/resolve"
      args = %{"project" => "demo-api", "before" => "2026-12-01"}

      stub(%{
        {"argus.test", path} => fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/markdown")
          |> Plug.Conn.send_resp(
            400,
            "# Bad request\n\n`last_seen_before` must be at least 1 day ago.\n"
          )
        end
      })

      assert {:error, msg} = Tools.run(scope, "error_resolve", args)
      assert msg =~ "nothing was resolved: `last_seen_before` must be at least 1 day ago."

      # An older Argus has no such route: its 404 isn't "Project not found".
      stub(%{
        {"argus.test", path} => fn conn -> Plug.Conn.send_resp(conn, 404, "Not Found") end
      })

      assert {:error, msg} = Tools.run(scope, "error_resolve", args)
      assert msg =~ "doesn't support resolving in bulk"

      stub()

      assert {:error, msg} =
               Tools.run(scope, "error_resolve", %{"project" => "nope", "before" => "2026-11-18"})

      assert msg =~ "no project nope"

      stub(%{{"argus.test", path} => {:status, 500}})
      assert {:error, msg} = Tools.run(scope, "error_resolve", args)
      assert msg =~ "Argus"
    end

    test "docs_draft always asks for a draft and refuses to report a published document", %{
      scope: scope
    } do
      stub()
      assert {:ok, msg} = Tools.run(scope, "docs_draft", %{"title" => "QA", "text" => "x"})
      assert msg =~ "not published"

      assert_received {:upstream_write, "outline.test", "POST", "/api/documents.create", _,
                       %{"publish" => false}}

      Switchboard.UpstreamStubs.stub(%{
        "outline.test" => fn conn ->
          Req.Test.json(conn, %{
            "data" => %{
              "title" => "QA",
              "url" => "/doc/x",
              "publishedAt" => "2026-11-26T10:00:00Z"
            }
          })
        end
      })

      assert {:error, msg} = Tools.run(scope, "docs_draft", %{"title" => "QA", "text" => "x"})
      assert msg =~ "published the document"
    end
  end

  describe "send_message" do
    test "posts to a channel the person belongs to", %{scope: scope} do
      stub()

      assert {:ok, "Sent to #demo-dev as you: http://chat.test/channel/demo-dev?msg=m-1"} =
               Tools.run(scope, "send_message", %{"to" => "#demo-dev", "text" => "hi"})
    end

    test "posts to a verified recipient with the person's own credential", %{
      scope: scope,
      user: user
    } do
      token = "rc-personal-#{user.id}"

      stub(%{
        {"chat.test", "/api/v1/users.info"} => fn conn ->
          assert conn.method == "GET"
          assert URI.decode_query(conn.query_string) == %{"username" => "bruno"}
          assert Plug.Conn.get_req_header(conn, "x-auth-token") == [token]
          Req.Test.json(conn, %{user: %{_id: "rc-uid-bruno", username: "bruno"}})
        end
      })

      assert {:ok, "Sent to @bruno as you: http://chat.test/direct/dm-bruno?msg=m-1"} =
               Tools.run(scope, "send_message", %{"to" => "@bruno", "text" => "hi"})

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage",
                       %{"x-auth-token" => ^token}, %{"roomId" => "dm-bruno", "text" => "hi"}}
    end

    test "rejects an unknown username before opening or posting to a room", %{scope: scope} do
      stub()

      assert {:error, "Rocket.Chat has no user @missing-demo-user."} =
               Tools.run(scope, "send_message", %{"to" => "@missing-demo-user", "text" => "hi"})

      refute_received {:upstream_write, "chat.test", _, _, _, _}
    end

    test "rejects a lookup that returns a different username", %{scope: scope} do
      stub(%{
        {"chat.test", "/api/v1/users.info"} => fn conn ->
          Req.Test.json(conn, %{user: %{_id: "rc-uid-ana", username: "ana"}})
        end
      })

      assert {:error, "Rocket.Chat has no user @rc-uid-ana."} =
               Tools.run(scope, "send_message", %{"to" => "@rc-uid-ana", "text" => "hi"})

      refute_received {:upstream_write, "chat.test", _, _, _, _}
    end

    test "rejects a self-DM fallback and any room with unverified participants", %{scope: scope} do
      for room <- [
            %{"_id" => "dm-ana", "t" => "d", "usernames" => ["ana"]},
            %{"_id" => "dm-bruno", "t" => "d", "usernames" => ["bruno"]},
            %{"_id" => "dm-bruno", "t" => "d"},
            %{"_id" => "dm-group", "t" => "d", "usernames" => ["ana", "bruno", "demo-third"]},
            %{
              "_id" => "dm-ana",
              "t" => "d",
              "usernames" => ["ana", "bruno"],
              "uids" => ["rc-uid-ana"]
            }
          ] do
        stub(%{
          {"chat.test", "/api/v1/im.create"} => &Req.Test.json(&1, %{"room" => room})
        })

        assert {:error, message} =
                 Tools.run(scope, "send_message", %{"to" => "@bruno", "text" => "hi"})

        assert message =~ "No message was sent."

        assert_received {:upstream_write, "chat.test", "POST", "/api/v1/im.create", _,
                         %{"username" => "bruno"}}

        refute_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _, _}
      end
    end

    test "posts to an explicitly requested self-DM", %{scope: scope} do
      stub()

      assert {:ok, "Sent to @ana as you: http://chat.test/direct/dm-ana?msg=m-1"} =
               Tools.run(scope, "send_message", %{"to" => "@ana", "text" => "note to self"})

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _,
                       %{"roomId" => "dm-ana", "text" => "note to self"}}
    end

    test "reports an unconfirmed delivery when the post response identifies a different room", %{
      scope: scope
    } do
      stub(%{
        {"chat.test", "/api/v1/chat.postMessage"} => fn conn ->
          Req.Test.json(conn, %{message: %{_id: "m-1", rid: "dm-ana"}})
        end
      })

      assert {:error,
              "Rocket.Chat did not confirm the message destination. Check Rocket.Chat before retrying."} =
               Tools.run(scope, "send_message", %{"to" => "@bruno", "text" => "hi"})

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _,
                       %{"roomId" => "dm-bruno"}}
    end

    test "refuses @all/@here/@everyone, channels the person isn't in, unknown channels and long texts",
         %{scope: scope} do
      stub()

      for text <- ["@all deploy now", "hey @here", "(@everyone)", "ping @HERE please"] do
        assert {:error, msg} =
                 Tools.run(scope, "send_message", %{"to" => "#demo-dev", "text" => text})

        assert msg =~ "not allowed"
      end

      # An email address or a handle containing "all" is fine.
      assert {:ok, _} =
               Tools.run(scope, "send_message", %{
                 "to" => "#demo-dev",
                 "text" => "mail ana@all.example.com, cc @allison"
               })

      assert {:error, msg} =
               Tools.run(scope, "send_message", %{"to" => "#secret", "text" => "hi"})

      assert msg =~ "not a member"
      assert {:error, msg} = Tools.run(scope, "send_message", %{"to" => "#nope", "text" => "hi"})
      assert msg =~ "no channel"

      assert {:error, msg} =
               Tools.run(scope, "send_message", %{
                 "to" => "#demo-dev",
                 "text" => String.duplicate("a", 4_001)
               })

      assert msg =~ "longer than"

      refute_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _,
                       %{"roomId" => "r-secret"}}
    end

    test "the message text is not stored in the audit log", %{scope: scope} do
      stub()
      Tools.run(scope, "send_message", %{"to" => "#demo-dev", "text" => "private words"})
      [event] = Switchboard.Audit.list(%{user_id: scope.user.id, action: "send_message"})
      assert event.args == %{"to" => "#demo-dev", "text" => "[redacted]"}
    end
  end

  describe "notify_me" do
    test "a DM from the bot user to the caller only, without mentions, with the notice line in their language",
         %{scope: scope, user: user} do
      stub()
      assert {:ok, msg} = Tools.run(scope, "notify_me", %{"text" => "Build done @bruno @all"})
      assert msg =~ "(as @ana)"

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/im.create",
                       %{"x-auth-token" => "bot-token"}, %{"username" => "ana"}}

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _,
                       %{"roomId" => "dm-ana", "text" => text}}

      refute text =~ "@bruno"
      refute text =~ "@all"
      assert text =~ "Build done"
      # Default profile language is Spanish.
      assert user.locale == "es"
      assert text =~ "Aviso automático de Switchboard. Las respuestas aquí no se leen."
    end

    test "English notice line for English profiles", %{user: user} do
      user = user |> Ecto.Changeset.change(locale: "en") |> Repo.update!()
      stub()
      assert {:ok, _} = Tools.run(Scope.for_user(user), "notify_me", %{"text" => "x"})

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _,
                       %{"text" => text}}

      assert text =~ "Automatic notice from Switchboard. Replies here aren't read."
    end

    test "without a linked Rocket.Chat key, the Forgejo username is used only if the name matches",
         %{user: ana} do
      stub()

      Repo.delete_all(
        from c in Connection, where: c.user_id == ^ana.id and c.system == "rocketchat"
      )

      assert {:ok, _} = Tools.run(Scope.for_user(ana), "notify_me", %{"text" => "x"})

      assert_received {:upstream_write, "chat.test", "POST", "/api/v1/im.create", _,
                       %{"username" => "ana"}}

      # "bea" exists in Rocket.Chat with someone else's name: refused, nobody is messaged.
      bea = user_fixture(%{username: "bea", name: "Bea Ruiz"})
      flush_writes()
      assert {:error, msg} = Tools.run(Scope.for_user(bea), "notify_me", %{"text" => "x"})
      assert msg =~ "can't tell which Rocket.Chat user is you"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "is capped in length and per hour", %{scope: scope} do
      stub()

      assert {:error, msg} =
               Tools.run(scope, "notify_me", %{"text" => String.duplicate("a", 1_001)})

      assert msg =~ "longer than"

      for _ <- 1..30,
          do: Switchboard.RateLimit.take({scope.user.id, :notify_me_hour}, 30, :timer.hours(1))

      assert {:error, msg} = Tools.run(scope, "notify_me", %{"text" => "x"})
      assert msg =~ "30 messages an hour"
    end
  end

  defp flush_writes do
    receive do
      {:upstream_write, _, _, _, _, _} -> flush_writes()
    after
      0 -> :ok
    end
  end
end
