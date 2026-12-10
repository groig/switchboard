defmodule Switchboard.Tools.PlaneCreateItem do
  @moduledoc "Creates a Plane work item as the person. Names that don't resolve are errors."
  use Switchboard.Tools.Support

  alias Switchboard.Plane
  alias Switchboard.Plane.Html

  @max_title 255
  @max_description 20_000
  @priorities ~w(urgent high medium low none)

  @impl true
  def name, do: "plane_create_item"
  @impl true
  def title, do: "Create a Plane item"
  @impl true
  def description,
    do:
      "Creates a new work item in a Plane project as you, with your own Plane key. `description` " <>
        "is Markdown (headings, lists, code, bold). `state`, `assignees` (usernames or emails) " <>
        "and `labels` must name existing ones: a name that doesn't resolve is an error listing " <>
        "the valid choices, and labels are never created. This writes to Plane: before calling " <>
        "it, show the user the exact title, description and fields and get their explicit OK " <>
        "(confirm first). Returns the new identifier and its link."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "project" => %{"type" => "string", "description" => "Project identifier, e.g. DEMO."},
        "title" => %{"type" => "string", "description" => "Up to #{@max_title} characters."},
        "description" => %{"type" => "string", "description" => "Markdown body (optional)."},
        "priority" => %{"type" => "string", "enum" => @priorities},
        "state" => %{"type" => "string", "description" => "A state name of that project."},
        "assignees" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Workspace members, by username or email."
        },
        "labels" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Existing label names of that project."
        }
      },
      "required" => ["project", "title"]
    }
  end

  @impl true
  def annotations,
    do: %{read_only: false, destructive: false, idempotent: false, open_world: true}

  @impl true
  def connections, do: [:plane]

  @impl true
  def aliases, do: %{"name" => "title", "project_id" => "project", "assignee" => "assignees"}

  @impl true
  def example do
    %{
      args: %{
        "project" => "DEMO",
        "title" => "Export invoices as PDF",
        "description" => "## Why\nAccountants need a PDF too.",
        "priority" => "medium",
        "labels" => ["billing"]
      },
      output:
        "Created **DEMO-13** (Export invoices as PDF) as you: https://projects.example.com/demo/browse/DEMO-13/"
    }
  end

  @impl true
  def call(scope, %{"project" => project, "title" => title} = args) do
    title = String.trim(title)
    description = String.trim(to_string(args["description"] || ""))
    priority = args["priority"] && String.downcase(String.trim(args["priority"]))

    with true <- title != "" || {:error, "title must not be empty"},
         true <-
           String.length(title) <= @max_title ||
             {:error, "title is longer than #{@max_title} characters"},
         true <-
           String.length(description) <= @max_description ||
             {:error, "description is longer than #{@max_description} characters"},
         true <-
           (is_nil(priority) or priority in @priorities) ||
             {:error, "priority must be one of: #{Enum.join(@priorities, ", ")}"},
         {:ok, assignees} <- names(args["assignees"], "assignees"),
         {:ok, labels} <- names(args["labels"], "labels"),
         {:ok, cred} <- cred(scope, :plane),
         {:ok, proj} <- find_project(cred, scope, project),
         {:ok, state_id} <- resolve_state(cred, scope, proj, args["state"]),
         {:ok, assignee_ids} <- resolve_assignees(cred, scope, assignees),
         {:ok, label_ids} <- resolve_labels(cred, scope, proj, labels) do
      attrs =
        %{"name" => title}
        |> put_if("description_html", description != "" && Html.from_markdown(description))
        |> put_if("priority", priority)
        |> put_if("state", state_id)
        |> put_if("assignees", assignee_ids != [] && assignee_ids)
        |> put_if("labels", label_ids != [] && label_ids)

      case Plane.create_item(cred, proj["id"], attrs) do
        {:ok, %{"sequence_id" => seq}} when is_integer(seq) ->
          id = "#{proj["identifier"]}-#{seq}"
          {:ok, "Created **#{id}** (#{cell(title, 100)}) as you: #{Plane.browse_url(id)}"}

        {:ok, _} ->
          {:error,
           "Plane answered without the new item's number. Check the project #{proj["identifier"]} in Plane before trying again."}

        {:error, reason} ->
          {:error, problem(:plane, reason)}
      end
    end
  end

  defp put_if(map, _key, falsy) when falsy in [nil, false], do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp names(nil, _), do: {:ok, []}

  defp names(list, field) when is_list(list) do
    list = Enum.map(list, &(&1 |> to_string() |> String.trim()))

    if Enum.any?(list, &(&1 == "")),
      do: {:error, "#{field} has an empty entry"},
      else: {:ok, Enum.uniq(list)}
  end

  defp names(_, field), do: {:error, "#{field} must be a list of names"}

  defp find_project(cred, scope, wanted) do
    wanted = wanted |> String.trim() |> String.upcase()

    with {:ok, projects} <- Plane.projects(cred, scope.user.id) |> plane_error() do
      case Enum.find(projects, &(String.upcase(&1["identifier"] || "") == wanted)) do
        %{"is_member" => false} = p ->
          {:error,
           "You are not a member of Plane project #{p["identifier"]}, so you can't create items there."}

        nil ->
          ids =
            projects |> Enum.filter(& &1["is_member"]) |> Enum.map_join(", ", & &1["identifier"])

          {:error,
           "Plane has no project #{cell(wanted)} that you can use. Your projects: #{ids}."}

        p ->
          {:ok, p}
      end
    end
  end

  defp resolve_state(_cred, _scope, _proj, nil), do: {:ok, nil}

  defp resolve_state(cred, scope, proj, wanted) do
    with {:ok, states} <- Plane.states(cred, scope.user.id, proj["id"]) |> plane_error() do
      case Enum.find(states, &(norm(&1["name"]) == norm(wanted))) do
        nil ->
          {:error,
           "\"#{cell(wanted)}\" is not a state of #{proj["identifier"]}. Its states: #{Enum.map_join(states, ", ", & &1["name"])}."}

        state ->
          {:ok, state["id"]}
      end
    end
  end

  defp resolve_assignees(_cred, _scope, []), do: {:ok, []}

  defp resolve_assignees(cred, scope, wanted) do
    with {:ok, members} <- Plane.member_list(cred, scope.user.id) |> plane_error() do
      results =
        Enum.map(wanted, fn w ->
          case Enum.find(members, &(norm(&1["name"]) == norm(w) or norm(&1["email"]) == norm(w))) do
            nil -> {:missing, w}
            m -> {:ok, m["id"]}
          end
        end)

      case for({:missing, w} <- results, do: w) do
        [] ->
          {:ok, for({:ok, id} <- results, do: id)}

        missing ->
          valid = members |> Enum.map(&(&1["name"] || &1["email"])) |> Enum.join(", ")

          {:error,
           "Not workspace members: #{Enum.map_join(missing, ", ", &cell/1)}. Members: #{valid}."}
      end
    end
  end

  defp resolve_labels(_cred, _scope, _proj, []), do: {:ok, []}

  defp resolve_labels(cred, scope, proj, wanted) do
    with {:ok, labels} <- Plane.labels(cred, scope.user.id, proj["id"]) |> plane_error() do
      results =
        Enum.map(wanted, fn w ->
          case Enum.find(labels, &(norm(&1["name"]) == norm(w))) do
            nil -> {:missing, w}
            l -> {:ok, l["id"]}
          end
        end)

      case for({:missing, w} <- results, do: w) do
        [] ->
          {:ok, for({:ok, id} <- results, do: id)}

        missing ->
          {:error,
           "No such label in #{proj["identifier"]}: #{Enum.map_join(missing, ", ", &cell/1)} " <>
             "(labels are never created). Its labels: #{Enum.map_join(labels, ", ", & &1["name"])}."}
      end
    end
  end

  defp norm(nil), do: nil
  defp norm(s), do: s |> to_string() |> String.trim() |> String.downcase()

  defp plane_error({:error, reason}), do: {:error, problem(:plane, reason)}
  defp plane_error(ok), do: ok
end
