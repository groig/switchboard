defmodule Switchboard.Tools.PlaneUpdateItem do
  @moduledoc """
  Edits an existing Plane work item as the person: only the fields passed change (one PATCH with
  the changed keys). Names that don't resolve are errors and nothing is written.
  """
  use Switchboard.Tools.Support

  import Switchboard.Tools.PlaneNames

  alias Switchboard.Plane
  alias Switchboard.Plane.Html
  alias Switchboard.Tools.PlaneSetState

  @max_title 255
  @max_description 20_000
  @priorities ~w(urgent high medium low none)
  @fields ~w(title description priority state assignees add_assignees remove_assignees labels
             add_labels remove_labels start_date target_date)

  @impl true
  def name, do: "plane_update_item"
  @impl true
  def title, do: "Edit a Plane item"
  @impl true
  def description,
    do:
      "Edits an existing Plane work item as you, with your own Plane key. Only the fields you " <>
        "pass change; pass at least one. `description` is Markdown and replaces the whole " <>
        "description (read the item first if you mean to extend it). `state` is matched like " <>
        "`plane_set_state`. `assignees` (usernames or emails) and `labels` replace the whole " <>
        "list; `add_assignees`/`remove_assignees` and `add_labels`/`remove_labels` change it " <>
        "without reading the item first. Labels must already exist (never created). " <>
        "`start_date`/`target_date` take YYYY-MM-DD, or null to clear. A name that doesn't " <>
        "resolve is an error listing the valid choices, and then nothing is written. This " <>
        "writes to Plane: before calling it, show the user the item and the exact changes and " <>
        "get their explicit OK (confirm first). Returns what changed (old → new) and the link."

  @impl true
  def input_schema do
    list = fn desc ->
      %{"type" => "array", "items" => %{"type" => "string"}, "description" => desc}
    end

    date = fn desc -> %{"type" => ["string", "null"], "description" => desc} end

    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "Work item identifier, e.g. PROJ-123."},
        "title" => %{
          "type" => "string",
          "description" => "New title, up to #{@max_title} characters."
        },
        "description" => %{
          "type" => "string",
          "description" => "Markdown; replaces the whole description (\"\" clears it)."
        },
        "priority" => %{"type" => "string", "enum" => @priorities},
        "state" => %{"type" => "string", "description" => "A state name of the item's project."},
        "assignees" =>
          list.("Replace all assignees: workspace members by username or email ([] clears)."),
        "add_assignees" => list.("Members to add, keeping the others."),
        "remove_assignees" => list.("Members to remove, keeping the others."),
        "labels" => list.("Replace all labels: existing label names of the project ([] clears)."),
        "add_labels" => list.("Existing labels to add, keeping the others."),
        "remove_labels" => list.("Labels to remove, keeping the others."),
        "start_date" => date.("YYYY-MM-DD, or null to clear."),
        "target_date" => date.("Due date, YYYY-MM-DD, or null to clear.")
      },
      "required" => ["id"]
    }
  end

  @impl true
  def annotations, do: %{read_only: false, destructive: false, idempotent: true, open_world: true}
  @impl true
  def connections, do: [:plane]

  @impl true
  def aliases,
    do:
      Switchboard.Tools.Support.task_aliases("id")
      |> Map.merge(%{
        "status" => "state",
        "name" => "title",
        "assignee" => "assignees",
        "due_date" => "target_date"
      })

  @impl true
  def example do
    %{
      args: %{
        "id" => "DEMO-12",
        "title" => "Export invoices as CSV and PDF",
        "priority" => "urgent",
        "add_assignees" => ["bob"],
        "remove_labels" => ["needs-spec"]
      },
      output:
        "Updated **DEMO-12** as you:\n" <>
          "- title: Export invoices as CSV → **Export invoices as CSV and PDF**\n" <>
          "- priority: high → **urgent**\n- assignees: added bob\n- labels: removed needs-spec\n" <>
          "https://projects.example.com/demo/browse/DEMO-12/"
    }
  end

  @impl true
  def call(scope, %{"id" => id} = args) do
    id = id |> String.trim() |> String.upcase()

    with true <- Plane.identifier?(id) || {:error, "id must look like PROJECT-123"},
         {:ok, wanted} <- parse(args),
         {:ok, cred} <- cred(scope, :plane),
         {:ok, item} <- Plane.fresh_item(cred, id) |> lift(id),
         proj = %{"id" => item["project"], "identifier" => id |> String.split("-") |> hd()},
         {:ok, state} <- resolve_state(cred, scope, item, wanted[:state]),
         {:ok, assignees} <- resolve_list(:assignees, cred, scope, proj, wanted),
         {:ok, labels} <- resolve_list(:labels, cred, scope, proj, wanted),
         {:ok, attrs, lines} <- changes(item, wanted, state, assignees, labels),
         :ok <- check_dates(item, attrs) do
      cond do
        attrs == %{} ->
          {:ok, "#{id} (#{cell(item["name"], 100)}) already looks like that; nothing changed."}

        true ->
          case Plane.update_item(cred, item, attrs) do
            {:ok, _} ->
              {:ok,
               "Updated **#{id}**#{named(item, attrs)} as you:\n" <>
                 Enum.map_join(lines, "\n", &("- " <> &1)) <> "\n" <> Plane.browse_url(id)}

            {:error, reason} ->
              {:error, problem(:plane, reason)}
          end
      end
    end
  end

  # The title in the heading, unless the title line already shows it.
  defp named(item, attrs),
    do: if(Map.has_key?(attrs, "name"), do: "", else: " (#{cell(item["name"], 100)})")

  ## Arguments (checked before anything is read from Plane)

  defp parse(args) do
    with true <-
           Enum.any?(@fields, &Map.has_key?(args, &1)) ||
             {:error, "Nothing to change: pass at least one of #{Enum.join(@fields, ", ")}."},
         {:ok, acc} <- parse_title(args, %{}),
         {:ok, acc} <- parse_description(args, acc),
         {:ok, acc} <- parse_priority(args, acc),
         {:ok, acc} <- parse_state(args, acc),
         {:ok, acc} <- parse_list(:assignees, args, acc),
         {:ok, acc} <- parse_list(:labels, args, acc),
         {:ok, acc} <- parse_date("start_date", args, acc) do
      parse_date("target_date", args, acc)
    end
  end

  defp parse_title(%{"title" => title}, acc) do
    title = String.trim(title)

    cond do
      title == "" ->
        {:error, "title must not be empty"}

      String.length(title) > @max_title ->
        {:error, "title is longer than #{@max_title} characters"}

      true ->
        {:ok, Map.put(acc, :title, title)}
    end
  end

  defp parse_title(_, acc), do: {:ok, acc}

  defp parse_description(%{"description" => text}, acc) do
    text = String.trim(text)

    if String.length(text) > @max_description,
      do: {:error, "description is longer than #{@max_description} characters"},
      else: {:ok, Map.put(acc, :description, text)}
  end

  defp parse_description(_, acc), do: {:ok, acc}

  defp parse_priority(%{"priority" => p}, acc) do
    p = p |> String.trim() |> String.downcase()

    if p in @priorities,
      do: {:ok, Map.put(acc, :priority, p)},
      else: {:error, "priority must be one of: #{Enum.join(@priorities, ", ")}"}
  end

  defp parse_priority(_, acc), do: {:ok, acc}

  defp parse_state(%{"state" => s}, acc) do
    if String.trim(s) == "",
      do: {:error, "state must not be empty"},
      else: {:ok, Map.put(acc, :state, s)}
  end

  defp parse_state(_, acc), do: {:ok, acc}

  # `field` replaces the list; `add_field`/`remove_field` edit it. Not both kinds at once.
  defp parse_list(field, args, acc) do
    key = Atom.to_string(field)
    add_key = "add_" <> key
    remove_key = "remove_" <> key

    with {:ok, set} <- maybe_names(args, key),
         {:ok, add} <- maybe_names(args, add_key),
         {:ok, remove} <- maybe_names(args, remove_key) do
      cond do
        set && (add || remove) ->
          {:error,
           "Pass either #{key} (replaces the whole list) or #{add_key}/#{remove_key}, not both."}

        set ->
          {:ok, Map.put(acc, field, {:set, set})}

        add || remove ->
          {:ok, Map.put(acc, field, {:edit, add || [], remove || []})}

        true ->
          {:ok, acc}
      end
    end
  end

  defp maybe_names(args, key) do
    if Map.has_key?(args, key), do: names(args[key], key), else: {:ok, nil}
  end

  defp parse_date(key, args, acc) do
    field = String.to_existing_atom(key)

    case Map.fetch(args, key) do
      :error ->
        {:ok, acc}

      {:ok, nil} ->
        {:ok, Map.put(acc, field, nil)}

      {:ok, value} when is_binary(value) ->
        case Date.from_iso8601(String.trim(value)) do
          {:ok, date} -> {:ok, Map.put(acc, field, Date.to_iso8601(date))}
          _ -> {:error, "#{key} must be a date like 2026-12-31, or null to clear it"}
        end

      {:ok, _} ->
        {:error, "#{key} must be a date like 2026-12-31, or null to clear it"}
    end
  end

  ## Resolution (reads only; any failure stops before the write)

  defp resolve_state(_cred, _scope, _item, nil), do: {:ok, nil}

  defp resolve_state(cred, scope, item, wanted) do
    with {:ok, states} <- Plane.states(cred, scope.user.id, item["project"]) |> plane_error(),
         {:ok, state, how} <- PlaneSetState.match_state(states, wanted) do
      {:ok, {state, how, wanted}}
    end
  end

  # Resolves names to `{:set, ids}` or `{:edit, add_ids, remove_ids}`, plus an id => name map.
  defp resolve_list(field, cred, scope, proj, wanted) do
    resolve = fn names -> resolve_names(field, cred, scope, proj, names) end

    case wanted[field] do
      nil ->
        {:ok, nil}

      {:set, names} ->
        with {:ok, ids} <- resolve.(names),
             do: {:ok, {{:set, ids}, lookup(field, cred, scope, proj)}}

      {:edit, add, remove} ->
        with {:ok, add_ids} <- resolve.(add),
             {:ok, remove_ids} <- resolve.(remove) do
          names = lookup(field, cred, scope, proj)

          case Enum.filter(add_ids, &(&1 in remove_ids)) do
            [] ->
              {:ok, {{:edit, add_ids, remove_ids}, names}}

            both ->
              {:error,
               "#{Enum.map_join(both, ", ", &cell(Map.get(names, &1, &1)))} is in both " <>
                 "add_#{field} and remove_#{field}."}
          end
        end
    end
  end

  defp resolve_names(:assignees, cred, scope, _proj, names),
    do: resolve_assignees(cred, scope, names)

  defp resolve_names(:labels, cred, scope, proj, names),
    do: resolve_labels(cred, scope, proj, names)

  # id => display name, from the lists the resolution just read (cached).
  defp lookup(:assignees, cred, scope, _proj) do
    case Plane.member_list(cred, scope.user.id) do
      {:ok, members} -> Map.new(members, &{&1["id"], &1["name"] || &1["email"]})
      _ -> %{}
    end
  end

  defp lookup(:labels, cred, scope, proj) do
    case Plane.labels(cred, scope.user.id, proj["id"]) do
      {:ok, labels} -> Map.new(labels, &{&1["id"], &1["name"]})
      _ -> %{}
    end
  end

  ## The PATCH body (changed keys only) and the summary lines

  defp changes(item, wanted, state, assignees, labels) do
    acc = {%{}, []}

    acc =
      case wanted[:title] do
        nil ->
          acc

        title ->
          if title == item["name"],
            do: acc,
            else:
              add(
                acc,
                "name",
                title,
                "title: #{cell(item["name"], 100)} → **#{cell(title, 100)}**"
              )
      end

    acc =
      case Map.fetch(wanted, :description) do
        :error ->
          acc

        {:ok, text} ->
          html = if text == "", do: "<p></p>", else: Html.from_markdown(text)

          cond do
            html == item["description_html"] -> acc
            text == "" -> add(acc, "description_html", html, "description: cleared")
            true -> add(acc, "description_html", html, "description: replaced")
          end
      end

    acc =
      case wanted[:priority] do
        nil ->
          acc

        p ->
          old = item["priority"] || "none"
          if p == old, do: acc, else: add(acc, "priority", p, "priority: #{old} → **#{p}**")
      end

    acc =
      case state do
        nil ->
          acc

        {target, how, asked} ->
          old = get_in(item, ["state", "name"]) || "?"

          matched =
            if how == :closest, do: " (the closest state to \"#{cell(asked)}\")", else: ""

          if target["id"] == state_id(item),
            do: acc,
            else:
              add(
                acc,
                "state",
                target["id"],
                "state: #{cell(old)} → **#{cell(target["name"])}**#{matched}"
              )
      end

    acc = list_change(acc, "assignees", item["assignees"], assignees)
    acc = list_change(acc, "labels", item["labels"], labels)
    acc = date_change(acc, wanted, item, :start_date, "start date")
    acc = date_change(acc, wanted, item, :target_date, "target date")

    {attrs, lines} = acc
    {:ok, attrs, Enum.reverse(lines)}
  end

  defp add({attrs, lines}, key, value, line), do: {Map.put(attrs, key, value), [line | lines]}

  defp state_id(item) do
    case item["state"] do
      %{"id" => id} -> id
      id -> id
    end
  end

  defp list_change(acc, _key, _current, nil), do: acc

  defp list_change(acc, key, current, {op, names}) do
    current = ids(current)

    new =
      case op do
        {:set, ids} -> ids
        {:edit, add, remove} -> Enum.uniq(current ++ add) -- remove
      end

    added = new -- current
    removed = current -- new
    show = fn ids -> Enum.map_join(ids, ", ", &cell(Map.get(names, &1, &1))) end

    parts =
      Enum.reject(
        [added != [] && "added #{show.(added)}", removed != [] && "removed #{show.(removed)}"],
        &(&1 == false)
      )

    not_there =
      case op do
        {:edit, _add, remove} -> Enum.reject(remove, &(&1 in current))
        _ -> []
      end

    note = if not_there == [], do: "", else: " (#{show.(not_there)} wasn't there)"

    if parts == [],
      do: acc,
      else: add(acc, key, new, "#{key}: #{Enum.join(parts, "; ")}#{note}")
  end

  # Expanded objects or bare ids.
  defp ids(list) when is_list(list) do
    Enum.flat_map(list, fn
      %{"id" => id} when is_binary(id) -> [id]
      id when is_binary(id) -> [id]
      _ -> []
    end)
  end

  defp ids(_), do: []

  defp date_change(acc, wanted, item, field, label) do
    key = Atom.to_string(field)

    case Map.fetch(wanted, field) do
      :error ->
        acc

      {:ok, new} ->
        old = item[key] && String.slice(item[key], 0, 10)

        cond do
          new == old -> acc
          is_nil(new) -> add(acc, key, nil, "#{label}: #{old} → cleared")
          true -> add(acc, key, new, "#{label}: #{old || "none"} → **#{new}**")
        end
    end
  end

  # Plane refuses a start after the target; say so before writing.
  defp check_dates(item, attrs) do
    start =
      Map.get(attrs, "start_date", item["start_date"] && String.slice(item["start_date"], 0, 10))

    target =
      Map.get(
        attrs,
        "target_date",
        item["target_date"] && String.slice(item["target_date"], 0, 10)
      )

    if (Map.has_key?(attrs, "start_date") or Map.has_key?(attrs, "target_date")) and
         is_binary(start) and is_binary(target) and start > target,
       do: {:error, "start_date (#{start}) would be after target_date (#{target})."},
       else: :ok
  end

  defp lift({:error, :not_found}, id),
    do: {:error, "Plane has no work item #{id}, or you can't see it."}

  defp lift({:error, reason}, _id), do: {:error, problem(:plane, reason)}
  defp lift(ok, _id), do: ok
end
