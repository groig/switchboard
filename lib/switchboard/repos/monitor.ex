defmodule Switchboard.Repos.Monitor do
  @moduledoc "Caller-authorized PR pages shared by the repository monitoring tools."
  alias Switchboard.Repos
  alias Switchboard.Repos.{Ref, Review}
  alias Switchboard.Tools.ReadResult

  def run(scope, args, read) do
    with {:ok, ref} <- Repos.resolve(args["repo"]),
         true <-
           (ref.owner not in [".", ".."] and ref.name not in [".", ".."]) ||
             {:error, Repos.usage()} do
      Switchboard.Tools.note_upstream(ref.host)

      case Repos.read(scope, ref, read) do
        {:ok, {data, issues, meta}, canonical} ->
          ReadResult.result(
            canonical.host,
            Map.put(data, :repo, Ref.full(canonical)),
            issues,
            meta
          )

        {:error, reason, _canonical} when is_binary(reason) ->
          {:error, reason}

        {:error, :not_found, canonical} ->
          {:error, Repos.missing(scope, canonical, "Resource not found or inaccessible.")}

        {:error, reason, canonical} ->
          {:error,
           Repos.problem(canonical, reason) <>
             "\n" <> Jason.encode!(ReadResult.issue(:request, reason))}
      end
    end
  end

  def pagination,
    do: %{
      "page" => %{
        "type" => "integer",
        "description" => "Page starting at 1. Keep limit constant."
      },
      "limit" => %{"type" => "integer", "description" => "Rows per page (1–20, default 10)."}
    }

  def page(args) do
    page = Map.get(args, "page", 1)
    limit = Map.get(args, "limit", 10)

    if page in 1..1_000_000 and limit in 1..20,
      do: {:ok, {page, limit}},
      else: {:error, "Use page 1–1000000 and limit 1–20."}
  end

  def params(:forgejo, {page, limit}), do: [page: page, limit: limit]
  def params(:github, {page, limit}), do: [page: page, per_page: limit]

  def list(scope, ref, path, {page, limit} = position, extra \\ []) do
    with {:ok, {rows, more}} <-
           Review.get(scope, ref, path, params(ref.host, position) ++ extra, :list),
         true <- length(rows) <= limit and Enum.all?(rows, &is_map/1) do
      {:ok, rows, if(more or length(rows) == limit, do: page + 1)}
    else
      false -> {:error, :unexpected_response}
      error -> error
    end
  end

  def pull(pr) do
    head = branch(pr["head"])
    base = branch(pr["base"])
    body = pr["body"]

    merged =
      cond do
        is_binary(pr["merged_at"]) -> true
        is_boolean(pr["merged"]) -> pr["merged"]
        Map.has_key?(pr, "merged_at") -> false
        true -> nil
      end

    %{
      id: pr["id"],
      number: pr["number"],
      link: pr["html_url"],
      title: pr["title"],
      description: ReadResult.short(body, 500),
      author: login(pr["user"]),
      assignees: logins(pr["assignees"]),
      requested_reviewers: logins(pr["requested_reviewers"]),
      requested_teams: teams(pr["requested_teams"] || pr["requested_reviewers_teams"]),
      created_at: pr["created_at"],
      updated_at: pr["updated_at"],
      closed_at: pr["closed_at"],
      merged_at: pr["merged_at"],
      merged: merged,
      merge_commit_sha: pr["merge_commit_sha"],
      draft: pr["draft"],
      state: pr["state"],
      head: head,
      base: base,
      linked_items: references([pr["title"], body, head.ref])
    }
  end

  defp branch(side) when is_map(side) do
    %{ref: side["ref"], sha: side["sha"], repo: get_in(side, ["repo", "full_name"])}
  end

  defp branch(_), do: %{ref: nil, sha: nil, repo: nil}

  defp references(fields) do
    text = fields |> Enum.filter(&is_binary/1) |> Enum.join("\n")

    Regex.scan(~r/\b[A-Za-z][A-Za-z0-9]{0,11}-\d{1,7}\b/, text)
    |> Enum.map(fn [id] -> String.upcase(id) end)
    |> Enum.uniq()
  end

  def login(%{} = user), do: user["login"] || user["username"]
  def login(_), do: nil
  defp logins(users) when is_list(users), do: Enum.map(users, &login/1)
  defp logins(_), do: nil
  defp teams(teams) when is_list(teams), do: Enum.map(teams, &(&1["slug"] || &1["name"]))
  defp teams(_), do: nil

  def missing(pr) do
    values =
      Map.take(
        pr,
        ~w(id link title author state created_at updated_at draft merged assignees requested_reviewers)a
      )
      |> Map.merge(%{
        head_sha: pr.head.sha,
        base_sha: pr.base.sha,
        head_ref: pr.head.ref,
        base_ref: pr.base.ref
      })

    for {field, nil} <- values, do: %{field: field, number: pr.number, reason: :unknown}
  end
end
