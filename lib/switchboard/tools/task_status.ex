defmodule Switchboard.Tools.TaskStatus do
  @moduledoc """
  The whole story of a work item across systems: the Plane item, the PRs and commits that
  mention it with their CI, the release that shipped it, and the errors after that release.
  """
  use Switchboard.Tools.Support

  alias Switchboard.{DocuSeal, FanOut, Plane, Releases, Repos, Signoffs}
  alias Switchboard.Signoffs.Requester
  alias Switchboard.Tools.{ForgejoRender, ReleaseRender}

  @max_prs 4

  @impl true
  def name, do: "task_status"
  @impl true
  def title, do: "Task status across systems"
  @impl true
  def description,
    do:
      "The whole story of a work item (e.g. PROJ-123): its Plane state, requester, sign-off history " <>
        "and scope freshness when sign-offs are configured, the pull requests " <>
        "(Forgejo, and GitHub when you connected it) and commits that mention it with their CI " <>
        "status, the production release that shipped " <>
        "it (or \"not in production yet\"), and the Argus errors after that release. Systems " <>
        "that are not connected or not answering are skipped with a note."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "Work item identifier, e.g. PROJ-123."}
      },
      "required" => ["id"]
    }
  end

  @impl true
  def aliases, do: Switchboard.Tools.Support.task_aliases("id")

  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:plane, :forgejo, :github]

  @impl true
  def example do
    %{
      args: %{"id" => "DEMO-12"},
      output: """
      ## DEMO-12: Export invoices as CSV

      **Plane:** Done (completed) · priority high · ana · https://projects.example.com/demo/browse/DEMO-12/

      ### Pull requests

      | PR | State | CI | Reviews |
      |---|---|---|---|
      | [demo/app#42](https://git.example.com/demo/app/pulls/42) | merged | ✅ success | bruno: approved |

      Commits naming it: `4f2c9e1a3b` (demo/app#42)

      ### Production

      🚀 Shipped in **demo release-demo.3** on 2026-11-26 10:02 (Europe/Madrid), named in a commit. Health: 🟡 yellow (watching the first 24 h).

      ### Errors after the release

      <untrusted source="argus">
      | ID | Title | From this release | Link |
      |---|---|---|---|
      | 7 | KeyError: 'currency' | no | https://bugs.example.com/demo/issues/7 |
      </untrusted>
      """
    }
  end

  @impl true
  def call(scope, %{"id" => id}) do
    id = id |> String.trim() |> String.upcase()

    if Plane.identifier?(id) do
      tracked? = Signoffs.tracked?(id)

      status(scope, id, fn -> plane(scope, id, tracked?) end, tracked? or Signoffs.enabled?())
    else
      {:error, "id must look like PROJECT-123"}
    end
  end

  @doc "Task status for a workflow that has already read Plane and presents sign-off separately."
  def related(scope, id, plane_result) do
    status(scope, id, fn -> plane_result end, false)
  end

  defp status(scope, id, read_plane, show_signoffs?) do
    results =
      FanOut.run(
        [
          {:plane, :plane, read_plane},
          {:prs, Repos.systems(scope), fn -> prs(scope, id) end},
          {:releases, :releases, fn -> Releases.list(limit: 200) end}
        ],
        timeout: 9_000
      )

    {:ok, render(scope, id, results, show_signoffs?) |> Markdown.cap()}
  end

  defp plane(scope, id, tracked?) do
    with {:ok, cred} <- Switchboard.Upstreams.credential(scope, :plane) do
      if tracked?, do: Plane.fresh_item(cred, id), else: Plane.item(cred, id)
    end
  end

  # PRs whose title, body or branch names the task (Forgejo, and GitHub for people who connected
  # it), newest first, each with CI and the commits naming it. A failing system is a note.
  defp prs(scope, id) do
    with {:ok, found, notes} <- Repos.search_all(scope, q: id, state: "all", limit: 20) do
      pattern = ~r/\b#{Regex.escape(id)}\b/i

      found
      |> Enum.filter(&names_task?(&1, pattern))
      |> Enum.take(@max_prs)
      |> Task.async_stream(&pr_detail(scope, &1, pattern), timeout: 8_000, on_timeout: :kill_task)
      |> Enum.flat_map(fn
        {:ok, detail} -> [detail]
        _ -> []
      end)
      |> then(&{:ok, &1, notes})
    end
  end

  defp names_task?(pr, pattern) do
    Enum.any?(
      [pr["title"], pr["body"], get_in(pr, ["head", "ref"])],
      &(is_binary(&1) and &1 =~ pattern)
    )
  end

  defp pr_detail(scope, issue, pattern) do
    full = get_in(issue, ["repository", "full_name"]) || ""
    {:ok, ref} = Repos.ref_for(issue)
    client = Repos.client(ref)
    {owner, repo} = {ref.owner, ref.name}

    with {:ok, pr} <- client.pull(scope, owner, repo, issue["number"]) do
      sha = get_in(pr, ["head", "sha"])

      status =
        case client.status(scope, owner, repo, sha) do
          {:ok, s} -> ForgejoRender.check_state(s["state"])
          _ -> "–"
        end

      reviews =
        case client.reviews(scope, owner, repo, pr["number"]) do
          {:ok, r} -> ForgejoRender.reviews_summary(r, pr["requested_reviewers"])
          _ -> "–"
        end

      commits =
        case client.pull_commits(scope, owner, repo, pr["number"]) do
          {:ok, list} ->
            for c <- list, (get_in(c, ["commit", "message"]) || "") =~ pattern, do: c["sha"]

          _ ->
            []
        end

      %{repo: full, pr: pr, ci: status, reviews: reviews, commits: commits}
    else
      _ -> %{repo: full, pr: issue, ci: "–", reviews: "–", commits: []}
    end
  end

  defp render(scope, id, results, show_signoffs?) do
    {head, notes} = plane_section(id, results.plane)
    signoffs = signoff_section(scope, id, results.plane, show_signoffs?)
    {pr_md, pr_notes} = pr_section(results.prs)
    {prod_md, errors_md, rel_notes} = release_section(scope, id, results.releases)

    """
    #{head}
    #{signoffs}\

    ### Pull requests

    #{pr_md}

    ### Production

    #{prod_md}
    #{if errors_md, do: "\n### Errors after the release\n\n" <> errors_md, else: ""}\
    """
    |> String.trim_trailing()
    |> with_notes(notes ++ pr_notes ++ rel_notes)
  end

  defp plane_section(id, {:ok, item}) do
    state = item["state"] || %{}
    who = Enum.map_join(item["assignees"] || [], ", ", &(&1["display_name"] || "?"))

    {"## #{id}: #{cell(item["name"], 200)}\n\n**Plane:** #{cell(state["name"])} (#{state["group"] || "?"}) · priority #{cell(item["priority"])} · #{cell(who)} · #{Plane.browse_url(id)}",
     []}
  end

  defp plane_section(id, {:error, :not_found}),
    do: {"## #{id}", ["Plane has no work item #{id}, or you can't see it."]}

  defp plane_section(id, {:error, reason}), do: {"## #{id}", [problem(:plane, reason)]}

  defp signoff_section(scope, id, {:ok, item}, true) do
    %{requester: requester, history: history, scope_hash: hash} = Signoffs.task_details(id, item)

    "\n### Sign-off\n\n" <>
      requester_status(requester, id) <>
      "\n\n" <> signoff_history(history, scope, id, hash, requester) <> "\n"
  end

  defp signoff_section(_scope, _id, _plane_result, _show_signoffs?), do: ""

  defp requester_status(nil, _id), do: "No requester listed on the task."
  defp requester_status(:ambiguous, _id), do: "The task lists different requester emails."

  defp requester_status({_name, _email} = requester, id) do
    "**Task requester (Solicitante):**\n\n" <>
      untrusted(Requester.format(requester), "plane", item: id)
  end

  defp signoff_history([], _scope, _id, _hash, _requester), do: "No sign-off requested."

  defp signoff_history(history, scope, id, hash, requester) do
    rows =
      Enum.map(history, fn signoff ->
        [
          version(signoff),
          signer_cell(signoff, requester),
          if(signoff.signed_at, do: "Signed", else: signoff_status(signoff)),
          cell(signoff.decision),
          time(signoff.signed_at || signoff.resolved_at || signoff.inserted_at, scope),
          freshness(signoff, hash),
          cell(signoff.decision_comment, 240)
        ]
      end)

    history_table =
      table(["Version", "Signer", "Signature", "Decision", "Date", "Scope", "Comment"], rows)

    latest = Enum.find(history, & &1.signed_at)

    reminder =
      if latest && Signoffs.scope_freshness(latest, hash) == :stale,
        do: "\n\nScope changed after signing: request a new signature.",
        else: ""

    outcome_label_note(history, id) <> untrusted(history_table, "docuseal", item: id) <> reminder
  end

  defp outcome_label_note(history, id) do
    latest_attempt = Enum.find(history, &Map.has_key?(&1.deliveries, &1.status <> "_label"))

    with %{status: status, deliveries: deliveries} <- latest_attempt,
         "skipped:label_unavailable" <- deliveries[status <> "_label"],
         {:ok, %{labels: labels}} <- DocuSeal.settings(),
         label when is_binary(label) <- labels[status] do
      project = Signoffs.task_project(id)

      "Outcome label «#{cell(label, 255)}» was unavailable in project #{project}. " <>
        "Create it in Plane to enable labelling for future outcomes.\n\n"
    else
      _ -> ""
    end
  end

  defp signer_cell(signoff, requester) do
    if Requester.differs?(requester, signoff.signer_email) do
      cell(Requester.format({signoff.signer_name, signoff.signer_email}), 460) <>
        " (differs from the task's Solicitante)"
    else
      cell(signoff.signer_name || signoff.signer_email, 120)
    end
  end

  defp version(%{scope_version: version, document_version: version}), do: "v#{version}"
  defp version(%{scope_version: version, document_version: nil}), do: "v#{version}"

  defp version(%{scope_version: version, document_version: document}),
    do: "v#{version} (PDF v#{document})"

  defp signoff_status(%{status: "sent", submission_id: nil}), do: "Awaiting send confirmation"
  defp signoff_status(%{status: "sent"}), do: "Pending"
  defp signoff_status(%{status: "rejected"}), do: "Declined"
  defp signoff_status(%{status: "expired"}), do: "Expired"
  defp signoff_status(%{status: "cancelled"}), do: "Cancelled"

  defp freshness(signoff, hash) do
    case Signoffs.scope_freshness(signoff, hash) do
      :unsigned -> "–"
      :unknown -> "Unknown"
      :current -> "Current"
      :stale -> "Stale"
    end
  end

  defp pr_section({:ok, [], notes}), do: {"No pull request mentions it.", notes}

  defp pr_section({:ok, prs, notes}) do
    rows =
      Enum.map(prs, fn %{repo: repo, pr: pr, ci: ci, reviews: reviews} ->
        [
          "[#{repo}##{pr["number"]}](#{pr["html_url"]})",
          ForgejoRender.pr_state(pr),
          ci,
          cell(reviews, 120)
        ]
      end)

    commits =
      for %{repo: repo, pr: pr, commits: shas} <- prs,
          sha <- shas,
          do: "`#{String.slice(sha, 0, 10)}` (#{repo}##{pr["number"]})"

    commits_md =
      if commits == [],
        do: "",
        else: "\n\nCommits naming it: " <> Enum.join(Enum.uniq(commits), ", ")

    {table(["PR", "State", "CI", "Reviews"], rows) <> commits_md, notes}
  end

  defp pr_section({:error, line}) when is_binary(line), do: {"–", [line]}
  defp pr_section({:error, reason}), do: {"–", [problem(:forgejo, reason)]}

  defp release_section(scope, id, {:ok, releases}) do
    case Releases.shipping(id, releases) |> List.last() do
      nil ->
        {"Not in production yet (no successful release in the last 90 days names #{id}).", nil,
         []}

      first ->
        task = Enum.find(first["tasks"] || [], &(String.upcase(&1["id"] || "") == id)) || %{}

        how =
          if task["match"] == "matched", do: "matched from the changes", else: "named in a commit"

        {"🚀 Shipped in **#{first["repo"]} #{first["name"]}** on #{time(first["finishedAt"] || first["startedAt"], scope)}, #{how}. Health: #{ReleaseRender.health(first)}. Card: #{first["cardUrl"] || "–"}",
         ReleaseRender.issues(first), []}
    end
  end

  defp release_section(_scope, _id, {:error, reason}),
    do: {"Unknown.", nil, [problem(:releases, reason)]}
end
