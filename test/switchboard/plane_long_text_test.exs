defmodule Switchboard.PlaneLongTextTest do
  # Long Plane descriptions and comments: returned whole up to the caps, every cut labelled with
  # a way to read the rest (`comment`, `full_description`), and comment pages followed.
  use Switchboard.DataCase, async: false

  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs, only: [stub: 1, link_all: 1]

  alias Switchboard.{Markdown, Scope, Tools}
  alias Switchboard.Plane.Budget
  alias Switchboard.Tools.PlaneGetItem

  @ws "/api/v1/workspaces/acme"

  setup do
    user =
      user_fixture(%{username: "ana", forgejo_id: 710_000 + System.unique_integer([:positive])})
      |> link_all()

    Budget.reset()
    {:ok, scope: Scope.for_user(user, client_name: "test")}
  end

  # A long QA comment in Plane's HTML: paragraphs, a bulleted list, a task list, a small table
  # and emoji (literal and as an entity). About 3,000 characters of text.
  defp long_comment_html do
    paras =
      Enum.map_join(1..9, "", fn n ->
        "<p>Paragraph #{n}: the export was checked against the acceptance criteria and " <>
          "the results are listed below with the dates of each run. 🚀 Everything here " <>
          "is synthetic sample text for a test.</p>"
      end)

    list =
      "<ul><li><p>Totals match the source</p></li><li><p>Dates use ISO format</p>" <>
        "<ul><li><p>Nested: time zone noted</p></li></ul></li></ul>" <>
        ~s(<ul data-type="taskList"><li data-checked="true" data-type="taskItem"><label><input type="checkbox" checked="checked"><span></span></label><div><p>Criterion A passed</p></div></li>) <>
        ~s(<li data-checked="false" data-type="taskItem"><label><input type="checkbox"><span></span></label><div><p>Criterion B pending</p></div></li></ul>)

    table =
      "<table><tbody><tr><th><p>Criterion</p></th><th><p>Date</p></th><th><p>Result</p></th></tr>" <>
        "<tr><td><p>Totals</p></td><td><p>2026-11-20</p></td><td><p>OK &#9989;</p></td></tr>" <>
        "<tr><td><p>Rounding a|b</p></td><td><p>2026-11-21</p></td><td><p>Fails &lt;1%</p></td></tr>" <>
        "</tbody></table>"

    paras <>
      list <>
      table <>
      Enum.map_join(1..6, "", fn n ->
        "<p>Closing note #{n}: retest after the fix lands and compare with the previous run, " <>
          "keeping the same sample files and settings.</p>"
      end) <> "<p>FINAL PARAGRAPH: sign-off pending.</p>"
  end

  defp comment(n, html, opts \\ []) do
    %{
      "id" => "c0000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}",
      "comment_html" => html,
      "actor" => opts[:actor] || "u-bruno",
      "created_at" => ~U[2026-11-01 08:00:00Z] |> DateTime.add(n * 60) |> DateTime.to_iso8601()
    }
  end

  # DEMO-1 with the given comments (Plane answers newest first, `per_page` at a time) and
  # description; reports every request as {:plane, path, query}.
  defp plane(comments, description \\ "<p>Short description.</p>", opts \\ []) do
    test = self()
    page_size = opts[:page_size] || 100
    newest_first = Enum.sort_by(comments, & &1["created_at"], :desc)

    stub(%{
      "plane.test" => fn conn ->
        send(test, {:plane, conn.request_path, conn.query_string})
        params = URI.decode_query(conn.query_string)

        case conn.request_path do
          @ws <> "/work-items/DEMO-" <> n ->
            n = String.trim_trailing(n, "/")

            Req.Test.json(conn, %{
              "id" => "i-#{n}",
              "project" => "p-demo",
              "name" => "Task #{n}",
              "sequence_id" => String.to_integer(n),
              "state" => %{"name" => "Todo", "group" => "unstarted"},
              "assignees" => [],
              "labels" => [],
              "description_html" => description,
              "updated_at" => "2026-11-25T10:00:00Z"
            })

          @ws <> "/projects/p-demo/work-items/" <> rest ->
            if String.ends_with?(rest, "/comments/") do
              offset = String.to_integer(params["cursor"] || "0")
              page = Enum.slice(newest_first, offset, page_size)
              more = offset + page_size < length(newest_first)

              Req.Test.json(conn, %{
                "results" => page,
                "next_page_results" => more,
                "next_cursor" => Integer.to_string(offset + page_size)
              })
            else
              Req.Test.json(conn, %{"results" => []})
            end

          @ws <> "/members/" ->
            Req.Test.json(conn, [%{"id" => "u-bruno", "display_name" => "bruno"}])
        end
      end
    })
  end

  describe "html_to_text(rich: true)" do
    test "keeps tables as rows, task lists, nested lists and emoji" do
      text = Markdown.html_to_text(long_comment_html(), rich: true)

      assert text =~
               "| Criterion | Date | Result |\n|---|---|---|\n| Totals | 2026-11-20 | OK ✅ |"

      assert text =~ "| Rounding a\\|b | 2026-11-21 | Fails <1% |"
      assert text =~ "- [x] Criterion A passed"
      assert text =~ "- [ ] Criterion B pending"
      assert text =~ "- Nested: time zone noted"
      assert text =~ "🚀"
      assert text =~ "FINAL PARAGRAPH"
    end

    test "the plain conversion is unchanged" do
      assert Markdown.html_to_text("<table><tr><td>a</td><td>b</td></tr></table>") == "ab"
    end
  end

  describe "plane_get_item" do
    test "a ~3,000-character comment with lists, a table and emoji comes back whole", %{
      scope: scope
    } do
      plane([comment(1, long_comment_html())])
      {:ok, md} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1"})

      text = Markdown.html_to_text(long_comment_html(), rich: true)
      assert String.length(text) in 2_600..4_000
      assert md =~ text
      assert md =~ "FINAL PARAGRAPH: sign-off pending."
      assert md =~ "### Comments (1)"
      assert md =~ "#1 **bruno**"
      refute md =~ "cut at"
      refute md =~ "truncated"
    end

    test "a comment past the per-comment cap is labelled and readable whole", %{scope: scope} do
      cap = PlaneGetItem.limits().comment
      long = "<p>" <> String.duplicate("word ", div(cap, 5) + 400) <> "END-OF-COMMENT</p>"
      plane([comment(1, "<p>First.</p>"), comment(2, long)])

      {:ok, md} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1"})
      assert md =~ "comment #2 cut at #{cap} of"
      assert md =~ "`plane_get_item` with id DEMO-1 and comment 2 returns it in full"
      refute md =~ "END-OF-COMMENT"

      for ref <- [2, "2", "#2", "c0000000-0000-4000-8000-000000000002"] do
        {:ok, one} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1", "comment" => ref})
        assert one =~ "## DEMO-1: comment #2 of 2"
        assert one =~ "END-OF-COMMENT"
        refute one =~ "First."
      end

      assert {:error, msg} =
               Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1", "comment" => 9})

      assert msg =~ "no comment #9 (it has 2"
    end

    test "older comments past the latest shown are named, and one can be read", %{scope: scope} do
      latest = PlaneGetItem.limits().latest
      plane(for n <- 1..(latest + 5), do: comment(n, "<p>Comment body #{n}.</p>"))

      {:ok, md} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1"})
      assert md =~ "### Comments (#{latest + 5}; showing #6–##{latest + 5})"
      assert md =~ "Comments #1–#5 not shown"
      assert md =~ "Comment body #{latest + 5}."
      refute md =~ "Comment body 5."

      {:ok, one} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1", "comment" => 1})
      assert one =~ "Comment body 1."
    end

    test "comments fill the result budget newest first", %{scope: scope} do
      %{comment: cap, result: result} = PlaneGetItem.limits()
      body = "<p>" <> String.duplicate("x", cap - 100) <> "</p>"
      count = div(result, cap) + 3
      plane(for n <- 1..count, do: comment(n, body))

      {:ok, md} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1"})
      assert String.length(md) <= result
      assert md =~ "##{count} **bruno**"
      assert md =~ ~r/Comments #1–#\d+ not shown/
      refute md =~ "truncated at"
    end

    test "a long description is cut with a label; full_description returns it", %{scope: scope} do
      cap = PlaneGetItem.limits().description
      description = "<p>" <> String.duplicate("spec ", div(cap, 5) + 200) <> "SPEC-END</p>"
      plane([], description)

      {:ok, md} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1"})
      assert md =~ "(cut at #{cap} of"
      assert md =~ "`full_description: true` returns all of it"
      refute md =~ "SPEC-END"

      {:ok, full} =
        Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1", "full_description" => true})

      assert full =~ "## DEMO-1: description"
      assert full =~ "SPEC-END"
    end

    test "comment pages are followed", %{scope: scope} do
      plane(for(n <- 1..150, do: comment(n, "<p>Body #{n}.</p>")))

      {:ok, md} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1", "comment" => 1})
      assert md =~ "comment #1 of 150"
      assert md =~ "Body 1."

      pages =
        for {:plane, path, query} <- receive_all(),
            String.ends_with?(path, "/comments/"),
            do: query

      assert length(pages) == 2
    end

    test "a malformed comment reference", %{scope: scope} do
      assert {:error, msg} =
               Tools.run(scope, "plane_get_item", %{"id" => "DEMO-1", "comment" => "first"})

      assert msg =~ "comment must be"
    end
  end

  describe "plane_get_items" do
    test "cut comments are numbered and say how to read them whole", %{scope: scope} do
      plane([comment(1, long_comment_html())])
      {:ok, md} = Tools.run(scope, "plane_get_items", %{"ids" => ["DEMO-1"]})

      assert md =~ "- #1 **bruno**"
      assert md =~ "(comment #1 cut at 400 of"
      assert md =~ "plane_get_item with id DEMO-1 and comment 1 returns it in full"
    end

    test "items past the result size are listed, not silently dropped", %{scope: scope} do
      description = "<p>" <> String.duplicate("long text ", 200) <> "</p>"
      long = "<p>" <> String.duplicate("comment text ", 60) <> "</p>"
      plane([comment(1, long), comment(2, long), comment(3, long)], description)

      ids = for n <- 1..25, do: "DEMO-#{n}"
      {:ok, md} = Tools.run(scope, "plane_get_items", %{"ids" => ids})

      assert md =~ "Not shown (one result holds about 16000 characters): "
      assert md =~ "Call plane_get_items again with these ids."
      refute md =~ "truncated at"
      [_, listed] = Regex.run(~r/Not shown \(.*?\): (.*?)\. Call/, md)

      for id <- String.split(listed, ", "), do: refute(md =~ "### #{id}:")
      assert md =~ "### DEMO-1:"
    end
  end

  defp receive_all(acc \\ []) do
    receive do
      {:plane, _, _} = msg -> receive_all([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
