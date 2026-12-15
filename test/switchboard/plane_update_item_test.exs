defmodule Switchboard.PlaneUpdateItemTest do
  # plane_update_item against the synthetic Plane in UpstreamStubs. DEMO-12 starts as:
  # "Export invoices as CSV", In Progress, high, assigned to ana, labelled billing, due 2099-11-30.
  use Switchboard.DataCase, async: true

  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs, only: [stub: 0, stub: 1, link_all: 1]

  alias Switchboard.{Scope, Tools}

  @patch_path "/api/v1/workspaces/acme/projects/p-demo/work-items/i-12/"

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

  defp edit(scope, args),
    do: Tools.run(scope, "plane_update_item", Map.put(args, "id", "DEMO-12"))

  defp patched do
    assert_received {:upstream_write, "plane.test", "PATCH", @patch_path, _, body}
    refute_received {:upstream_write, _, _, _, _, _}
    body
  end

  describe "partial PATCH" do
    test "sends only the changed keys", %{scope: scope} do
      stub()
      assert {:ok, msg} = edit(scope, %{"priority" => "urgent"})
      assert patched() == %{"priority" => "urgent"}
      assert msg =~ "Updated **DEMO-12** (Export invoices as CSV)"
      assert msg =~ "priority: high → **urgent**"
      assert msg =~ "/browse/DEMO-12/"
    end

    test "every field in one call", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               edit(scope, %{
                 "title" => "Export invoices as PDF",
                 "description" => "## Why\nAccountants need a PDF.",
                 "priority" => "low",
                 "state" => "in review",
                 "assignees" => ["bruno"],
                 "labels" => ["bug"],
                 "start_date" => "2099-11-01",
                 "target_date" => nil
               })

      body = patched()
      assert body["name"] == "Export invoices as PDF"
      assert body["description_html"] =~ "<h2>Why</h2>"
      assert body["priority"] == "low"
      assert body["state"] == "s-review"
      assert body["assignees"] == ["u-bruno"]
      assert body["labels"] == ["l-bug"]
      assert body["start_date"] == "2099-11-01"
      assert Map.has_key?(body, "target_date") and is_nil(body["target_date"])
      assert map_size(body) == 8

      assert msg =~ "title: Export invoices as CSV → **Export invoices as PDF**"
      assert msg =~ "description: replaced"
      assert msg =~ "state: In Progress → **In Review**"
      assert msg =~ "assignees: added bruno; removed ana"
      assert msg =~ "labels: added bug; removed billing"
      assert msg =~ "start date: none → **2099-11-01**"
      assert msg =~ "target date: 2099-11-30 → cleared"
    end

    test "title alone", %{scope: scope} do
      stub()
      assert {:ok, _} = edit(scope, %{"title" => "  New name  "})
      assert patched() == %{"name" => "New name"}
    end

    test "description replaces the whole body; empty clears it", %{scope: scope} do
      stub()
      assert {:ok, _} = edit(scope, %{"description" => "Just **this**."})
      assert patched() == %{"description_html" => "<p>Just <strong>this</strong>.</p>"}

      assert {:ok, msg} = edit(scope, %{"description" => ""})
      assert patched() == %{"description_html" => "<p></p>"}
      assert msg =~ "description: cleared"
    end

    test "state is matched like plane_set_state and the closest match is named", %{scope: scope} do
      stub()
      assert {:ok, msg} = edit(scope, %{"state" => "review"})
      assert patched() == %{"state" => "s-review"}
      assert msg =~ "(the closest state to \"review\")"
    end

    test "a date is normalized", %{scope: scope} do
      stub()
      assert {:ok, _} = edit(scope, %{"target_date" => "2099-12-24"})
      assert patched() == %{"target_date" => "2099-12-24"}
    end

    test "aliases: task, status, due_date", %{scope: scope} do
      stub()

      assert {:ok, _} =
               Tools.run(scope, "plane_update_item", %{
                 "task" => "demo-12",
                 "status" => "Done",
                 "due_date" => "2099-12-01"
               })

      assert patched() == %{"state" => "s-done", "target_date" => "2099-12-01"}
    end

    test "values equal to the current ones send nothing", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               edit(scope, %{
                 "title" => "Export invoices as CSV",
                 "priority" => "high",
                 "state" => "In Progress",
                 "add_assignees" => ["ana"],
                 "labels" => ["billing"],
                 "target_date" => "2099-11-30"
               })

      assert msg =~ "nothing changed"
      refute_received {:upstream_write, _, _, _, _, _}
    end
  end

  describe "add and remove" do
    test "add_assignees keeps the current ones", %{scope: scope} do
      stub()
      assert {:ok, msg} = edit(scope, %{"add_assignees" => ["bruno@example.com"]})
      assert patched() == %{"assignees" => ["u-ana", "u-bruno"]}
      assert msg =~ "assignees: added bruno"
    end

    test "remove_assignees drops only those", %{scope: scope} do
      stub()
      assert {:ok, msg} = edit(scope, %{"remove_assignees" => ["ana"]})
      assert patched() == %{"assignees" => []}
      assert msg =~ "assignees: removed ana"
    end

    test "add and remove together, by any accepted name", %{scope: scope} do
      stub()

      assert {:ok, msg} =
               edit(scope, %{"add_assignees" => ["bruno"], "remove_assignees" => ["ana"]})

      assert patched() == %{"assignees" => ["u-bruno"]}
      assert msg =~ "assignees: added bruno; removed ana"

      assert {:ok, msg} =
               edit(scope, %{"add_labels" => ["bug"], "remove_labels" => ["Billing"]})

      assert patched() == %{"labels" => ["l-bug"]}
      assert msg =~ "labels: added bug; removed billing"

      assert {:error, msg} =
               edit(scope, %{
                 "add_assignees" => ["bruno"],
                 "remove_assignees" => ["bruno@example.com"]
               })

      assert msg =~ "in both add_assignees and remove_assignees"
      refute_received {:upstream_write, _, _, _, _, _}

      assert {:ok, msg} = edit(scope, %{"add_labels" => ["bug"]})
      assert patched() == %{"labels" => ["l-billing", "l-bug"]}
      assert msg =~ "labels: added bug"

      # Removing someone who isn't assigned leaves the list out of the PATCH.
      assert {:ok, msg} = edit(scope, %{"priority" => "low", "remove_assignees" => ["bruno"]})
      assert patched() == %{"priority" => "low"}
      refute msg =~ "assignees"

      # Removing a label the item doesn't have changes nothing.
      assert {:ok, msg} = edit(scope, %{"remove_labels" => ["bug"]})
      assert msg =~ "nothing changed"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "a replace list and add/remove for the same field are refused", %{scope: scope} do
      stub()

      assert {:error, msg} =
               edit(scope, %{"labels" => ["bug"], "add_labels" => ["billing"]})

      assert msg =~ "either labels"
      refute_received {:upstream_write, _, _, _, _, _}
    end
  end

  describe "refusals (nothing is written)" do
    test "no fields given", %{scope: scope} do
      stub()
      assert {:error, msg} = edit(scope, %{})
      assert msg =~ "Nothing to change"
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "names that don't resolve list the choices and block every other change", %{
      scope: scope
    } do
      stub()

      assert {:error, msg} = edit(scope, %{"priority" => "low", "state" => "Shipped"})
      assert msg =~ "Its states: Todo, In Progress, In Review, Done"

      assert {:error, msg} =
               edit(scope, %{"title" => "x", "add_assignees" => ["bruno", "zed"]})

      assert msg =~ "zed"
      assert msg =~ "Members: bruno, ana"

      assert {:error, msg} = edit(scope, %{"priority" => "low", "remove_assignees" => ["zed"]})
      assert msg =~ "Not workspace members: zed"

      assert {:error, msg} = edit(scope, %{"title" => "x", "labels" => ["new"]})
      assert msg =~ "never created"
      assert msg =~ "billing, bug"

      assert {:error, msg} = edit(scope, %{"add_labels" => ["bug", "nope"]})
      assert msg =~ "No such label in DEMO: nope"

      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "bad values", %{scope: scope} do
      stub()

      assert {:error, msg} = edit(scope, %{"priority" => "asap"})
      assert msg =~ "Invalid arguments: priority"

      assert {:error, msg} = edit(scope, %{"title" => "  "})
      assert msg =~ "title must not be empty"

      assert {:error, msg} = edit(scope, %{"title" => String.duplicate("x", 256)})
      assert msg =~ "longer than 255"

      assert {:error, msg} = edit(scope, %{"target_date" => "next friday"})
      assert msg =~ "target_date must be a date"

      assert {:error, msg} = edit(scope, %{"start_date" => 20_991_231})
      assert msg =~ "Invalid arguments: start_date"

      assert {:error, msg} = edit(scope, %{"start_date" => "2099-12-31"})
      assert msg =~ "would be after target_date (2099-11-30)"

      assert {:error, msg} = edit(scope, %{"assignees" => ["ana", " "]})
      assert msg =~ "assignees has an empty entry"

      assert {:error, msg} =
               Tools.run(scope, "plane_update_item", %{"id" => "nope", "title" => "x"})

      assert msg =~ "PROJECT-123"

      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "an unknown id", %{scope: scope} do
      stub()

      assert {:error, msg} =
               Tools.run(scope, "plane_update_item", %{"id" => "DEMO-404", "priority" => "low"})

      assert msg =~ "no work item DEMO-404"
      refute_received {:upstream_write, _, _, _, _, _}
    end
  end

  describe "Plane failures" do
    test "a 429 on the write is explained plainly", %{scope: scope} do
      stub(%{{"plane.test", @patch_path} => {:status, 429}})
      assert {:error, msg} = edit(scope, %{"priority" => "urgent"})
      assert msg =~ "rate limit is used up"
    end

    test "a 429 on the read stops before any write", %{scope: scope} do
      stub(%{"plane.test" => {:status, 429}})
      assert {:error, msg} = edit(scope, %{"priority" => "urgent"})
      assert msg =~ "rate limit is used up"

      # After the 429 the key fails fast until the reset: nothing more is sent.
      assert {:error, _} = edit(scope, %{"priority" => "urgent"})
      refute_received {:upstream_write, _, _, _, _, _}
    end

    test "a server error is reported", %{scope: scope} do
      stub(%{{"plane.test", @patch_path} => {:status, 500}})
      assert {:error, msg} = edit(scope, %{"priority" => "urgent"})
      assert msg =~ "Plane"
    end

    test "the write drops the item's cached reads", %{scope: scope} do
      stub()
      assert {:ok, _} = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-12"})
      assert {:ok, _} = edit(scope, %{"priority" => "urgent"})

      test = self()

      Req.Test.stub(Switchboard.Upstreams, fn conn ->
        send(test, {:plane_read, conn.request_path})
        Req.Test.json(conn, %{"error" => "down"})
      end)

      _ = Tools.run(scope, "plane_get_item", %{"id" => "DEMO-12"})
      assert_received {:plane_read, "/api/v1/workspaces/acme/work-items/DEMO-12/"}
    end
  end
end
