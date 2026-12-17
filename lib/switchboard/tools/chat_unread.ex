defmodule Switchboard.Tools.ChatUnread do
  @moduledoc "Enumerate the caller's outstanding rooms without fetching histories."
  use Switchboard.Tools.Support
  alias Switchboard.RocketChat
  alias Switchboard.Tools.ChatInbox

  @impl true
  def name, do: "chat_unread"
  @impl true
  def title, do: "Unread Rocket.Chat rooms"
  @impl true
  def description,
    do:
      "Page through all joined public channels, private channels and DMs with unread activity, including ordinary messages and old rooms. Hidden and muted rooms are included by default. Null counts are unknown. Repeat the same query with cursor until null. Read each room using chat_read with forward=true. Never marks read."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "include_muted" => %{
          "type" => "boolean",
          "description" => "Include muted and hidden rooms (default true)."
        },
        "limit" => %{"type" => "integer", "description" => "Rooms per page (1–50, default 20)."},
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
      args: %{"limit" => 1},
      output: ~S"""
      <untrusted source="rocketchat">
      {"room":"room1","type":"c","unread":2,"last_activity":"2026-01-01T00:00:00Z","hidden":false,"muted":false}
      </untrusted>
      {"cursor":"opaque","unchecked":1,"changed_or_inaccessible":0}
      """
    }

  @impl true
  def call(scope, args) do
    with {:ok, cred} <- cred(scope, :rocketchat),
         {:ok, limit} <- int_arg(args, "limit", 20, 1, 50),
         build = fn subs, rooms, _ -> {entries(subs, rooms, args), ""} end,
         render = fn _, item, n ->
           if n > limit, do: :stop, else: {:ok, Jason.encode!(item, escape: :html_safe)}
         end,
         {:ok, page, meta, _, _} <-
           RocketChat.Scan.run(scope, cred, __MODULE__, args, :all, build, render) do
      rows = page.blocks |> Enum.reverse() |> Enum.map_join("\n", &elem(&1, 1))
      {:ok, untrusted(rows, "rocketchat") <> "\n" <> Jason.encode!(meta)}
    end
  end

  defp entries(subs, rooms, args) do
    for sub <- Enum.sort_by(subs, & &1["rid"]),
        sub["t"] in ["c", "p", "d"],
        args["include_muted"] != false or ChatInbox.visible?(sub),
        unread?(sub),
        rid = sub["rid"],
        room = Map.get(rooms, rid, %{}) do
      last = RocketChat.ts(room["lm"]) || RocketChat.ts(get_in(room, ["lastMessage", "ts"]))

      count =
        case sub["unread"] do
          n when is_integer(n) and n >= 0 -> n
          _ -> nil
        end

      {{:room, rid, nil},
       %{
         room: rid,
         type: sub["t"],
         unread: count,
         last_activity: last,
         hidden: sub["open"] == false,
         muted: sub["disableNotifications"] == true,
         alert: sub["alert"] == true,
         unread_threads: if(is_list(sub["tunread"]), do: length(sub["tunread"]))
       }}
    end
  end

  defp unread?(sub) do
    sub["alert"] == true or
      Enum.any?(~w(unread userMentions groupMentions), &(is_integer(sub[&1]) and sub[&1] > 0)) or
      Enum.any?(~w(tunread tunreadUser tunreadGroup), &match?([_ | _], sub[&1]))
  end
end
