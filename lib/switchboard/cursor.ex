defmodule Switchboard.Cursor do
  @moduledoc """
  Short-lived random handles for replayable page positions on this node.
  The binding is hashed. Positions must contain only identifiers, hashes and
  offsets, never credentials or content. Re-authorize every read.
  """
  alias Switchboard.Cache

  def bind(scope, connection, operation, args) do
    {scope.user.id, connection, operation, Map.delete(args, "cursor")}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
  end

  def put(binding, position) do
    id = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    Cache.put({__MODULE__, id}, {binding, position}, :timer.hours(1))
    id
  end

  def get(_binding, nil), do: {:ok, nil}

  def get(binding, id) do
    with true <- byte_size(id) == 32,
         {:ok, {^binding, position}} <- Cache.peek({__MODULE__, id}) do
      {:ok, position}
    else
      _ -> {:error, "Invalid or expired cursor. Restart the scan with the original arguments."}
    end
  end
end
