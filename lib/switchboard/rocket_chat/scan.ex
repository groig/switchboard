defmodule Switchboard.RocketChat.Scan do
  @moduledoc """
  Traverses a fixed, ordered list of section/room/thread identifiers. On resume
  refresh subscriptions for membership and rejoin current data by id. Never use
  an offset into a newly sorted listing. A failed item stays at the front.
  """
  alias Switchboard.{Cache, Cursor, RocketChat, Upstreams}
  alias Switchboard.RocketChat.Quota

  def run(scope, cred, tool, args, days, build, render) do
    binding = Cursor.bind(scope, RocketChat.credential_cache_key(cred), tool, args)

    with {:ok, position} <- Cursor.get(binding, args["cursor"]),
         {:ok, {snapshot, index, now}} <- open(binding, position),
         {:ok, {subs, rooms}} <-
           listing(
             cred,
             days,
             if(days == :all, do: ~U[1970-01-01 00:00:00Z], else: DateTime.add(now, -days, :day)),
             position != nil
           ) do
      {entries, hint} = build.(subs, rooms, now)
      keys = snapshot || Enum.map(entries, &elem(&1, 0))
      data = Map.new(entries)
      page = consume(Enum.drop(keys, index), data, render)
      pending = length(keys) - index - page.count

      next =
        if pending > 0 do
          id = if position, do: elem(position, 0), else: Cursor.put(binding, {keys, now})
          Cursor.put(binding, {id, index + page.count})
        end

      meta = %{cursor: next, unchecked: pending, changed_or_inaccessible: page.gone}

      meta =
        case page.error do
          {:chat_quota, route} -> Map.put(meta, :retry, Quota.retry(scope, tool, route))
          nil -> meta
          reason -> Map.put(meta, :error, Upstreams.problem(:rocketchat, reason))
        end

      {:ok, page, meta, hint, Enum.frequencies_by(keys, &elem(&1, 0))}
    else
      {:error, {:chat_quota, route} = reason} ->
        retry = Quota.retry(scope, tool, route)

        {:error,
         Upstreams.problem(:rocketchat, reason) <>
           "\n" <> Jason.encode!(Map.merge(retry, %{resume: "repeat_request", unchecked: nil}))}

      {:error, reason} when not is_binary(reason) ->
        {:error, Upstreams.problem(:rocketchat, reason)}

      error ->
        error
    end
  end

  defp open(_, nil), do: {:ok, {nil, 0, DateTime.utc_now()}}

  defp open(binding, {id, index}) do
    with {:ok, {keys, now}} <- Cursor.get(binding, id), do: {:ok, {keys, index, now}}
  end

  def listing(cred, days, since, refresh \\ false) do
    key = RocketChat.credential_cache_key(cred)
    subs = fn -> RocketChat.subscriptions(cred, since) end

    with {:ok, subs} <-
           if(refresh, do: subs.(), else: Cache.fetch({:rc_subs, key, days}, 30_000, subs)),
         {:ok, rooms} <-
           Cache.fetch({:rc_rooms, key, days}, 30_000, fn -> RocketChat.rooms(cred, since) end),
         true <-
           Enum.all?(subs, &is_binary(&1["rid"])) and Enum.all?(rooms, &is_binary(&1["_id"])) do
      {:ok, {subs, Map.new(rooms, &{&1["_id"], &1})}}
    else
      false -> {:error, :unexpected_response}
      error -> error
    end
  end

  defp consume(keys, data, render) do
    start = %{blocks: [], count: 0, counts: %{}, gone: 0, size: 0, error: nil, stopped: nil}

    Enum.reduce_while(keys, start, fn {section, _, _} = key, page ->
      case Map.fetch(data, key) do
        :error ->
          {:cont, %{page | gone: page.gone + 1, count: page.count + 1}}

        {:ok, item} ->
          n = Map.get(page.counts, section, 0) + 1

          case render.(key, item, n) do
            :stop ->
              {:halt, %{page | stopped: section}}

            {:error, reason} ->
              {:halt, %{page | error: reason, stopped: section}}

            {:ok, block} ->
              size = page.size + byte_size(block) + 2

              cond do
                byte_size(block) + 2 > 9_000 ->
                  {:halt, %{page | error: :too_large, stopped: section}}

                size > 9_000 ->
                  {:halt, %{page | stopped: section}}

                true ->
                  blocks = if block == "", do: page.blocks, else: [{section, block} | page.blocks]

                  {:cont,
                   %{
                     page
                     | count: page.count + 1,
                       counts: Map.put(page.counts, section, n),
                       size: size,
                       blocks: blocks
                   }}
              end
          end
      end
    end)
  end
end
