defmodule Switchboard.PlaneCyclesTest do
  # plane_cycles and plane_cycle_items against the synthetic Plane in UpstreamStubs (DEMO has a
  # current, an upcoming, a draft and seven completed cycles, one archived).
  use Switchboard.DataCase, async: true

  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs, only: [stub: 0, stub: 1, link_all: 1]

  alias Switchboard.{Plane, Scope, Tools}
  alias Switchboard.Tools.PlaneCycles

  @ws "/api/v1/workspaces/acme"

  setup do
    user =
      user_fixture(%{username: "ana", forgejo_id: 720_000 + System.unique_integer([:positive])})
      |> link_all()

    {:ok, scope: Scope.for_user(user, client_name: "test")}
  end

  describe "plane_cycles" do
    test "current, upcoming and draft first, then the last 5 completed", %{scope: scope} do
      stub()
      assert {:ok, md} = Tools.run(scope, "plane_cycles", %{"project" => "demo"})

      assert md =~ "## DEMO cycles (8 of 9)"

      assert md =~
               ~r/\| Sprint 8 \| current \| \d{4}-\d\d-\d\d → \d{4}-\d\d-\d\d \| 1\/4 done, 1 in progress, 2 to do \|/

      assert md =~ "| Sprint 9 | upcoming |"
      assert md =~ "| Ideas | draft | no dates | – |"
      assert md =~ "| Sprint 7 | completed |"
      assert md =~ "| Sprint 3 | completed |"
      refute md =~ "Sprint 2 "
      # Archived cycles are left out.
      refute md =~ "Sprint 1 "
      assert md =~ "1 older completed cycles not shown"

      order =
        for n <- ["Sprint 8", "Sprint 9", "Ideas", "Sprint 7", "Sprint 3"],
            do: :binary.match(md, n)

      assert order == Enum.sort(order)

      # One request for every view; the status is derived from the dates.
      assert_received {:plane_cycles, %{"cycle_view" => "all", "per_page" => "100"}}
    end

    test "status narrows the list", %{scope: scope} do
      stub()

      {:ok, md} =
        Tools.run(scope, "plane_cycles", %{"project" => "DEMO", "status" => "completed"})

      assert md =~ "Sprint 2"
      refute md =~ "Sprint 8"
      refute md =~ "not shown"

      {:ok, md} =
        Tools.run(scope, "plane_cycles", %{"project" => "DEMO-12", "view" => "upcoming"})

      assert md =~ "## DEMO cycles (1 of 9)"
      assert md =~ "Sprint 9"

      assert {:error, msg} =
               Tools.run(scope, "plane_cycles", %{"project" => "DEMO", "status" => "soon"})

      assert msg =~ "status"
    end

    test "unknown projects and Plane errors", %{scope: scope} do
      stub()
      assert {:error, msg} = Tools.run(scope, "plane_cycles", %{"project" => "NOPE"})
      assert msg =~ "no project NOPE"
      assert msg =~ "Your projects: DEMO"

      stub(%{{"plane.test", @ws <> "/projects/p-demo/cycles/"} => {:status, 403}})
      assert {:error, msg} = Tools.run(scope, "plane_cycles", %{"project" => "DEMO"})
      assert msg =~ "denied access to the cycles of DEMO"
    end
  end

  describe "plane_cycle_items" do
    test "the current cycle by default, grouped by state, with progress", %{scope: scope} do
      stub()
      assert {:ok, md} = Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO"})

      assert md =~ "## DEMO · Sprint 8"
      assert md =~ "current · "
      assert md =~ "1/4 done, 1 in progress, 2 to do"
      assert md =~ ~s(<untrusted source="plane" cycle="Sprint 8">\nFinish the invoice exports.)
      assert md =~ "### In progress (1)"
      assert md =~ "| DEMO-31 | Export invoices as CSV | high | ana | 2099-12-10 |"
      assert md =~ "| DEMO-33 | Remove legacy export | low | bruno | – |"
      assert md =~ "Check \\| pipes in titles"

      order =
        for h <- ["In progress", "To do", "Backlog", "Done"], do: :binary.match(md, "### " <> h)

      assert order == Enum.sort(order)

      assert_received {:plane_cycle_items, params}
      assert params["expand"] == "state"
      assert params["per_page"] == "100"
    end

    test "a cycle by name, part of a name or id; unknown and ambiguous ones list choices", %{
      scope: scope
    } do
      stub()

      for cycle <- ["Sprint 9", "sprint 9", "cy-next"] do
        {:ok, md} =
          Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO", "cycle" => cycle})

        assert md =~ "## DEMO · Sprint 9"
        assert md =~ "upcoming · "
        assert md =~ "(no work items in this cycle)"
      end

      {:ok, md} =
        Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO", "sprint" => "current"})

      assert md =~ "## DEMO · Sprint 8"

      assert {:error, msg} =
               Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO", "cycle" => "Sprint"})

      assert msg =~ "More than one cycle of DEMO matches"

      assert {:error, msg} =
               Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO", "cycle" => "Q9"})

      assert msg =~ "has no cycle \"Q9\""
      assert msg =~ "Sprint 8 (current,"
    end

    test "no current cycle says so and lists the others", %{scope: scope} do
      cycles = Enum.reject(Switchboard.UpstreamStubs.plane_cycles(), &(&1["id"] == "cy-current"))

      stub(%{
        {"plane.test", @ws <> "/projects/p-demo/cycles/"} => fn conn ->
          Req.Test.json(conn, %{"results" => cycles})
        end
      })

      assert {:error, msg} = Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO"})
      assert msg =~ "DEMO has no current cycle"
      assert msg =~ "Sprint 9 (upcoming,"
    end

    test "a cycle with more items than one read says so", %{scope: scope} do
      items =
        for n <- 1..100 do
          %{
            "id" => "i-#{n}",
            "name" => "Task #{n}",
            "sequence_id" => n,
            "state" => %{"name" => "Todo", "group" => "unstarted"},
            "assignees" => []
          }
        end

      stub(%{
        {"plane.test", @ws <> "/projects/p-demo/cycles/cy-current/cycle-issues/"} => fn conn ->
          send(self_pid(conn), {:page, URI.decode_query(conn.query_string)["cursor"]})

          Req.Test.json(conn, %{
            "results" => items,
            "next_page_results" => true,
            "next_cursor" => "100:1:0"
          })
        end
      })

      {:ok, md} = Tools.run(scope, "plane_cycle_items", %{"project" => "DEMO"})
      assert md =~ "Only the first #{Plane.cycle_item_limit()} work items of this cycle were read"
      assert md =~ "### To do (#{Plane.cycle_item_limit()})"
      assert_received {:page, nil}
      assert_received {:page, "100:1:0"}
    end
  end

  test "cycle status from dates" do
    today = ~D[2026-12-11]

    assert Plane.cycle_status(%{"start_date" => "2026-12-01", "end_date" => "2026-12-11"}, today) ==
             :current

    assert Plane.cycle_status(%{"start_date" => "2026-12-12", "end_date" => "2026-12-20"}, today) ==
             :upcoming

    assert Plane.cycle_status(%{"start_date" => "2026-11-01", "end_date" => "2026-12-10"}, today) ==
             :completed

    assert Plane.cycle_status(%{"start_date" => nil}, today) == :draft
    assert PlaneCycles.progress(%{"name" => "x"}) == "–"
  end

  defp self_pid(conn), do: conn.private.test_pid
end
