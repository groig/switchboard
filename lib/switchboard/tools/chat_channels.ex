defmodule Switchboard.Tools.ChatChannels do
  @moduledoc "Enumerate subscriptions and the visible public directory without fetching history."
  use Switchboard.Tools.Support
  alias Switchboard.{Cache, Cursor, RocketChat, Tools}
  alias Switchboard.RocketChat.Quota
  alias Switchboard.Tools.ReadResult

  @impl true
  def name, do: "chat_channels"
  @impl true
  def title, do: "Visible Rocket.Chat channels"
  @impl true
  def description,
    do:
      "List joined public and private channels, including zero unread, then other visible public channels. Follow cursor with unchanged arguments even on empty pages. Use room as chat_read target for joined rooms. No DMs, joins or read receipts. Names are untrusted."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "view" => %{
          "type" => "string",
          "enum" => ~w(all joined public),
          "description" =>
            "Default all. Public includes directory entries regardless of membership."
        },
        "limit" => %{
          "type" => "integer",
          "description" => "Channels per page (1–50, default 20)."
        },
        "cursor" => %{"type" => "string", "description" => "Continuation from the previous page."}
      }
    }

  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:rocketchat]
  @impl true
  def sensitive_args, do: :all
  @impl true
  def aliases, do: %{"page_size" => "limit"}
  @impl true
  def example,
    do: %{
      args: %{"view" => "joined"},
      output: ~S"""
      <untrusted source="rocketchat">
      {"source":"rocketchat","partial":false,"issues":[],"cursor":null,"untrusted":{"channels":[{"room":"room1","name":"builds","type":"p","joined":true,"unread":0}]}}
      </untrusted>
      """
    }

  @impl true
  def call(scope, args) do
    with {:ok, cred} <- cred(scope, :rocketchat),
         {:ok, limit} <- int_arg(args, "limit", 20, 1, 50),
         key = RocketChat.credential_cache_key(cred),
         binding = Cursor.bind(scope, key, __MODULE__, args),
         {:ok, position} <- Cursor.get(binding, args["cursor"]) do
      Tools.note_upstream(:rocketchat)
      view = args["view"] || "all"
      {subs, errors} = subscriptions(scope, cred, key, position)
      {rows, next, issues} = page(scope, cred, subs, view, position, limit)
      cursor = if next, do: Cursor.put(binding, next)
      ReadResult.result(:rocketchat, %{channels: rows}, errors ++ issues, %{cursor: cursor})
    end
  end

  # Share the all-time listing with chat_unread. Recheck membership when resuming.
  defp subscriptions(scope, cred, key, position) do
    read = fn -> RocketChat.subscriptions(cred, ~U[1970-01-01 00:00:00Z]) end
    result = if position, do: read.(), else: Cache.fetch({:rc_subs, key, :all}, 30_000, read)

    case result do
      {:ok, rows} ->
        if Enum.all?(
             rows,
             &(is_map(&1) and is_binary(&1["rid"]) and &1["rid"] != "" and is_binary(&1["t"]))
           ) do
          {Map.new(rows, &{&1["rid"], &1}), []}
        else
          {nil, [ReadResult.issue(:joined, :unexpected_response)]}
        end

      {:error, reason} ->
        {nil, [issue(scope, :joined, reason)]}
    end
  end

  defp page(scope, cred, subs, view, position, limit) do
    {last, offset} = position || {"", 0}

    joined =
      if view != "public" and last != nil and subs do
        for {rid, sub} <- subs,
            rid > last,
            sub["t"] in ["c", "p"],
            do: channel(rid, sub, sub, true)
      else
        []
      end
      |> Enum.sort_by(& &1.room)

    rows = Enum.take(joined, limit)
    left = limit - length(rows)

    cond do
      length(joined) > limit ->
        {rows, {List.last(rows).room, 0}, []}

      view == "joined" ->
        {rows, nil, []}

      left == 0 ->
        {rows, {nil, 0}, []}

      true ->
        case RocketChat.public_channels(cred, offset, left) do
          {:ok, {rooms, following}} ->
            public =
              for room <- rooms,
                  id = room["_id"],
                  view == "public" or is_nil(subs) or not Map.has_key?(subs, id) do
                channel(id, room, (subs && subs[id]) || %{}, if(subs, do: Map.has_key?(subs, id)))
              end

            {rows ++ public, if(following, do: {nil, following}), []}

          {:error, reason} ->
            {rows, nil, [issue(scope, :public, reason)]}
        end
    end
  end

  defp channel(id, room, sub, joined) do
    unread = sub["unread"]

    %{
      room: id,
      type: room["t"] || "c",
      name: room["name"] || room["fname"],
      joined: joined,
      unread: if(is_integer(unread) and unread >= 0, do: unread)
    }
  end

  defp issue(scope, field, {:chat_quota, route}) do
    retry = Quota.retry(scope, __MODULE__, route)
    %{field: field, reason: :rate_limited, wait_ms: retry.wait_ms, retry: retry}
  end

  defp issue(_, field, reason), do: ReadResult.issue(field, reason)
end
