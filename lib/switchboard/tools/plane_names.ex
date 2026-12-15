defmodule Switchboard.Tools.PlaneNames do
  @moduledoc """
  Resolves the names people give Plane write tools (assignees, labels) to ids. A name that
  doesn't resolve is an error listing the valid choices; labels are never created. Shared by
  `plane_create_item` and `plane_update_item`.
  """
  import Switchboard.Tools.Support, only: [cell: 1, problem: 2]

  alias Switchboard.Plane

  @doc "Trims and de-duplicates a list of names; `nil` is an empty list."
  def names(nil, _field), do: {:ok, []}

  def names(list, field) when is_list(list) do
    list = Enum.map(list, &(&1 |> to_string() |> String.trim()))

    if Enum.any?(list, &(&1 == "")),
      do: {:error, "#{field} has an empty entry"},
      else: {:ok, Enum.uniq(list)}
  end

  def names(_, field), do: {:error, "#{field} must be a list of names"}

  @doc "Workspace members by username or email, as ids in the order given."
  def resolve_assignees(_cred, _scope, []), do: {:ok, []}

  def resolve_assignees(cred, scope, wanted) do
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

  @doc "Existing labels of the project by name, as ids in the order given."
  def resolve_labels(_cred, _scope, _proj, []), do: {:ok, []}

  def resolve_labels(cred, scope, proj, wanted) do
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

  @doc "Lower-cased, trimmed text for name comparisons."
  def norm(nil), do: nil
  def norm(s), do: s |> to_string() |> String.trim() |> String.downcase()

  @doc "Turns a Plane read error into the one-line problem."
  def plane_error({:error, reason}), do: {:error, problem(:plane, reason)}
  def plane_error(ok), do: ok
end
