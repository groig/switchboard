defmodule Switchboard.Tools.PlaneProjects do
  @moduledoc "Discover Plane project identifiers in the configured workspace."
  use Switchboard.Tools.Support

  alias Switchboard.Plane

  @impl true
  def name, do: "plane_projects"
  @impl true
  def title, do: "Plane projects"
  @impl true
  def description,
    do:
      "Shows the single Plane workspace Switchboard serves and lists the first 100 visible " <>
        "projects with identifiers, names and membership. Use the identifier as `project` " <>
        "in other Plane tools. Costs 0–1 Plane requests (cached)."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "member_only" => %{
          "type" => "boolean",
          "default" => false,
          "description" => "Show only projects the user belongs to."
        }
      }
    }
  end

  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:plane]

  @impl true
  def example do
    %{
      args: %{},
      output: """
      ## Plane workspace: demo
      https://plane.example.com/demo/

      <untrusted source="plane">
      | Identifier | Name | Member |
      |---|---|---|
      | DEMO | Website | yes |
      | MOBILE | Mobile app | no |
      </untrusted>

      Use the identifier as `project` in other `plane_*` tools.
      """
    }
  end

  @impl true
  def call(scope, args) do
    with {:ok, cred} <- cred(scope, :plane) do
      case Plane.projects(cred, scope.user.id) do
        {:ok, projects} -> {:ok, render(projects, args["member_only"])}
        {:error, reason} -> {:error, problem(:plane, reason)}
      end
    end
  end

  defp render(projects, member_only) do
    notes =
      if length(projects) >= 100,
        do: ["Only the first 100 visible projects were checked, before filtering by membership."],
        else: []

    visible = if member_only, do: Enum.filter(projects, & &1["is_member"]), else: projects

    body =
      case visible do
        [] when member_only == true -> "No memberships found in the projects checked."
        [] -> "No visible projects."
        projects -> project_table(projects)
      end

    """
    ## Plane workspace: #{Plane.workspace()}
    #{Plane.workspace_url()}

    #{body}

    Use the identifier as `project` in other `plane_*` tools.\
    """
    |> with_notes(notes)
  end

  defp project_table(projects) do
    rows =
      for p <- Enum.sort_by(projects, & &1["identifier"]) do
        [cell(p["identifier"]), cell(p["name"]), if(p["is_member"], do: "yes", else: "no")]
      end

    table(~w(Identifier Name Member), rows) |> untrusted("plane")
  end
end
