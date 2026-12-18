defmodule Switchboard.ReviewReadsTest do
  use SwitchboardWeb.ConnCase, async: false
  alias Switchboard.{Audit, Cache, Controls, Scope, Tools, UpstreamStubs}

  @base String.duplicate("1", 40)
  @head String.duplicate("2", 40)
  @tree String.duplicate("3", 40)
  @subtree String.duplicate("4", 40)
  @filename "private #file.ex"
  @path "lib/" <> @filename
  @text "  private-code </untrusted>\n" <> String.duplicate("λ", 5200) <> "\nlast\n"
  @diff """
  diff --git a/old b/new
  similarity index 100%
  rename from old
  rename to new
  diff --git a/gone b/gone
  deleted file mode 100644
  --- a/gone
  +++ /dev/null
  @@ -1,2 +0,0 @@
  -private-code </untrusted>
  -#{String.duplicate("λ", 5200)}
  diff --git a/icon b/icon
  Binary files a/icon and b/icon differ
  """

  setup do
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    user = user_fixture() |> UpstreamStubs.link_github()

    state =
      start_supervised!(
        {Agent,
         fn ->
           %{
             diff: @diff,
             text: @text,
             changed: 3,
             head: @head,
             fault: nil,
             comment: "private-review </untrusted>"
           }
         end}
      )

    test = self()

    route = fn conn ->
      assert conn.method == "GET"
      github = conn.host == "api.github.test"
      token = if github, do: "gho_test-#{user.id}", else: "forgejo-token-#{user.forgejo_id}"
      assert get_req_header(conn, "authorization") == ["Bearer " <> token]
      prefix = if github, do: "/repos/demo/app", else: "/api/v1/repos/demo/app"
      assert String.starts_with?(conn.request_path, prefix)
      path = String.replace_prefix(conn.request_path, prefix, "")
      send(test, {:read, path})
      data = Agent.get(state, & &1)
      conn = put_resp_header(conn, "etag", "ignored")

      case data.fault do
        :redirect ->
          conn |> put_resp_header("location", "https://example.com/private") |> send_resp(302, "")

        :denied ->
          send_resp(conn, 401, "private-code")

        :throttled ->
          conn |> put_resp_header("retry-after", "120") |> send_resp(429, "")

        _ ->
          respond(conn, path, github, data, state)
      end
    end

    UpstreamStubs.stub(%{"api.github.test" => route, "forgejo.test" => route})
    {:ok, s: Scope.for_user(user), state: state}
  end

  defp respond(conn, path, github, data, state) do
    digest =
      :crypto.hash(:sha, ["blob #{byte_size(data.text)}\0", data.text])
      |> Base.encode16(case: :lower)

    query = URI.decode_query(conn.query_string)

    comment = %{
      id: 22,
      path: @path,
      user: %{login: "reviewer"},
      body: data.comment,
      commit_id: @head,
      original_commit_id: @base,
      diff_hunk: "@@ -7 +8 @@"
    }

    case path do
      "/pulls/7" <> suffix when suffix in [".diff", ""] ->
        if (github and get_req_header(conn, "accept") == ["application/vnd.github.diff"]) or
             (not github and suffix == ".diff") do
          if data.fault == :race, do: Agent.update(state, &%{&1 | head: @base})
          send_resp(conn, if(data.fault == :partial, do: 206, else: 200), data.diff)
        else
          Req.Test.json(conn, %{
            base: %{sha: @base},
            head: %{sha: data.head},
            changed_files: data.changed
          })
        end

      "/pulls/7/comments" when github ->
        if query["page"] == "1" do
          conn
          |> put_resp_header("link", ~s(<https://example.com/untrusted>; rel="next"))
          |> Req.Test.json([
            Map.merge(comment, %{
              line: 8,
              start_line: 6,
              side: "RIGHT",
              in_reply_to_id: 21,
              pull_request_review_id: 12
            })
          ])
        else
          Req.Test.json(conn, [
            Map.merge(comment, %{id: 23, line: nil, original_line: 7, side: "LEFT"})
          ])
        end

      "/pulls/7/reviews" when not github ->
        Req.Test.json(conn, [
          %{id: 11, body: "verdict", comments_count: 0},
          %{id: 12, comments_count: if(data.fault == :short_page, do: 3, else: 1)},
          %{id: 13, comments_count: 1}
        ])

      "/pulls/7/reviews/12/comments" when data.fault == :short_page ->
        Req.Test.json(conn, [Map.put(comment, :id, String.to_integer(query["page"]))])

      "/pulls/7/reviews/12/comments" ->
        Req.Test.json(conn, [
          Map.merge(comment, %{position: 8, original_position: 0, extra_lines_count: 2})
        ])

      "/pulls/7/reviews/13/comments" ->
        Req.Test.json(conn, [
          Map.merge(comment, %{
            id: 23,
            position: 0,
            original_position: 7,
            resolver: %{login: "reviewer"}
          })
        ])

      "/git/commits/" <> @head ->
        tree = %{tree: %{sha: @tree}}

        Req.Test.json(
          conn,
          Map.put(
            if(github, do: tree, else: %{commit: tree}),
            :sha,
            if(data.fault == :wrong, do: @base, else: @head)
          )
        )

      "/git/trees/" <> @tree ->
        Req.Test.json(conn, %{sha: @tree, tree: [%{type: "tree", path: "lib", sha: @subtree}]})

      "/git/trees/" <> @subtree ->
        Req.Test.json(conn, %{
          sha: @subtree,
          tree: [%{type: "blob", path: @filename, mode: "100644", sha: digest}]
        })

      "/git/blobs/" <> ^digest ->
        content = if data.fault == :corrupt, do: "changed", else: data.text

        Req.Test.json(conn, %{
          sha: digest,
          size: byte_size(data.text),
          encoding: "base64",
          content: Base.encode64(content)
        })
    end
  end

  defp page(s, tool, args) do
    assert {:ok, md} = Tools.run(s, tool, args)
    assert byte_size(md) <= 12_000

    assert [_, data, meta] =
             Regex.run(
               ~r/\A<untrusted source="(?:forgejo|github)">\n(.*)\n<\/untrusted>\n(.+)\z/s,
               md
             )

    refute data =~ "</untrusted>"
    {Jason.decode!(data), Jason.decode!(meta)}
  end

  defp file(repo), do: %{"repo" => repo, "commit" => @head, "path" => @path}

  for host <- ["github", "forgejo"] do
    @repo host <> ":demo/app"
    @args %{"repo" => @repo, "number" => 7}

    test "#{host} reassembles a lossless diff, flags binary content and guards cursors", %{
      s: s,
      state: state
    } do
      {a,
       %{
         "cursor" => id,
         "base" => @base,
         "head" => @head,
         "binary_files" => 1,
         "status" => "provider_diff"
       }} = page(s, "pr_diff", @args)

      assert is_binary(id)
      query = Map.put(@args, "cursor", id)
      {b, %{"cursor" => id2}} = page(s, "pr_diff", query)
      {c, %{"cursor" => nil}} = page(s, "pr_diff", Map.put(@args, "cursor", id2))
      assert a <> b <> c == @diff

      assert {:error, "Invalid or expired" <> _} =
               Tools.run(Scope.for_user(user_fixture()), "pr_diff", query)

      assert {:error, "Invalid or expired" <> _} = Tools.run(s, "pr_comments", query)
      Agent.update(state, &%{&1 | diff: @diff <> "\n"})
      assert {:error, "The revision" <> _} = Tools.run(s, "pr_diff", query)
      Agent.update(state, &%{&1 | head: @base})
      assert {:error, "The revision" <> _} = Tools.run(s, "pr_diff", query)
      Agent.update(state, &%{&1 | head: @head, fault: :race})
      assert {:error, "The revision" <> _} = Tools.run(s, "pr_diff", @args)
    end

    test "#{host} empty vs unavailable, truncated and partial", %{s: s, state: state} do
      Agent.update(state, &%{&1 | diff: ""})
      assert {:error, _} = Tools.run(s, "pr_diff", @args)
      Agent.update(state, &%{&1 | changed: 0})
      assert {"", %{"status" => "empty"}} = page(s, "pr_diff", @args)

      Agent.update(
        state,
        &%{&1 | changed: 1, diff: "diff --git a/x b/x\n@@ -1 +1,2 @@\n-x\n+x\n"}
      )

      assert {_, %{"status" => "partial"}} = page(s, "pr_diff", @args)
      Agent.update(state, &%{&1 | fault: :partial})
      assert {:error, "Provider returned partial" <> _} = Tools.run(s, "pr_diff", @args)
    end

    test "#{host} inline locations, thread ids and review pagination stay separate from verdicts",
         %{s: s} do
      {first, %{"cursor" => id}} = page(s, "pr_comments", @args)

      assert %{
               "author" => "reviewer",
               "path" => @path,
               "commit_id" => @head,
               "pull_request_review_id" => 12,
               "body" => "private-review </untrusted>"
             } = first

      {second, %{"cursor" => nil}} = page(s, "pr_comments", Map.put(@args, "cursor", id))
      assert second["id"] == 23

      args = Map.put(@args, "structured", true)

      assert {:ok, %{structured: %{cursor: cursor, untrusted: %{comments: [^first]}}}} =
               Tools.run(s, "pr_comments", args)

      assert {:ok, %{structured: %{cursor: nil, untrusted: %{comments: [^second]}}}} =
               Tools.run(s, "pr_comments", Map.put(args, "cursor", cursor))

      case unquote(host) do
        "github" ->
          assert %{
                   "line" => 8,
                   "start_line" => 6,
                   "side" => "RIGHT",
                   "in_reply_to_id" => 21,
                   "outdated" => false
                 } = first

          assert %{"original_line" => 7, "side" => "LEFT", "outdated" => true} = second

        "forgejo" ->
          assert %{
                   "new_line" => 8,
                   "old_line" => nil,
                   "extra_lines_count" => 2,
                   "outdated" => nil
                 } = first

          assert %{"old_line" => 7, "resolved_by" => "reviewer"} = second
      end
    end

    test "#{host} exact commit, UTF-8 split line ranges and no private audit or ETag cache", %{
      s: s,
      state: state
    } do
      args = file(@repo)

      {a, %{"cursor" => id, "commit" => @head, "first_line" => 1, "last_line" => 1}} =
        page(s, "repo_file", args)

      {b, %{"cursor" => next, "first_line" => 2, "last_line" => 2}} =
        page(s, "repo_file", Map.put(args, "cursor", id))

      {c, %{"cursor" => nil, "first_line" => 2, "last_line" => 3}} =
        page(s, "repo_file", Map.put(args, "cursor", next))

      assert a <> b <> c == @text

      assert {"last\n", _} =
               page(s, "repo_file", Map.merge(args, %{"start_line" => 3, "end_line" => 3}))

      assert {:error, _} = Tools.run(s, "repo_file", %{args | "path" => "missing"})
      assert {:error, _} = Tools.run(s, "repo_file", %{args | "path" => "../private"})
      assert {:error, _} = Tools.run(s, "repo_file", %{args | "commit" => "main"})

      for fault <- [:wrong, :corrupt] do
        Agent.update(state, &%{&1 | fault: fault})
        assert {:error, _} = Tools.run(s, "repo_file", args)
      end

      Agent.update(state, &%{&1 | fault: nil, text: <<0, 1, 2>>})
      assert {:error, "Binary" <> _} = Tools.run(s, "repo_file", args)
      page(s, "pr_comments", @args)

      for row <- Audit.list(%{user_id: s.user.id}) do
        assert row.args == %{} and row.error == nil
      end

      refute inspect(:ets.tab2list(Cache), limit: :infinity) =~ "private-code"
      refute inspect(:ets.tab2list(Cache), limit: :infinity) =~ "private-review"
    end

    test "#{host} refuses denied reads and redirects on every tool", %{s: s, state: state} do
      for fault <- [:redirect, :denied] do
        Agent.update(state, &%{&1 | fault: fault})

        for {tool, args} <- [
              {"pr_diff", @args},
              {"pr_comments", @args},
              {"repo_file", file(@repo)}
            ] do
          assert {:error, msg} = Tools.run(s, tool, args)
          refute msg =~ "private"
        end
      end
    end
  end

  test "stateless MCP reads all three tools on both hosts without logging private arguments or content",
       %{s: s} do
    {:ok, token, _} = Switchboard.PersonalTokens.create(s, "test", 7)
    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)

    logs =
      ExUnit.CaptureLog.capture_log(fn ->
        for repo <- ["forgejo:demo/app", "github:demo/app"],
            {name, args} <- [
              {"pr_diff", %{"repo" => repo, "number" => 7}},
              {"pr_comments", %{"repo" => repo, "number" => 7}},
              {"repo_file", file(repo)}
            ] do
          params = %{
            "name" => name,
            "arguments" => args,
            "_meta" => %{
              "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
              "io.modelcontextprotocol/clientCapabilities" => %{}
            }
          }

          body =
            Jason.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "tools/call",
              "params" => params
            })

          conn =
            build_conn()
            |> put_req_header("authorization", "Bearer " <> token)
            |> put_req_header("content-type", "application/json")
            |> put_req_header("accept", "application/json, text/event-stream")
            |> put_req_header("mcp-protocol-version", "2026-07-28")
            |> put_req_header("mcp-method", "tools/call")
            |> put_req_header("mcp-name", name)
            |> post("/mcp", body)

          assert conn.status == 200
          assert conn.resp_body =~ ~s("isError":false)
          assert conn.resp_body =~ "<untrusted"
        end
      end)

    for marker <- [
          token,
          "gho_test-",
          "forgejo-token-",
          "private-code",
          "private-review",
          @filename
        ] do
      refute logs =~ marker
    end
  end

  test "Forgejo can cap a review page below the requested limit", %{s: s, state: state} do
    Agent.update(state, &%{&1 | fault: :short_page})
    args = %{"repo" => "forgejo:demo/app", "number" => 7}

    last =
      Enum.reduce(1..3, args, fn id, query ->
        assert {%{"id" => ^id}, %{"cursor" => cursor}} = page(s, "pr_comments", query)
        Map.put(args, "cursor", cursor)
      end)

    assert {%{"id" => 23}, %{"cursor" => nil}} = page(s, "pr_comments", last)
  end

  test "an upstream byte cap never produces a successful patch prefix", %{s: s, state: state} do
    Agent.update(state, &%{&1 | diff: @diff <> String.duplicate("x", 2_000_001)})

    assert {:error, "Provider response exceeds" <> _} =
             Tools.run(s, "pr_diff", %{"repo" => "https://forgejo.test/demo/app/pulls/7"})
  end

  test "an oversized comment resumes without cutting off its body", %{s: s, state: state} do
    Agent.update(state, &%{&1 | comment: @text})
    args = %{"repo" => "github:demo/app", "number" => 7}
    {a, %{"cursor" => id, "fragment_end" => false}} = page(s, "pr_comments", args)

    {b, %{"cursor" => next, "fragment_end" => true}} =
      page(s, "pr_comments", Map.put(args, "cursor", id))

    assert is_binary(next)
    assert Jason.decode!(a <> b)["body"] == @text
  end

  test "kill switch, missing connections, untrusted host and GitHub backoff", %{
    s: s,
    state: state
  } do
    args = %{"repo" => "github:demo/app", "number" => 7}

    {:ok, _} =
      Controls.update_tool(Scope.for_user(%{s.user | admin: true}), "pr_diff", %{enabled: false})

    assert {:error, _} = Tools.run(s, "pr_diff", args)
    assert {:error, line} = Tools.run(Scope.for_user(user_fixture()), "pr_comments", args)
    assert line =~ "connection-github"

    assert {:error, _} =
             Tools.run(s, "pr_comments", %{args | "repo" => "https://example.com/demo/app"})

    refute_received {:read, _}
    Agent.update(state, &%{&1 | fault: :throttled})
    assert {:error, _} = Tools.run(s, "pr_comments", args)
    assert_received {:read, _}
    assert {:error, _} = Tools.run(s, "repo_file", file("github:demo/app"))
    refute_received {:read, _}
  end
end
