defmodule Switchboard.Tools.ErrorResolve do
  @moduledoc """
  Marks Argus issues as resolved, as the person: one issue by `id`, or many with `before` and/or
  `ids`. A bulk call is a dry run unless `confirm` is true, so the agent shows the user what will
  change before anything does.
  """
  use Switchboard.Tools.Support

  alias Switchboard.Argus
  alias Switchboard.Tools.ArgusStatus

  @max_ids 500

  @impl true
  def name, do: "error_resolve"
  @impl true
  def title, do: "Resolve Argus errors"
  @impl true
  def description,
    do:
      "Marks Argus issues as resolved, as you. A resolved issue reopens automatically if the " <>
        "error happens again, so resolve only after the fix is deployed, or for stale errors " <>
        "that stopped firing. One issue: `project` + `id`; before calling, show the user the " <>
        "issue (project, id, title) and get their explicit OK (confirm first). Many issues: " <>
        "`project` + `before` (date or datetime, at least a day ago: resolves unresolved issues " <>
        "last seen before it, e.g. today minus 14 days for errors silent for two weeks) and/or " <>
        "`ids`. A bulk call without `confirm` is a dry run that changes nothing and returns the " <>
        "count and a sample: show them to the user, and only after their explicit OK call again " <>
        "with the same arguments plus `confirm: true`. Ignored issues are never touched."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "project" => %{"type" => "string", "description" => "Project slug."},
        "id" => %{"type" => "string", "description" => "One issue id (single mode)."},
        "before" => %{
          "type" => "string",
          "description" =>
            "Bulk: resolve unresolved issues whose last event is older than this ISO 8601 " <>
              "date or datetime (UTC), e.g. 2026-11-18. Must be at least a day ago."
        },
        "ids" => %{
          "type" => "array",
          "items" => %{"type" => ["string", "integer"]},
          "description" =>
            "Bulk: issue ids to resolve (max #{@max_ids}). With `before`, an issue must match both."
        },
        "confirm" => %{
          "type" => "boolean",
          "description" =>
            "Bulk only: true resolves for real, after the user approved the dry run's result. " <>
              "Default false: dry run."
        }
      },
      "required" => ["project"]
    }
  end

  @impl true
  def annotations, do: %{read_only: false, destructive: false, idempotent: true, open_world: true}
  @impl true
  def connections, do: [:argus]

  @impl true
  def aliases,
    do: %{
      "issue" => "id",
      "issue_id" => "id",
      "project_slug" => "project",
      "last_seen_before" => "before",
      "issue_ids" => "ids"
    }

  @impl true
  def example do
    %{
      args: %{"project" => "demo-api", "id" => "7"},
      output: "Argus demo-api #7 is now **resolved** (as you)."
    }
  end

  @impl true
  def call(scope, %{"project" => project} = args) do
    bulk? = Map.has_key?(args, "before") or Map.has_key?(args, "ids")

    cond do
      bulk? and Map.has_key?(args, "id") ->
        {:error, "Pass either `id` (one issue) or `before`/`ids` (many), not both."}

      bulk? ->
        bulk(scope, String.trim(project), args)

      Map.has_key?(args, "confirm") ->
        {:error, "`confirm` is only for bulk calls (`before`/`ids`)."}

      Map.has_key?(args, "id") ->
        ArgusStatus.run(scope, args, :resolve)

      true ->
        {:error,
         "Pass `id` to resolve one issue, or `before` and/or `ids` to resolve many. " <>
           ~s(Example: {"project": "demo-api", "before": "2026-11-18"})}
    end
  end

  defp bulk(scope, project, args) do
    confirm? = Map.get(args, "confirm", false)

    with true <- project =~ ~r/^[\w.\-]{1,100}$/ || {:error, "project looks wrong"},
         {:ok, selection} <- selection(args),
         {:ok, cred} <- cred(scope, :argus) do
      case Argus.resolve_matching(cred, project, selection, not confirm?) do
        {:ok, result} ->
          {:ok, render(project, result, confirm?)}

        {:error, {:bad_request, message}} ->
          {:error, "Argus refused the selection, nothing was resolved: #{message}"}

        {:error, :not_found} ->
          {:error, "Argus has no project #{project}, or you can't see it."}

        {:error, :unsupported} ->
          {:error,
           "This Argus doesn't support resolving in bulk yet (no bulk resolve endpoint); " <>
             "nothing was resolved. Resolve issues one at a time with `id`, or update Argus."}

        {:error, reason} ->
          {:error, problem(:argus, reason)}
      end
    end
  end

  defp selection(args) do
    with {:ok, before} <- parse_before(Map.get(args, "before")),
         {:ok, ids} <- parse_ids(Map.get(args, "ids")) do
      {:ok,
       %{"last_seen_before" => before, "ids" => ids}
       |> Map.reject(fn {_key, value} -> is_nil(value) end)}
    end
  end

  defp parse_before(nil), do: {:ok, nil}

  defp parse_before(value) do
    value = String.trim(value)

    valid? =
      match?({:ok, _, _}, DateTime.from_iso8601(value)) or
        match?({:ok, _}, NaiveDateTime.from_iso8601(value)) or
        match?({:ok, _}, Date.from_iso8601(value))

    if valid?,
      do: {:ok, value},
      else:
        {:error,
         "`before` must be an ISO 8601 date or datetime, e.g. 2026-11-18 or 2026-11-18T00:00:00Z."}
  end

  defp parse_ids(nil), do: {:ok, nil}
  defp parse_ids([]), do: {:error, "`ids` is empty."}

  defp parse_ids(ids) when length(ids) > @max_ids,
    do: {:error, "`ids` takes at most #{@max_ids} ids per call."}

  defp parse_ids(ids) do
    ids = Enum.map(ids, &(&1 |> to_string() |> String.trim()))

    if Enum.all?(ids, &(&1 =~ ~r/^[1-9]\d{0,17}$/)),
      do: {:ok, Enum.map(ids, &String.to_integer/1)},
      else: {:error, "`ids` must be issue ids (positive integers)."}
  end

  defp render(project, result, confirmed?) do
    %{"matched" => matched, "remaining" => remaining} = result

    more =
      if remaining > 0,
        do: " #{remaining} more match over Argus's per-call cap.",
        else: ""

    skipped =
      case result["skipped_ids"] do
        [] ->
          ""

        ids ->
          " Skipped ids (not unresolved in this project, or not matching `before`): " <>
            Enum.join(ids, ", ") <> "."
      end

    {headline, next} =
      cond do
        not confirmed? and matched == 0 ->
          {"**Dry run: nothing to resolve.** No unresolved issues in Argus #{project} match.", ""}

        not confirmed? ->
          {"**Dry run, nothing was resolved.** #{matched} unresolved issues in Argus #{project} " <>
             "would be resolved.",
           "Show the user this count and sample and get their explicit OK; then call " <>
             "error_resolve again with the same arguments plus `confirm: true`."}

        true ->
          {"Argus #{project}: **#{result["resolved"]} issues resolved** (as you). They reopen " <>
             "automatically if they happen again.",
           if(remaining > 0,
             do:
               "To resolve the rest, run the dry run again, show the user, and confirm after " <>
                 "their OK.",
             else: ""
           )}
      end

    [
      headline <> more <> skipped,
      next,
      untrusted(String.trim(result["text"]), "argus", project: project)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end
end
