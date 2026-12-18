defmodule Switchboard.Plane do
  @moduledoc """
  Read-only client for Plane's public API (v1.4; images need v1.5), with the caller's own API key.

  Notes from the real instance:

    * the API has no server-side assignee filter, so "my items" scans the projects the person is
      a member of, ordered by state group (backlog, unstarted, started, completed, cancelled)
      and stops at the first closed item: open items cost a page or two per project;
    * `expand=state` returns the state object (name, group);
    * the API key allows about 60 requests a minute, shared with anything else using it.

  Projects, states and `users/me` are cached per person for a few minutes.
  """

  alias Switchboard.{Cache, Upstreams}
  alias Switchboard.Plane.Budget

  @cache_ttl :timer.minutes(10)
  @read_ttl :timer.seconds(45)
  @item_ttl :timer.seconds(60)
  @open_groups ~w(backlog unstarted started)
  @item_fields "id,name,sequence_id,state,assignees,priority,target_date,start_date,updated_at,project,completed_at"

  def workspace, do: Upstreams.config(:plane)[:workspace]

  @doc "The browser URL of the configured workspace."
  def workspace_url, do: "#{Upstreams.base_url(:plane)}/#{workspace()}/"

  @doc "The browser URL of a work item."
  def browse_url(identifier), do: "#{workspace_url()}browse/#{identifier}/"

  # Every GET is cached per key for @read_ttl (one work item's reads for @item_ttl): people's
  # keys are shared with their other tools (about 60 requests a minute), so repeated my_work
  # calls and re-reads of a task must not burn the budget. Errors are not cached. Uncached
  # requests go through Plane.Budget (counted, paced for batch reads, refused while a 429 is in
  # force). A write drops the written task's cached reads.
  defp get(cred, path, params \\ [], ttl \\ @read_ttl)

  defp get(%{"token" => key} = cred, path, params, ttl) do
    kid = key_id(cred)

    Cache.fetch({:plane_get, kid, path, params}, ttl, fn ->
      with :ok <- Budget.admit(kid) do
        result =
          Upstreams.request(:plane,
            url: "/api/v1" <> path,
            params: params,
            headers: [{"x-api-key", key}]
          )

        Budget.record(kid, result)
        rejected(result, cred)

        case result do
          {:ok, %Req.Response{status: 206}} -> {:error, :partial}
          _ -> rate_limited(result, kid)
        end
      end
    end)
  end

  # A broker-made token Plane no longer accepts: ask the person to reconnect.
  defp rejected({:ok, %Req.Response{status: 401}}, cred),
    do: Switchboard.Connections.plane_rejected(cred)

  defp rejected(_result, _cred), do: :ok

  # A 429 says when to retry (Budget recorded it): {:rate_limited, seconds}.
  defp rate_limited({:ok, %Req.Response{status: 429}}, kid),
    do: {:error, {:rate_limited, Budget.retry_in(kid)}}

  defp rate_limited(result, _kid), do: Upstreams.body(result)

  defp write(%{"token" => key} = cred, method, path, body) do
    kid = key_id(cred)

    with :ok <- Budget.admit(kid) do
      result =
        Upstreams.request(:plane,
          method: method,
          url: "/api/v1" <> path,
          json: body,
          headers: [{"x-api-key", key}]
        )

      Budget.record(kid, result)
      rejected(result, cred)
      rate_limited(result, kid)
    end
  end

  @doc "Drops every cached read for a key."
  def forget(cred) do
    kid = key_id(cred)
    Cache.delete_match({:plane_get, kid, :_, :_})
    Cache.delete_match({:plane_my_items, :_, kid})
  end

  @doc """
  Drops a work item's cached reads after a write: the item (by identifier), its comments and
  links, its project's item lists and `my_items`. Other tasks stay cached.
  """
  def forget_item(cred, identifier, item \\ nil) do
    kid = key_id(cred)
    item_path = ws_path("/work-items/#{String.upcase(identifier)}/")
    item_id = item && item["id"]
    project = item && item["project"]

    for path <- Cache.keys({:plane_get, kid, :"$1", :_}),
        path == item_path or
          (is_binary(item_id) and String.contains?(path, "/work-items/#{item_id}/")) or
          (is_binary(project) and path == ws_path("/projects/#{project}/work-items/")),
        do: Cache.delete_match({:plane_get, kid, path, :_})

    Cache.delete_match({:plane_my_items, :_, kid})
    :ok
  end

  defp ws_path(rest), do: "/workspaces/#{workspace()}" <> rest

  @doc "The key's user (`id`, `display_name`, `email`...)."
  def me(cred, user_id) do
    Cache.fetch({:plane_me, user_id, key_id(cred)}, @cache_ttl, fn -> get(cred, "/users/me/") end)
  end

  @doc "Checks that the token can read the configured workspace using one small page."
  def workspace_access(cred) do
    case get(cred, ws_path("/projects/"), per_page: 1) do
      {:ok, %{"results" => results}} when is_list(results) -> :ok
      {:ok, _} -> {:error, :unexpected_response}
      {:error, reason} when reason in [:not_found, :forbidden] -> {:error, :wrong_workspace}
      {:error, _} = error -> error
    end
  end

  @doc "Projects the key can see (`id`, `identifier`, `name`, `is_member`)."
  def projects(cred, user_id) do
    Cache.fetch({:plane_projects, user_id, key_id(cred)}, @cache_ttl, fn ->
      with {:ok, %{"results" => results}} <- get(cred, ws_path("/projects/"), per_page: 100) do
        {:ok, Enum.map(results, &Map.take(&1, ~w(id identifier name is_member)))}
      end
    end)
  end

  # Different keys (after relinking) must not share cache entries.
  @doc false
  def key_id(%{"token" => key}), do: :crypto.hash(:sha256, key) |> binary_part(0, 8)

  @doc """
  Open work items assigned to the key's user in the projects they are a member of. Returns
  `{:ok, items, notes}`; `notes` lists projects that couldn't be read. Pass `refresh: true`
  to bypass the cached aggregate while reusing successful individual reads.
  """
  def my_items(cred, user_id, opts \\ []) do
    key = {:plane_my_items, user_id, key_id(cred)}
    if opts[:refresh], do: Cache.delete_match(key)

    Cache.fetch(key, @read_ttl, fn ->
      with {:ok, items, notes} <- fetch_my_items(cred, user_id), do: {:ok, {items, notes}}
    end)
    |> case do
      {:ok, {items, notes}} -> {:ok, items, notes}
      error -> error
    end
  end

  @doc "The `my_items/2` result if it is cached right now (`{:ok, items}`), without calling Plane."
  def cached_my_items(cred, user_id) do
    case Cache.peek({:plane_my_items, user_id, key_id(cred)}) do
      {:ok, {items, _notes}} -> {:ok, items}
      :error -> :error
    end
  end

  defp fetch_my_items(cred, user_id) do
    with {:ok, me} <- me(cred, user_id),
         {:ok, projects} <- projects(cred, user_id) do
      member = Enum.filter(projects, & &1["is_member"])

      results =
        member
        |> Task.async_stream(&open_items(cred, &1, me["id"]),
          timeout: 15_000,
          on_timeout: :kill_task,
          max_concurrency: 4
        )
        |> Enum.zip(member)

      items = for {{:ok, {:ok, items}}, _p} <- results, item <- items, do: item

      notes =
        for {result, p} <- results, not match?({:ok, {:ok, _}}, result) do
          reason =
            case result do
              {:ok, {:error, r}} -> r
              {:exit, :timeout} -> :timeout
              _ -> :crashed
            end

          "#{p["identifier"]}: " <> Upstreams.problem(:plane, reason)
        end

      {:ok, items, notes}
    end
  end

  defp open_items(cred, project, me_id, cursor \\ nil, pages \\ 0, acc \\ []) do
    params =
      [per_page: 100, order_by: "state__group", expand: "state", fields: @item_fields] ++
        if(cursor, do: [cursor: cursor], else: [])

    with {:ok, body} <- get(cred, ws_path("/projects/#{project["id"]}/work-items/"), params) do
      results = body["results"] || []
      {open, closed} = Enum.split_with(results, &(get_in(&1, ["state", "group"]) in @open_groups))

      mine =
        for item <- open,
            me_id in (item["assignees"] || []),
            do: Map.put(item, "identifier", "#{project["identifier"]}-#{item["sequence_id"]}")

      acc = acc ++ mine

      if closed == [] and body["next_page_results"] and pages < 4,
        do: open_items(cred, project, me_id, body["next_cursor"], pages + 1, acc),
        else: {:ok, acc}
    end
  end

  @doc """
  Work items in the person's member projects updated since `since`, that are assigned to them or
  that they created (Plane's API has no per-person activity feed). One page per project, newest
  first; returns `{:ok, items, notes}` like `my_items/2`.
  """
  def recent_items(cred, user_id, %DateTime{} = since) do
    with {:ok, me} <- me(cred, user_id),
         {:ok, projects} <- projects(cred, user_id) do
      member = Enum.filter(projects, & &1["is_member"])

      results =
        member
        |> Task.async_stream(&recent_in(cred, &1, me["id"], since),
          timeout: 15_000,
          on_timeout: :kill_task,
          max_concurrency: 4
        )
        |> Enum.zip(member)

      items = for {{:ok, {:ok, items}}, _p} <- results, item <- items, do: item

      notes =
        for {result, p} <- results, not match?({:ok, {:ok, _}}, result) do
          reason =
            case result do
              {:ok, {:error, r}} -> r
              {:exit, :timeout} -> :timeout
              _ -> :crashed
            end

          "#{p["identifier"]}: " <> Upstreams.problem(:plane, reason)
        end

      {:ok, Enum.sort_by(items, & &1["updated_at"], :desc), notes}
    end
  end

  defp recent_in(cred, project, me_id, since) do
    params = [
      per_page: 50,
      order_by: "-updated_at",
      expand: "state",
      fields: @item_fields <> ",created_by"
    ]

    with {:ok, body} <- get(cred, ws_path("/projects/#{project["id"]}/work-items/"), params) do
      items =
        for item <- body["results"] || [],
            updated_since?(item["updated_at"], since),
            me_id in (item["assignees"] || []) or item["created_by"] == me_id,
            do: Map.put(item, "identifier", "#{project["identifier"]}-#{item["sequence_id"]}")

      {:ok, items}
    end
  end

  defp updated_since?(at, since) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, since) != :lt
      _ -> false
    end
  end

  defp updated_since?(_at, _since), do: false

  @doc "A work item by its identifier (`PROJ-123`), with state, assignees and labels."
  def item(cred, identifier) do
    get(
      cred,
      ws_path("/work-items/#{identifier}/"),
      [expand: "state,assignees,labels"],
      @item_ttl
    )
  end

  @doc "Newest visible comment. Only a well-formed empty page means no comments."
  def latest_comment(cred, item) do
    path = ws_path("/projects/#{item["project"]}/work-items/#{item["id"]}/comments/")

    with {:ok, body} <- get(cred, path, [order_by: "-created_at", per_page: 1], @item_ttl) do
      case body do
        %{"results" => [], "total_results" => n} when is_integer(n) and n > 0 ->
          {:error, :partial}

        %{"results" => [], "next_page_results" => true} ->
          {:error, :partial}

        %{"results" => [], "total_count" => n} when is_integer(n) and n > 0 ->
          {:error, :partial}

        %{"results" => rows} ->
          newest(rows)

        rows ->
          newest(rows)
      end
    end
  end

  defp newest([]), do: {:ok, nil}

  defp newest([%{"created_at" => at} = comment | _]) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, _, _} -> {:ok, comment}
      _ -> {:error, :unexpected_response}
    end
  end

  defp newest(_), do: {:error, :unexpected_response}

  @doc "Read bounded activity history, newest first, for evidence of cycle entry."
  def activities(cred, item) do
    list_pages(cred, "/projects/#{item["project"]}/work-items/#{item["id"]}/activities/", 2,
      params: [order_by: "-created_at"],
      more: true
    )
  end

  @comment_pages 4

  @doc """
  A work item's comments. Plane pages them newest first, so this follows the cursor for up to
  #{@comment_pages} pages of 100 (`comment_limit/0`); past that the oldest are not read.
  """
  def comments(cred, item),
    do:
      list_pages(
        cred,
        "/projects/#{item["project"]}/work-items/#{item["id"]}/comments/",
        @comment_pages
      )

  @doc "The most comments `comments/2` reads for one work item."
  def comment_limit, do: @comment_pages * 100

  def links(cred, item),
    do: list(cred, "/projects/#{item["project"]}/work-items/#{item["id"]}/links/")

  defp list(cred, path) do
    with {:ok, body} <- get(cred, ws_path(path), [per_page: 50], @item_ttl) do
      {:ok, if(is_list(body), do: body, else: body["results"] || [])}
    end
  end

  # Follows Plane's cursor (`next_page_results`, `next_cursor`) for at most `pages` pages of 100.
  # Returns `{:ok, results}`, or `{:ok, results, :more}` with `more: true` when pages remained.
  defp list_pages(cred, path, pages, opts \\ [], cursor \\ nil, acc \\ []) do
    params =
      [per_page: 100] ++ (opts[:params] || []) ++ if(cursor, do: [cursor: cursor], else: [])

    with {:ok, body} <- get(cred, ws_path(path), params, opts[:ttl] || @item_ttl),
         {:ok, results} <- page_rows(body) do
      acc = acc ++ results

      next? = is_map(body) and body["next_page_results"] == true

      cond do
        next? and not is_binary(body["next_cursor"]) -> {:error, :partial}
        next? and pages > 1 -> list_pages(cred, path, pages - 1, opts, body["next_cursor"], acc)
        next? and opts[:more] -> {:ok, acc, :more}
        true -> {:ok, acc}
      end
    end
  end

  defp page_rows(%{"results" => rows}) when is_list(rows), do: page_rows(rows)

  defp page_rows(rows) when is_list(rows) do
    if Enum.all?(rows, &is_map/1), do: {:ok, rows}, else: {:error, :unexpected_response}
  end

  defp page_rows(_), do: {:error, :unexpected_response}

  ## Cycles (read-only)

  @doc "Current project cycle for membership lookups. Refuse ambiguous or incomplete lists."
  def current_cycle(cred, project_id) do
    case list_pages(cred, "/projects/#{project_id}/cycles/", 2,
           params: [cycle_view: "all"],
           ttl: @read_ttl,
           more: true
         ) do
      {:ok, rows} ->
        case Enum.filter(rows, &(&1["archived_at"] in [nil, ""] and cycle_status(&1) == :current)) do
          [cycle] -> {:ok, cycle}
          [] -> {:ok, nil}
          _ -> {:error, :ambiguous_cycle}
        end

      {:ok, _, :more} ->
        {:error, :partial}

      error ->
        error
    end
  end

  @cycle_item_pages 3

  @doc """
  A project's cycles (`GET .../projects/{id}/cycles/`, every view, up to 200), each with
  `name`, `start_date`, `end_date`, `description` and, when Plane sends them, the progress
  counts (`total_issues`, `completed_issues`, `started_issues`, `unstarted_issues`,
  `backlog_issues`, `cancelled_issues`). Status is derived from the dates (`cycle_status/2`).
  """
  def cycles(cred, project_id) do
    with {:ok, list} <-
           list_pages(cred, "/projects/#{project_id}/cycles/", 2,
             params: [cycle_view: "all"],
             ttl: @read_ttl
           ) do
      {:ok, Enum.reject(list, &(&1["archived_at"] not in [nil, ""]))}
    end
  end

  @doc """
  The work items in a cycle (`GET .../cycles/{id}/cycle-issues/`, state and labels expanded), up to
  #{@cycle_item_pages * 100}. Returns `{:ok, items}` or `{:ok, items, :more}` when there were more.
  """
  def cycle_items(cred, project_id, cycle_id) do
    list_pages(
      cred,
      "/projects/#{project_id}/cycles/#{cycle_id}/cycle-issues/",
      @cycle_item_pages,
      params: [expand: "state,labels", fields: @item_fields <> ",labels"],
      ttl: @read_ttl,
      more: true
    )
  end

  @doc "The most work items `cycle_items/3` reads."
  def cycle_item_limit, do: @cycle_item_pages * 100

  @doc """
  A cycle's status from its dates, as Plane shows it: `:draft` (no dates), `:upcoming`,
  `:current` (today between start and end, inclusive) or `:completed`.
  """
  def cycle_status(cycle, today \\ Date.utc_today()) do
    with {:ok, start} <- cycle_date(cycle["start_date"]),
         {:ok, finish} <- cycle_date(cycle["end_date"]) do
      cond do
        Date.compare(today, start) == :lt -> :upcoming
        Date.compare(today, finish) == :gt -> :completed
        true -> :current
      end
    else
      _ -> :draft
    end
  end

  defp cycle_date(value) when is_binary(value), do: Date.from_iso8601(String.slice(value, 0, 10))
  defp cycle_date(_), do: :error

  @doc """
  An uploaded asset (an image in a description or comment): `asset_url` (presigned, on the Plane
  host), `asset_name`, `asset_type`. Needs Plane 1.5+ (1.4 answers 500) and, from 1.5, membership
  of the asset's project (403 otherwise).
  """
  def asset(cred, asset_id), do: get(cred, ws_path("/assets/#{asset_id}/"))

  @image_cap 5_000_000

  @doc """
  Downloads an asset's presigned URL **without** the API key (the URL carries its own
  signature). Refuses URLs that aren't on the Plane host. Returns `{:ok, content_type, bytes}`
  or `{:error, reason}` (`:foreign_host`, `:too_large`, a status...). Capped at 5 MB.
  """
  def download(url) do
    if Switchboard.Plane.Images.plane_origin?(url) do
      case Upstreams.request(:plane,
             url: url,
             max_body: @image_cap,
             headers: [accept: "image/png, image/jpeg, image/gif, image/webp"]
           ) do
        {:ok, %Req.Response{status: 200, body: body} = resp} when is_binary(body) ->
          {:ok, resp |> Req.Response.get_header("content-type") |> List.first(), body}

        {:ok, %Req.Response{status: 200}} ->
          {:error, :not_an_image}

        other ->
          Upstreams.body(other)
      end
    else
      {:error, :foreign_host}
    end
  end

  def image_cap, do: @image_cap

  @doc "Search by title text or identifier across the workspace (`id`, `name`, `identifier`)."
  def search(cred, query, limit \\ 15) do
    with {:ok, %{"issues" => issues}} <-
           get(cred, ws_path("/work-items/search/"),
             search: query,
             limit: limit,
             workspace_search: "true"
           ) do
      {:ok,
       Enum.map(issues, fn i ->
         Map.put(i, "identifier", "#{i["project__identifier"]}-#{i["sequence_id"]}")
       end)}
    end
  end

  @doc "Workspace members as a map of id => display name, cached."
  def members(cred, user_id) do
    Cache.fetch({:plane_members, user_id, key_id(cred)}, @cache_ttl, fn ->
      with {:ok, body} <- get(cred, ws_path("/members/")) do
        list = if is_list(body), do: body, else: body["results"] || []
        {:ok, Map.new(list, &{&1["id"], &1["display_name"] || &1["email"]})}
      end
    end)
  end

  @doc "Workspace members as a list of `%{id, name, email}`, cached."
  def member_list(cred, user_id) do
    Cache.fetch({:plane_member_list, user_id, key_id(cred)}, @cache_ttl, fn ->
      with {:ok, body} <- get(cred, ws_path("/members/")) do
        list = if is_list(body), do: body, else: body["results"] || []

        {:ok,
         Enum.map(list, fn m ->
           %{"id" => m["id"], "name" => m["display_name"], "email" => m["email"]}
         end)}
      end
    end)
  end

  @doc "A project's labels (`id`, `name`), cached. Labels are only read, never created."
  def labels(cred, user_id, project_id) do
    Cache.fetch({:plane_labels, user_id, project_id, key_id(cred)}, @cache_ttl, fn ->
      with {:ok, body} <- get(cred, ws_path("/projects/#{project_id}/labels/"), per_page: 100) do
        list = if is_list(body), do: body, else: body["results"] || []
        {:ok, Enum.map(list, &Map.take(&1, ~w(id name)))}
      end
    end)
  end

  @doc "A project's states (`name`, `group`), cached."
  def states(cred, user_id, project_id) do
    Cache.fetch({:plane_states, user_id, project_id, key_id(cred)}, @cache_ttl, fn ->
      with {:ok, body} <- get(cred, ws_path("/projects/#{project_id}/states/"), per_page: 100) do
        {:ok, Enum.map(body["results"] || [], &Map.take(&1, ~w(id name group)))}
      end
    end)
  end

  ## Writes (the person's own key only)

  @doc "Adds an escaped plain-text comment and optional, validated HTTP links to a work item."
  def comment(cred, item, text, links \\ []) do
    html =
      text
      |> String.split(~r/\n{2,}/)
      |> Enum.map_join("", fn para ->
        escaped = para |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
        "<p>" <> String.replace(escaped, "\n", "<br>") <> "</p>"
      end)

    link_html =
      Enum.map_join(links, fn {label, url} ->
        attrs = Phoenix.HTML.attributes_escape(href: url) |> Phoenix.HTML.safe_to_string()
        label = label |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
        "<p><a#{attrs}>#{label}</a></p>"
      end)

    cred
    |> write(:post, ws_path("/projects/#{item["project"]}/work-items/#{item["id"]}/comments/"), %{
      "comment_html" => html <> link_html
    })
    |> tap(fn _ -> forget_item(cred, identifier(item), item) end)
  end

  @doc """
  Creates a work item (`POST .../projects/{id}/work-items/`). `attrs` carries `"name"`,
  `"description_html"` and optionally `"priority"`, `"state"` (id), `"assignees"` and `"labels"`
  (ids). Drops the project's cached item lists and `my_items`. Returns the created item
  (`id`, `sequence_id`).
  """
  def create_item(cred, project_id, attrs) do
    cred
    |> write(:post, ws_path("/projects/#{project_id}/work-items/"), attrs)
    |> tap(fn _ -> forget_item(cred, "", %{"project" => project_id}) end)
  end

  @doc "Moves a work item to another state (by state id)."
  def set_state(cred, item, state_id) do
    cred
    |> write(:patch, ws_path("/projects/#{item["project"]}/work-items/#{item["id"]}/"), %{
      "state" => state_id
    })
    |> tap(fn _ -> forget_item(cred, identifier(item), item) end)
  end

  @doc """
  Partially updates a work item (`PATCH .../projects/{id}/work-items/{id}/`) with only the keys
  in `attrs` (`name`, `description_html`, `priority`, `state`, `assignees`, `labels`,
  `start_date`, `target_date`; ids for state, assignees and labels). Drops the item's cached reads.
  """
  def update_item(cred, item, attrs) when map_size(attrs) > 0 do
    cred
    |> write(:patch, ws_path("/projects/#{item["project"]}/work-items/#{item["id"]}/"), attrs)
    |> tap(fn _ -> forget_item(cred, identifier(item), item) end)
  end

  @doc "Replaces the named outcome labels while preserving the item's other Plane labels."
  def set_outcome_label(cred, item, name, outcome_names) do
    with {:ok, %{"results" => labels}} when is_list(labels) <-
           get(cred, ws_path("/projects/#{item["project"]}/labels/"), per_page: 100),
         {:label, %{"id" => label_id}} when is_binary(label_id) <-
           {:label, Enum.find(labels, &(&1["name"] == name))},
         existing when is_list(existing) <- item["labels"],
         {:ok, existing_ids} <- label_ids(existing) do
      other_ids = for label <- labels, label["name"] in outcome_names, do: label["id"]
      desired = Enum.uniq((existing_ids -- other_ids) ++ [label_id])

      if Enum.sort(desired) == Enum.sort(existing_ids) do
        {:ok, :unchanged}
      else
        cred
        |> write(:patch, ws_path("/projects/#{item["project"]}/work-items/#{item["id"]}/"), %{
          "labels" => desired
        })
        |> tap(fn _ -> forget_item(cred, identifier(item), item) end)
      end
    else
      {:label, nil} -> {:skip, :label_unavailable}
      {:error, _} = error -> error
      _ -> {:skip, :labels_unavailable}
    end
  end

  defp label_ids(labels) do
    ids =
      Enum.map(labels, fn
        %{"id" => id} -> id
        id -> id
      end)

    if Enum.all?(ids, &is_binary/1), do: {:ok, ids}, else: {:skip, :label_unavailable}
  end

  # fresh_item/2 stores the identifier it was asked for.
  defp identifier(item), do: item["_identifier"] || ""

  @doc "Reads a work item bypassing the cache (before a write)."
  def fresh_item(cred, identifier) do
    forget_item(cred, identifier)

    with {:ok, item} <- item(cred, identifier),
         do: {:ok, Map.put(item, "_identifier", String.upcase(identifier))}
  end

  @doc "Whether a string looks like a work item identifier (`PROJ-123`)."
  def identifier?(s) when is_binary(s), do: s =~ ~r/^[A-Za-z][A-Za-z0-9]{0,11}-\d{1,7}$/
  def identifier?(_), do: false

  @priority_order %{"urgent" => 0, "high" => 1, "medium" => 2, "low" => 3, "none" => 4}

  @doc "Sorts items: overdue and due soonest first, then by priority."
  def sort_items(items, today \\ Date.utc_today()) do
    Enum.sort_by(items, fn i ->
      due =
        case i["target_date"] && Date.from_iso8601(String.slice(i["target_date"], 0, 10)) do
          {:ok, d} -> Date.diff(d, today)
          _ -> 100_000
        end

      {due, Map.get(@priority_order, i["priority"], 5)}
    end)
  end
end
