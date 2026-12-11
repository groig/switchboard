defmodule Switchboard.Tools.PlaneCycles do
  @moduledoc "A Plane project's cycles (sprints): dates, status and progress."
  use Switchboard.Tools.Support

  alias Switchboard.Plane

  @statuses ~w(all current upcoming completed draft)
  @recent_completed 5
  @order %{current: 0, upcoming: 1, draft: 2, completed: 3}

  @impl true
  def name, do: "plane_cycles"
  @impl true
  def title, do: "Plane cycles"
  @impl true
  def description,
    do:
      "Lists a Plane project's cycles (sprints) with their dates, status (current, upcoming, " <>
        "completed, draft) and progress (done / total work items, when Plane reports it): the " <>
        "current and upcoming ones, drafts and the last #{@recent_completed} completed " <>
        "(`status` narrows it). Use plane_cycle_items to read one cycle's work items."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "project" => %{
          "type" => "string",
          "description" => "Project identifier, e.g. DEMO (a task id like DEMO-12 works too)."
        },
        "status" => %{
          "type" => "string",
          "enum" => @statuses,
          "description" =>
            "all (default: current, upcoming, drafts and the last #{@recent_completed} " <>
              "completed), or only current, upcoming, completed (all of them) or draft."
        }
      },
      "required" => ["project"]
    }
  end

  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:plane]

  @impl true
  def aliases,
    do: %{
      "project_id" => "project",
      "project_identifier" => "project",
      "id" => "project",
      "view" => "status",
      "cycle_view" => "status",
      "state" => "status"
    }

  @impl true
  def example do
    %{
      args: %{"project" => "DEMO"},
      output: """
      ## DEMO cycles (3 of 5)

      | Cycle | Status | Dates | Progress |
      |---|---|---|---|
      | Sprint 14 | current | 2026-12-01 → 2026-12-14 | 5/12 done, 4 in progress, 3 to do |
      | Sprint 15 | upcoming | 2026-12-15 → 2026-12-28 | 0/2 done, 2 to do |
      | Sprint 13 | completed | 2026-11-17 → 2026-11-30 | 10/11 done, 1 to do |

      Read a cycle's work items with `plane_cycle_items` (project DEMO; cycle name, or nothing for the current one).

      **Notes**
      - 2 older completed cycles not shown; pass status "completed" to list them all.
      """
    }
  end

  @impl true
  def call(scope, %{"project" => project} = args) do
    status = args["status"] || "all"

    with true <-
           status in @statuses || {:error, "status must be one of #{Enum.join(@statuses, ", ")}"},
         {:ok, cred} <- cred(scope, :plane),
         {:ok, proj} <- project(cred, scope, project) do
      case Plane.cycles(cred, proj["id"]) do
        {:ok, cycles} -> {:ok, render(proj, cycles, status)}
        {:error, reason} -> {:error, cycles_problem(proj, reason)}
      end
    end
  end

  @doc "The line for a project whose cycles couldn't be read (shared with plane_cycle_items)."
  def cycles_problem(proj, :forbidden),
    do: "Plane denied access to the cycles of #{proj["identifier"]}. Check your project access."

  def cycles_problem(proj, :not_found),
    do:
      "Plane has no cycles route for #{proj["identifier"]} (cycles may be turned off for the project)."

  def cycles_problem(_proj, reason), do: problem(:plane, reason)

  @doc """
  Resolves a project identifier (`DEMO`, or a task id `DEMO-12`) among the projects the person's
  key can see. `{:ok, project}` or `{:error, line}` listing their projects.
  """
  def project(cred, scope, wanted) do
    wanted =
      wanted
      |> to_string()
      |> String.trim()
      |> String.upcase()
      |> String.replace(~r/-\d+\z/, "")

    case Plane.projects(cred, scope.user.id) do
      {:ok, projects} ->
        case Enum.find(projects, &(String.upcase(&1["identifier"] || "") == wanted)) do
          nil ->
            ids =
              projects
              |> Enum.filter(& &1["is_member"])
              |> Enum.map_join(", ", & &1["identifier"])

            {:error,
             "Plane has no project #{cell(wanted, 20)} that you can see. Your projects: #{ids}."}

          p ->
            {:ok, p}
        end

      {:error, reason} ->
        {:error, problem(:plane, reason)}
    end
  end

  @doc "Cycles sorted for display: current, upcoming (soonest first), drafts, completed (newest first)."
  def sorted(cycles, today \\ Date.utc_today()) do
    Enum.sort_by(cycles, fn c ->
      status = Plane.cycle_status(c, today)
      date = c["start_date"] || ""
      key = if status == :completed, do: invert(c["end_date"] || ""), else: date
      {@order[status], key, c["name"] || ""}
    end)
  end

  # Newest first for completed cycles: compare the dates' complement.
  defp invert(date), do: date |> String.to_charlist() |> Enum.map(&(255 - &1))

  @doc "A cycle's dates as `start → end`, or `no dates`."
  def dates(c) do
    if c["start_date"] || c["end_date"],
      do: "#{Markdown.date(c["start_date"])} → #{Markdown.date(c["end_date"])}",
      else: "no dates"
  end

  @doc "Progress from Plane's counts (`5/12 done, 4 in progress, 3 to do`), or `–`."
  def progress(c) do
    total = c["total_issues"] || c["total_work_items"]

    if is_integer(total) do
      count = fn key -> c["#{key}_issues"] || c["#{key}_work_items"] || 0 end
      to_do = count.("unstarted") + count.("backlog")

      [
        "#{count.("completed")}/#{total} done",
        count.("started") > 0 && "#{count.("started")} in progress",
        to_do > 0 && "#{to_do} to do",
        count.("cancelled") > 0 && "#{count.("cancelled")} cancelled"
      ]
      |> Enum.filter(& &1)
      |> Enum.join(", ")
    else
      "–"
    end
  end

  defp render(proj, cycles, status) do
    today = Date.utc_today()
    all = sorted(cycles, today)
    with_status = Enum.map(all, &{&1, Plane.cycle_status(&1, today)})

    {shown, notes} =
      case status do
        "all" ->
          completed = for {c, :completed} <- with_status, do: c
          older = Enum.drop(completed, @recent_completed)
          shown = for {c, s} <- with_status, s != :completed or c not in older, do: c

          notes =
            if older == [],
              do: [],
              else: [
                "#{length(older)} older completed cycles not shown; pass status \"completed\" to list them all."
              ]

          {shown, notes}

        wanted ->
          {for({c, s} <- with_status, Atom.to_string(s) == wanted, do: c), []}
      end

    id = proj["identifier"]

    header =
      if length(shown) == length(cycles),
        do: "## #{id} cycles (#{length(cycles)})",
        else: "## #{id} cycles (#{length(shown)} of #{length(cycles)})"

    body =
      case shown do
        [] ->
          if status == "all",
            do: "(no cycles)",
            else: "(no #{status} cycles)"

        _ ->
          table(
            ["Cycle", "Status", "Dates", "Progress"],
            Enum.map(shown, fn c ->
              [
                cell(c["name"], 80),
                Atom.to_string(Plane.cycle_status(c, today)),
                dates(c),
                progress(c)
              ]
            end)
          ) <>
            "\n\nRead a cycle's work items with `plane_cycle_items` (project #{id}; cycle name, " <>
            "or nothing for the current one)."
      end

    (header <> "\n\n" <> body)
    |> with_notes(notes)
    |> Markdown.cap(12_000, "pass a status to list fewer cycles")
  end
end
