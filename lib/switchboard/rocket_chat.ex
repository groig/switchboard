defmodule Switchboard.RocketChat do
  @moduledoc """
  Rocket.Chat (8.x) client.

    * **As the person** (`post_as/3`): their own personal access token and user id, for messages
      they approve. It checks channel membership and verifies the recipient and room for DMs.
    * **Reading as the person** (`subscriptions/2`, `rooms/2`, `history/5`...): GET only, and
      never an endpoint that changes read state (`subscriptions.read`, `chat.readThread`...).
    * **As the bot user** (`notify/2`): an existing bot user's token (`ROCKETCHAT_BOT_USER_ID`,
      `ROCKETCHAT_BOT_TOKEN`), only for a direct message to the watch owner, the person who
      requested a sign-off, or the caller of `notify_me`. Every notice says replies aren't read.

  **Rate limits.** Rocket.Chat 8.x limits REST calls per route *and client IP*
  (`API_Enable_Rate_Limiter_Limit_Calls_Default`), so every person's calls through Switchboard
  share one bucket per route. The bot role bypasses it (`api-bypass-rate-limit`). Calls with a
  person's token therefore spend a per-route budget kept here (`:route_budget`, from
  `ROCKETCHAT_ROUTE_BUDGET`; default 8 a minute, per node); past it they fail fast with a route-specific quota error.
  """

  alias Switchboard.{Cache, Upstreams}
  alias Switchboard.RocketChat.Quota
  alias Switchboard.Connections.OAuthCredential

  @max_message 4_000

  def max_message, do: @max_message

  defp request(credential, opts), do: request_raw(credential, opts) |> Upstreams.body()

  defp request_raw(credential, opts) do
    bot_id = Upstreams.config(:rocketchat)[:bot_user_id]

    if bot_id not in [nil, ""] and match?(%{"user_id" => ^bot_id}, credential) do
      Upstreams.request_as(:rocketchat, credential, opts)
    else
      result =
        Upstreams.request_as(:rocketchat, credential, opts, fn -> Quota.admit(opts[:url]) end)

      Quota.record(opts[:url], result)
    end
  end

  defp bot do
    config = Upstreams.config(:rocketchat)

    case {config[:bot_user_id], config[:bot_token]} do
      {uid, token} when is_binary(uid) and uid != "" and is_binary(token) and token != "" ->
        {:ok, %{"user_id" => uid, "token" => token}}

      _ ->
        {:error, :not_configured}
    end
  end

  @doc false
  def me(credential), do: request(credential, url: "/api/v1/me")

  @doc false
  def user_id(%OAuthCredential{subject: id}), do: id
  def user_id(%{"user_id" => id}), do: id

  @doc false
  def credential_cache_key(%OAuthCredential{grant_id: id}), do: id

  def credential_cache_key(%{"token" => token, "user_id" => id} = cred),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({cred["connection_id"], token, id}))

  def base_url, do: Upstreams.base_url(:rocketchat)

  @doc """
  Whether a message text tries to notify everyone. `@all`, `@here` (and `@everyone`) are
  refused in Switchboard, whatever the person's permissions.
  """
  def mass_mention?(text), do: text =~ ~r/(^|[^\w@])@(all|here|everyone)\b/i

  @doc "Breaks @-mentions so a notice pings nobody (a zero-width space after each `@`)."
  def defuse_mentions(text), do: String.replace(text, "@", "@​")

  @doc """
  Posts `text` as the person to `target`: `#channel` (they must be a member) or `@username`
  (a direct message). Returns `{:ok, %{"permalink" => url, "room" => name}}`.
  """
  def post_as(cred, target, text) do
    with {:ok, room} <- resolve_target(cred, String.trim(target)),
         {:ok, message_id} <- post(cred, room.id, text) do
      {:ok, %{"room" => room.label, "permalink" => permalink(room, message_id)}}
    end
  end

  defp resolve_target(cred, "@" <> username) do
    with {:ok, room_id} <- direct_room(cred, username) do
      {:ok, %{id: room_id, label: "@" <> username, path: "direct/#{room_id}"}}
    end
  end

  defp resolve_target(cred, "#" <> name), do: channel(cred, name)
  defp resolve_target(cred, name), do: channel(cred, name)

  defp direct_room(cred, username) do
    with :ok <- valid_name(username),
         sender_id when is_binary(sender_id) and sender_id != "" <- user_id(cred),
         {:ok, %{"_id" => recipient_id}} when is_binary(recipient_id) and recipient_id != "" <-
           user_info(cred, username),
         {:ok, %{"room" => %{"t" => "d"} = room}} <-
           request(cred, method: :post, url: "/api/v1/im.create", json: %{username: username}),
         true <- dm_members?(room, username, Enum.uniq([sender_id, recipient_id])),
         room_id when is_binary(room_id) and room_id != "" <- room["_id"] || room["rid"] do
      {:ok, room_id}
    else
      {:error, _} = error -> error
      _ -> {:error, :unverified_dm}
    end
  end

  # The 8.x create response includes usernames and can omit uids. A one-member
  # room is valid only when the lookup resolved to the authenticated sender.
  defp dm_members?(room, username, expected_ids) do
    usernames = room["usernames"]

    is_list(usernames) and length(usernames) == length(expected_ids) and
      username in usernames and Enum.uniq(usernames) == usernames and
      Enum.all?(usernames, &(is_binary(&1) and &1 != "")) and
      dm_user_ids?(room, expected_ids)
  end

  defp dm_user_ids?(%{"uids" => ids}, expected),
    do: is_list(ids) and Enum.sort(ids) == Enum.sort(expected)

  defp dm_user_ids?(_, _), do: true

  defp post(cred, room_id, text) do
    case request(cred,
           method: :post,
           url: "/api/v1/chat.postMessage",
           json: %{roomId: room_id, text: text}
         ) do
      {:ok, %{"message" => %{"rid" => ^room_id, "_id" => message_id}}}
      when is_binary(message_id) and message_id != "" ->
        {:ok, message_id}

      {:ok, _} ->
        {:error, :unconfirmed_post}

      error ->
        error
    end
  end

  defp channel(cred, name) do
    with :ok <- valid_name(name),
         {:ok, %{"room" => room}} <-
           request(cred, url: "/api/v1/rooms.info", params: [roomName: name])
           |> not_found_as(:no_channel),
         {:ok, member?} <- member?(cred, room["_id"]) do
      if member? do
        kind = if room["t"] == "p", do: "group", else: "channel"
        {:ok, %{id: room["_id"], label: "#" <> name, path: "#{kind}/#{name}"}}
      else
        {:error, :not_member}
      end
    end
  end

  # The person has a subscription to the room exactly when they are a member of it.
  defp member?(cred, room_id) do
    case request(cred, url: "/api/v1/subscriptions.getOne", params: [roomId: room_id]) do
      {:ok, %{"subscription" => sub}} when is_map(sub) -> {:ok, true}
      {:ok, _} -> {:ok, false}
      {:error, :not_found} -> {:ok, false}
      {:error, {:status, 400}} -> {:ok, false}
      error -> error
    end
  end

  defp not_found_as({:error, :not_found}, reason), do: {:error, reason}
  defp not_found_as({:error, {:status, 400}}, reason), do: {:error, reason}
  defp not_found_as(other, _), do: other

  defp valid_name(name) do
    if name =~ ~r/^[\w.\-]{1,80}$/u, do: :ok, else: {:error, :invalid_target}
  end

  defp permalink(room, msg_id), do: "#{base_url()}/#{room.path}?msg=#{msg_id}"

  ## The bot user

  @doc "A Rocket.Chat user by username, as the bot sees it (`username`, `name`, `active`)."
  def user_info(username) do
    with {:ok, cred} <- bot(),
         :ok <- valid_name(username) do
      user_info(cred, username)
    end
  end

  defp user_info(cred, username) do
    case request_raw(cred, url: "/api/v1/users.info", params: [username: username]) do
      {:ok, %Req.Response{status: 400, body: %{"error" => error}}}
      when error in ["User not found.", "User not found"] ->
        {:error, :no_user}

      response ->
        case Upstreams.body(response) do
          {:ok, %{"user" => %{"username" => ^username} = user}} -> {:ok, user}
          {:ok, %{"user" => %{"username" => other}}} when is_binary(other) -> {:error, :no_user}
          {:ok, _} -> {:error, :unexpected_response}
          {:error, :not_found} -> {:error, :no_user}
          error -> error
        end
    end
  end

  @doc "A direct message from the bot user to `username`."
  def notify(username, text) do
    case deliver(username, text) do
      :ok -> :ok
      {:error, {_stage, reason}} -> {:error, reason}
    end
  end

  @doc """
  Like `notify/2`, but says whether a failure may have posted anyway:
  `{:error, {:not_sent, reason}}` (safe to retry: the post was refused or never attempted) or
  `{:error, {:unsure, reason}}` (the post outcome could not be confirmed). Watch notices use it
  to avoid repeating a message that may have been sent.
  """
  def deliver(username, text) do
    with {:ok, cred} <- bot() |> stage(:not_sent),
         {:ok, room_id} <- direct_room(cred, username) |> stage(:not_sent) do
      case post(cred, room_id, text) do
        {:ok, _message_id} ->
          :ok

        {:error, reason} when reason in [:timeout, :too_large, :unconfirmed_post] ->
          {:error, {:unsure, reason}}

        {:error, {:transport, _} = reason} ->
          {:error, {:unsure, reason}}

        {:error, reason} ->
          {:error, {:not_sent, reason}}
      end
    end
  end

  defp stage({:error, reason}, stage), do: {:error, {stage, reason}}
  defp stage(ok, _stage), do: ok

  ## Reading as the person (GET only; nothing here changes read state)

  defp get(cred, url, params),
    do: request(cred, method: :get, url: url, params: params)

  @doc "The person's subscriptions updated since `since` (`update` list)."
  def subscriptions(cred, %DateTime{} = since) do
    with {:ok, %{"update" => subs}} when is_list(subs) <-
           get(cred, "/api/v1/subscriptions.get", updatedSince: DateTime.to_iso8601(since))
           |> shape() do
      {:ok, subs}
    else
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "One public directory page. Cache only room identifiers and names, never lastMessage."
  def public_channels(cred, offset, count) do
    key = {:rc_channels, credential_cache_key(cred), offset, count}

    Cache.fetch(key, 30_000, fn ->
      params = [offset: offset, count: count, sort: ~s({"_id":1})]

      with {:ok, %{"channels" => rows, "total" => total} = body}
           when is_list(rows) and is_integer(total) and total >= 0 <-
             get(cred, "/api/v1/channels.list", params),
           true <- Map.get(body, "offset", offset) == offset and length(rows) <= count,
           true <- rows != [] or offset >= total,
           true <-
             Enum.all?(
               rows,
               &(is_map(&1) and &1["t"] in [nil, "c"] and is_binary(&1["_id"]) and &1["_id"] != "")
             ) do
        next = offset + length(rows)
        {:ok, {Enum.map(rows, &Map.take(&1, ~w(_id name fname))), if(next < total, do: next)}}
      else
        {:error, _} = error -> error
        _ -> {:error, :unexpected_response}
      end
    end)
  end

  @doc "The person's rooms updated since `since`, with `lastMessage`."
  def rooms(cred, %DateTime{} = since) do
    with {:ok, %{"update" => rooms}} when is_list(rooms) <-
           get(cred, "/api/v1/rooms.get", updatedSince: DateTime.to_iso8601(since)) |> shape() do
      {:ok, rooms}
    else
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "The person's subscription to a room (`nil` when they aren't a member)."
  def subscription(cred, room_id) do
    case get(cred, "/api/v1/subscriptions.getOne", roomId: room_id) do
      {:ok, %{"subscription" => sub}} when is_map(sub) -> {:ok, sub}
      {:ok, _} -> {:ok, nil}
      {:error, :not_found} -> {:ok, nil}
      {:error, {:status, 400}} -> {:ok, nil}
      error -> error
    end
  end

  @doc "A channel or private group by name (`{:error, :no_channel}` when unknown)."
  def room_by_name(cred, name) do
    with :ok <- valid_name(name),
         {:ok, %{"room" => room}} <-
           get(cred, "/api/v1/rooms.info", roomName: name) |> not_found_as(:no_channel) do
      {:ok, room}
    end
  end

  @doc "Latest messages of a room the person is in, newest first. `t` is the room type."
  def history(cred, t, room_id, latest, count) do
    url =
      case t do
        "d" -> "/api/v1/im.history"
        "p" -> "/api/v1/groups.history"
        _ -> "/api/v1/channels.history"
      end

    params =
      [roomId: room_id, count: count, showThreadMessages: "false"] ++
        if(latest, do: [latest: DateTime.to_iso8601(latest)], else: [])

    with {:ok, %{"messages" => msgs}} when is_list(msgs) <- get(cred, url, params) |> shape() do
      {:ok, msgs}
    end
  end

  @doc "Stable oldest-first order, including replies, for forward reads."
  def forward(cred, type, rid, offset, count) do
    route =
      Map.fetch!(
        %{"c" => "channels.messages", "p" => "groups.messages", "d" => "im.messages"},
        type
      )

    params = [roomId: rid, count: count, offset: offset, sort: ~s({"ts":1,"_id":1})]

    case get(cred, "/api/v1/" <> route, params) do
      {:ok, %{"messages" => msgs} = page} when is_list(msgs) ->
        if Map.get(page, "offset", offset) == offset,
          do: {:ok, msgs, page["total"]},
          else: {:error, :unexpected_response}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "The latest messages of the person's DM with `username`, newest first (no DM is created)."
  def dm_messages(cred, username, count) do
    with :ok <- valid_name(username),
         {:ok, %{"messages" => msgs}} when is_list(msgs) <-
           get(cred, "/api/v1/im.messages", username: username, count: count, sort: ~s({"ts":-1}))
           |> not_found_as(:no_dm)
           |> shape() do
      {:ok, msgs}
    end
  end

  @doc "One message by id."
  def message(cred, id) do
    with {:ok, %{"message" => msg}} when is_map(msg) <-
           get(cred, "/api/v1/chat.getMessage", msgId: id) |> not_found_as(:no_message) |> shape() do
      {:ok, msg}
    end
  end

  @doc "A thread's latest replies (without the parent), newest first."
  def thread_messages(cred, tmid, count) do
    with {:ok, %{"messages" => msgs} = body} when is_list(msgs) <-
           get(cred, "/api/v1/chat.getThreadMessages",
             tmid: tmid,
             count: count,
             sort: ~s({"ts":-1})
           )
           |> shape() do
      {:ok, msgs, body["total"]}
    end
  end

  @doc "Messages in a room that @-mention the person, newest first."
  def mentioned(cred, room_id, count) do
    with {:ok, %{"messages" => msgs}} when is_list(msgs) <-
           get(cred, "/api/v1/chat.getMentionedMessages", roomId: room_id, count: count)
           |> shape() do
      {:ok, msgs}
    end
  end

  @doc """
  Whether a username is a bot account, as far as the API shows it to a regular user
  (`users.info` returns `type`: `bot` or `app`; roles are admin-only). Cached for a day.
  """
  def bot_user?(cred, username) do
    Cache.fetch({:rc_user_type, credential_cache_key(cred), username}, :timer.hours(24), fn ->
      case get(cred, "/api/v1/users.info", username: username) do
        {:ok, %{"user" => user}} ->
          {:ok, user["type"] in ["bot", "app"] or "bot" in (user["roles"] || [])}

        error ->
          error
      end
    end)
  end

  defp shape({:ok, body}) when is_map(body), do: {:ok, body}
  defp shape({:ok, _}), do: {:error, :unexpected_response}
  defp shape(error), do: error

  @doc "The browser link of a room (and message)."
  def room_url(%{"t" => "d", "_id" => rid}, msg_id), do: link("direct/#{rid}", msg_id)
  def room_url(%{"t" => "d", "rid" => rid}, msg_id), do: link("direct/#{rid}", msg_id)
  def room_url(%{"t" => "p", "name" => name}, msg_id), do: link("group/#{name}", msg_id)

  def room_url(%{"name" => name}, msg_id) when is_binary(name),
    do: link("channel/#{name}", msg_id)

  def room_url(_room, _msg_id), do: base_url()

  defp link(path, nil), do: "#{base_url()}/#{path}"
  defp link(path, msg_id), do: "#{base_url()}/#{path}?msg=#{URI.encode_www_form(msg_id)}"

  @doc "A Rocket.Chat timestamp (ISO string or `{\"$date\": ms}`) as a DateTime."
  def ts(%{"$date" => ms}) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  def ts(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  def ts(_), do: nil
end
