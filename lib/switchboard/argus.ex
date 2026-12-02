defmodule Switchboard.Argus do
  @moduledoc """
  Client for Argus's agent API (Markdown), with the caller's own `argus_` token. It reads, and
  resolves or ignores issues (one, or many with `resolve_matching/4`).

  Issue text is trimmed (`trim_issue/2`, the same way the release bot trims it for triage): the User,
  Request, SDK, Contexts, Extra and Query Breadcrumbs sections, local variables and URL query
  strings are dropped, and the length is capped.
  """

  alias Switchboard.Upstreams

  defp get(credential, path, params \\ []) do
    Upstreams.request_as(:argus, credential,
      url: "/api/v1" <> path,
      params: params,
      headers: [accept: "text/markdown"]
    )
    |> Upstreams.body()
  end

  def base_url, do: Upstreams.base_url(:argus)

  @doc "Who the token belongs to: `%{\"email\", \"name\", \"role\", \"teams\"}`."
  def me(cred) do
    with {:ok, text} <- get(cred, "/me") do
      fields =
        for line <- String.split(text, "\n"),
            [_, k, v] <- [Regex.run(~r/^(Email|Name|Role|Teams):\s*(.*)$/, String.trim(line))],
            into: %{},
            do: {String.downcase(k), String.trim(v)}

      teams =
        case fields["teams"] do
          nil -> []
          "none" -> []
          t -> t |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
        end

      {:ok, Map.put(fields, "teams", teams)}
    end
  end

  @doc "Projects the token can see: `[%{name, slug, team, unresolved}]`."
  def projects(cred) do
    with {:ok, text} <- get(cred, "/projects") do
      {:ok,
       for row <- table_rows(text), length(row) >= 4 do
         [name, slug, team, unresolved | _] = row

         %{
           "name" => name,
           "slug" => String.trim(slug, "`"),
           "team" => team,
           "unresolved" => parse_int(unresolved)
         }
       end}
    end
  end

  @doc """
  Issues of a project as parsed rows: `[%{id, title, level, status, events, last_seen,
  culprit, url}]`. `params`: `status`, `level`, `q`, `page`, `per_page`.
  """
  def issues(cred, slug, params \\ []) do
    with {:ok, text} <- get(cred, "/projects/#{URI.encode(slug)}/issues", params) do
      rows =
        for row <- table_rows(text), length(row) >= 8 do
          [id, title, level, status, events, last_seen, culprit, url | _] = row

          %{
            "id" => id,
            "title" => title,
            "level" => level,
            "status" => status,
            "events" => parse_int(events),
            "last_seen" => last_seen,
            "culprit" => culprit,
            "url" => link_target(url)
          }
        end

      {:ok, rows, text}
    end
  end

  @doc "One issue's full text (latest occurrence), trimmed."
  def issue(cred, slug, id, frames \\ "in_app") do
    with {:ok, text} <-
           get(cred, "/projects/#{URI.encode(slug)}/issues/#{URI.encode(id)}", frames: frames) do
      {:ok, trim_issue(text)}
    end
  end

  @doc "Resolves (`:resolve`) or ignores (`:ignore`) an issue. Returns Argus's Markdown answer."
  def change_status(credential, slug, id, action) when action in [:resolve, :ignore] do
    Upstreams.request_as(:argus, credential,
      method: :post,
      url: "/api/v1/projects/#{URI.encode(slug)}/issues/#{URI.encode(id)}/#{action}",
      headers: [accept: "text/markdown"]
    )
    |> Upstreams.body()
  end

  @doc """
  Resolves a project's unresolved issues in bulk (`POST /api/v1/projects/:slug/issues/resolve`).

  `selection`: `"last_seen_before"` (ISO 8601 date or datetime) and/or `"ids"`. With `dry_run?`
  Argus only reports what would change. Returns `{:ok, %{dry_run, matched, resolved, remaining,
  skipped_ids, issues: [%{id, title, last_seen}], text}}`, or `{:error, reason}` where reason is
  `{:bad_request, message}` (Argus refused the selection), `:not_found` (no such project, or
  not visible), `:unsupported` (this Argus has no bulk endpoint) or an `Upstreams.body/1` reason.
  """
  def resolve_matching(credential, slug, selection, dry_run?) do
    body =
      selection
      |> Map.take(["last_seen_before", "ids"])
      |> Map.put("dry_run", dry_run?)

    Upstreams.request_as(:argus, credential,
      method: :post,
      url: "/api/v1/projects/#{URI.encode(slug)}/issues/resolve",
      json: body,
      headers: [accept: "text/markdown"]
    )
    |> case do
      {:ok, %Req.Response{status: status, body: text}} when status in 200..299 ->
        {:ok, parse_bulk_resolve(to_string(text))}

      {:ok, %Req.Response{status: 400, body: text}} ->
        message =
          text |> to_string() |> String.replace(~r/\A#[^\n]*\n+/, "") |> String.trim()

        {:error, {:bad_request, message}}

      # A project Argus can't show answers "Project not found."; an Argus without the route
      # answers its generic 404.
      {:ok, %Req.Response{status: 404, body: text}} ->
        if to_string(text) =~ "Project not found",
          do: {:error, :not_found},
          else: {:error, :unsupported}

      response ->
        Upstreams.body(response)
    end
  end

  defp parse_bulk_resolve(text) do
    field = fn key ->
      case Regex.run(~r/^#{key}:\s*(.*)$/m, text) do
        [_, value] -> String.trim(value)
        _ -> nil
      end
    end

    skipped =
      case field.("Skipped ids") do
        nil -> []
        "none" -> []
        ids -> ids |> String.split(",") |> Enum.map(&String.trim/1)
      end

    %{
      "dry_run" => field.("Dry run") == "yes",
      "matched" => parse_int(field.("Matched")),
      "resolved" => parse_int(field.("Resolved")),
      "remaining" => parse_int(field.("Remaining")),
      "skipped_ids" => skipped,
      "issues" =>
        for row <- table_rows(text), length(row) >= 3 do
          [id, title, last_seen | _] = row
          %{"id" => id, "title" => title, "last_seen" => last_seen}
        end,
      "text" => text
    }
  end

  # Markdown table rows after the header and separator; cells trimmed.
  defp table_rows(text) do
    text
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "|"))
    |> Enum.drop(2)
    |> Enum.map(fn line ->
      line
      |> String.trim()
      |> String.trim_leading("|")
      |> String.trim_trailing("|")
      |> String.split(~r/(?<!\\)\|/)
      |> Enum.map(&String.trim/1)
    end)
  end

  defp link_target(cell) do
    case Regex.run(~r/\((https?:\/\/[^)\s]+)\)/, cell) do
      [_, url] -> url
      _ -> String.trim(cell)
    end
  end

  defp parse_int(s) do
    case Integer.parse(String.replace(to_string(s), ~r/[^\d]/, "")) do
      {n, _} -> n
      :error -> 0
    end
  end

  @dropped ~w(User Request SDK Contexts Extra) ++ ["Query Breadcrumbs"]
  @sections ["Argus Issue", "Selected Event", "Exceptions", "Tags" | @dropped]

  @doc "Trims issue text for agents (default cap 15 000 characters)."
  def trim_issue(text, max \\ 15_000) do
    {lines, _} =
      text
      |> String.split("\n")
      |> Enum.reduce({[], %{drop: false, vars: false, prev_blank: true}}, fn line, {out, st} ->
        trimmed = String.trim(line)
        drop = if st.prev_blank and trimmed in @sections, do: trimmed in @dropped, else: st.drop
        st = %{st | drop: drop, prev_blank: trimmed == ""}

        cond do
          drop -> {out, st}
          trimmed == "Local variables:" -> {out, %{st | vars: true}}
          st.vars and line =~ ~r/^\s/ -> {out, st}
          true -> {[strip_query(line) | out], %{st | vars: false}}
        end
      end)

    s =
      lines
      |> Enum.reverse()
      |> Enum.join("\n")
      |> String.replace(~r/\n{3,}/, "\n\n")
      |> String.trim()

    if String.length(s) > max, do: String.slice(s, 0, max) <> "\n… (truncated)", else: s
  end

  defp strip_query(line), do: String.replace(line, ~r/(https?:\/\/[^\s?#]+)[?#]\S*/, "\\1?…")
end
