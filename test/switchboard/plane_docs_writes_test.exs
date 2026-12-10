defmodule Switchboard.PlaneDocsWritesTest do
  # plane_create_item, docs_update and docs_publish against synthetic upstreams.
  use Switchboard.DataCase, async: true

  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs, only: [stub: 0, stub: 1, link_all: 1]

  alias Switchboard.{Scope, Tools}

  @rev 7

  setup do
    user =
      user_fixture(%{
        username: "ana",
        name: "Ana García",
        forgejo_id: 800_000 + System.unique_integer([:positive])
      })
      |> link_all()

    {:ok, scope: Scope.for_user(user, client_name: "test")}
  end

  describe "plane_create_item" do
    test "creates the item with resolved ids and Markdown as HTML", %{scope: scope} do
      stub()

      args = %{
        "project" => "demo",
        "title" => "Export invoices as PDF",
        "description" => "## Why\nAccountants need a PDF.",
        "priority" => "high",
        "state" => "in review",
        "assignees" => ["bruno", "ana@example.com"],
        "labels" => ["Billing"]
      }

      assert {:ok, msg} = Tools.run(scope, "plane_create_item", args)
      assert msg =~ "**DEMO-13**"
      assert msg =~ "/browse/DEMO-13/"

      assert_received {:upstream_write, "plane.test", "POST",
                       "/api/v1/workspaces/acme/projects/p-demo/work-items/", _, body}

      assert body["name"] == "Export invoices as PDF"
      assert body["description_html"] =~ "<h2>Why</h2>"
      assert body["priority"] == "high"
      assert body["state"] == "s-review"
      assert Enum.sort(body["assignees"]) == ["u-ana", "u-bruno"]
      assert body["labels"] == ["l-billing"]
    end

    test "only the title is required", %{scope: scope} do
      stub()

      assert {:ok, _} =
               Tools.run(scope, "plane_create_item", %{"project" => "DEMO", "title" => "x"})

      assert_received {:upstream_write, "plane.test", "POST", _, _, body}
      assert body == %{"name" => "x"}
    end

    test "names that don't resolve are errors listing the choices, and nothing is sent", %{
      scope: scope
    } do
      stub()
      base = %{"project" => "DEMO", "title" => "x"}

      assert {:error, msg} = Tools.run(scope, "plane_create_item", %{base | "project" => "NOPE"})
      assert msg =~ "no project NOPE"
      assert msg =~ "DEMO"
      refute msg =~ "OTHER"

      assert {:error, msg} = Tools.run(scope, "plane_create_item", %{base | "project" => "OTHER"})
      assert msg =~ "not a member"

      assert {:error, msg} =
               Tools.run(scope, "plane_create_item", Map.put(base, "state", "Blocked"))

      assert msg =~ "not a state"
      assert msg =~ "Todo, In Progress, In Review, Done"

      assert {:error, msg} =
               Tools.run(scope, "plane_create_item", Map.put(base, "assignees", ["bruno", "zed"]))

      assert msg =~ "zed"
      assert msg =~ "Members: bruno, ana"

      assert {:error, msg} =
               Tools.run(scope, "plane_create_item", Map.put(base, "labels", ["new"]))

      assert msg =~ "never created"
      assert msg =~ "billing, bug"

      assert {:error, msg} =
               Tools.run(scope, "plane_create_item", Map.put(base, "priority", "asap"))

      assert msg =~ "Invalid arguments: priority"

      assert {:error, msg} = Tools.run(scope, "plane_create_item", %{base | "title" => "  "})
      assert msg =~ "title"

      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "drops the project's cached item lists", %{scope: scope} do
      stub()
      cred = %{"token" => "plane-key-#{scope.user.id}"}
      Switchboard.Plane.my_items(cred, "u-ana")
      assert {:ok, _} = Switchboard.Plane.cached_my_items(cred, "u-ana")

      assert {:ok, _} =
               Tools.run(scope, "plane_create_item", %{"project" => "DEMO", "title" => "x"})

      assert :error = Switchboard.Plane.cached_my_items(cred, "u-ana")
    end

    test "a Plane failure is reported", %{scope: scope} do
      stub(%{
        {"plane.test", "/api/v1/workspaces/acme/projects/p-demo/work-items/"} => {:status, 500}
      })

      assert {:error, msg} =
               Tools.run(scope, "plane_create_item", %{"project" => "DEMO", "title" => "x"})

      assert msg =~ "Plane"
    end
  end

  describe "docs_update" do
    @id "s3c710nDoc"

    defp doc_update(scope, extra),
      do:
        Tools.run(
          scope,
          "docs_update",
          Map.merge(%{"id" => @id, "mode" => "append", "text" => "## Notes\nN"}, extra)
        )

    test "dry run by default: shows a diff and the revision, sends no write", %{scope: scope} do
      stub()
      assert {:ok, msg} = doc_update(scope, %{})
      assert msg =~ "Dry run, nothing was changed"
      assert msg =~ "+ ## Notes"
      assert msg =~ "Revision: `#{@rev}`"
      assert msg =~ "confirm: true"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "replace_section sends the whole new text and no publish or title", %{scope: scope} do
      stub()

      assert {:ok, _} =
               doc_update(scope, %{
                 "mode" => "replace_section",
                 "heading" => "## Rollback",
                 "text" => "## Rollback\nNew.",
                 "confirm" => true,
                 "revision" => @rev
               })

      assert_received {:upstream_write, "outline.test", "POST", "/api/documents.update", _, body}
      assert body["id"] == "doc-uuid-2"
      assert String.ends_with?(body["text"], "## Rollback\nNew.\n")
      assert body["text"] =~ "# Runbook"
      refute Map.has_key?(body, "publish")
      refute Map.has_key?(body, "title")
      refute Map.has_key?(body, "append")
    end

    test "append sends only the added text with append: true", %{scope: scope} do
      stub()
      assert {:ok, _} = doc_update(scope, %{"confirm" => true, "revision" => @rev})
      assert_received {:upstream_write, "outline.test", "POST", "/api/documents.update", _, body}
      assert body["editMode"] == "append"
      refute Map.has_key?(body, "append")
      assert body["lastRevision"] == 7
      assert body["text"] == "\n## Notes\nN\n"
    end

    test "title is only sent when asked", %{scope: scope} do
      stub()

      assert {:ok, _} =
               doc_update(scope, %{"title" => "New name", "confirm" => true, "revision" => @rev})

      assert_received {:upstream_write, "outline.test", "POST", "/api/documents.update", _, body}
      assert body["title"] == "New name"
    end

    test "a stale revision is refused and nothing is written", %{scope: scope} do
      stub()

      assert {:error, msg} =
               doc_update(scope, %{"confirm" => true, "revision" => 3})

      assert msg =~ "changed since the preview"
      assert msg =~ "dry run again"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "Outline's own compare-and-set rejection becomes the preview-again refusal", %{
      scope: scope
    } do
      stub(%{
        {"outline.test", "/api/documents.update"} => fn conn ->
          conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"ok" => false})
        end
      })

      assert {:error, msg} = doc_update(scope, %{"confirm" => true, "revision" => @rev})
      assert msg =~ "changed since the preview"
      assert msg =~ "dry run again"
    end

    test "confirm without a revision is refused", %{scope: scope} do
      stub()
      assert {:error, msg} = doc_update(scope, %{"confirm" => true})
      assert msg =~ "revision"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "missing and duplicate headings are refused with the headings found", %{scope: scope} do
      stub()

      assert {:error, msg} =
               doc_update(scope, %{
                 "mode" => "replace_section",
                 "heading" => "## Missing",
                 "confirm" => true,
                 "revision" => @rev
               })

      assert msg =~ "No heading"
      assert msg =~ "## Steps"

      stub(%{
        "outline.test" => fn conn ->
          Req.Test.json(conn, %{
            "data" => %{
              "id" => "d",
              "title" => "Dup",
              "url" => "/doc/x",
              "text" => "## A\n1\n## A\n2\n",
              "revision" => @rev
            }
          })
        end
      })

      assert {:error, msg} =
               doc_update(scope, %{
                 "mode" => "replace_section",
                 "heading" => "## A",
                 "text" => "## A\nx"
               })

      assert msg =~ "2 times"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "a heading inside a code block can't be edited", %{scope: scope} do
      stub()

      assert {:error, msg} =
               doc_update(scope, %{
                 "mode" => "replace_section",
                 "heading" => "## Not a heading",
                 "text" => "x"
               })

      assert msg =~ "No heading"
    end

    test "section modes need a heading; modes are checked", %{scope: scope} do
      stub()
      assert {:error, msg} = doc_update(scope, %{"mode" => "insert_after"})
      assert msg =~ "needs `heading`"
      assert {:error, msg} = doc_update(scope, %{"mode" => "merge"})
      assert msg =~ "Invalid arguments: mode"
    end

    test "a draft can be edited too, and a document link works", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               Tools.run(scope, "docs_update", %{
                 "id" => "http://outline.test/doc/qa-handoff-x1Y2z3W4v5",
                 "mode" => "replace_all",
                 "text" => "## Steps\nDo it."
               })

      assert msg =~ "Dry run"
    end

    test "an unchanged document says so", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               doc_update(scope, %{
                 "mode" => "replace_section",
                 "heading" => "## Rollback",
                 "text" => "## Rollback\n\nLast section."
               })

      assert msg =~ "Nothing would change"
    end
  end

  describe "docs_publish" do
    test "publishes the person's own draft and says who can see it", %{scope: scope} do
      stub()
      collection = "11111111-2222-3333-4444-555555555555"

      assert {:ok, msg} =
               Tools.run(scope, "docs_publish", %{
                 "id" => "x1Y2z3W4v5",
                 "collection_id" => collection
               })

      assert msg =~ "Published **QA handoff**"
      assert msg =~ "everyone with access"
      assert msg =~ "/doc/qa-handoff-x1Y2z3W4v5"

      assert_received {:upstream_write, "outline.test", "POST", "/api/documents.update", _, body}
      assert body["publish"] == true
      assert body["collectionId"] == collection
      assert body["id"] == "doc-uuid-3"
      refute Map.has_key?(body, "text")
    end

    test "an already published document is refused with its link", %{scope: scope} do
      stub()
      assert {:error, msg} = Tools.run(scope, "docs_publish", %{"id" => "s3c710nDoc"})
      assert msg =~ "already published"
      assert msg =~ "/doc/runbook-s3c710nDoc"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "someone else's draft is refused", %{scope: scope} do
      stub()
      assert {:error, msg} = Tools.run(scope, "docs_publish", %{"id" => "d4Raft0thr"})
      assert msg =~ "someone else"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "a bad collection id is refused", %{scope: scope} do
      stub()

      assert {:error, msg} =
               Tools.run(scope, "docs_publish", %{"id" => "x1Y2z3W4v5", "collection_id" => "nope"})

      assert msg =~ "UUID"
    end

    test "reports when Outline leaves it unpublished", %{scope: scope} do
      stub(%{
        {"outline.test", "/api/documents.update"} => fn conn ->
          Req.Test.json(conn, %{
            "data" => %{"title" => "x", "url" => "/doc/x", "publishedAt" => nil}
          })
        end
      })

      assert {:error, msg} = Tools.run(scope, "docs_publish", %{"id" => "x1Y2z3W4v5"})
      assert msg =~ "did not publish"
    end
  end
end
