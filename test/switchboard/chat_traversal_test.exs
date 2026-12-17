defmodule Switchboard.ChatTraversalTest do
  use Switchboard.DataCase, async: false
  import Switchboard.OAuthFixtures

  alias Switchboard.{Audit, Cache, Connections, Cursor, Scope, Tools}
  alias Switchboard.RocketChat.Quota

  defp reader do
    user = user_fixture()

    Repo.insert!(%Connections.Connection{
      user_id: user.id,
      system: "rocketchat",
      status: "ok",
      secret: %{"user_id" => "reader", "token" => "synthetic"}
    })

    Scope.for_user(user)
  end

  @time "2020-01-01T00:00:00.000Z"
  setup do
    scope = reader()

    subs = [
      %{rid: "a", t: "c", unread: 7},
      %{rid: "b", t: "p", alert: true, disableNotifications: true},
      %{rid: "c", t: "d", unread: 2, open: false},
      %{rid: "d", t: "c", unread: 0, tunread: ["one", "two", "three", "four"]},
      %{rid: "e", t: "p", unread: 0}
    ]

    state =
      start_supervised!(
        {Agent, fn -> %{subs: subs, messages: messages(~w(a b c)), throttle: true} end}
      )

    test = self()

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      assert conn.method == "GET"
      query = URI.decode_query(conn.query_string)
      data = Agent.get(state, & &1)
      send(test, {conn.request_path, query})

      case conn.request_path do
        "/api/v1/subscriptions.get" ->
          Req.Test.json(conn, %{update: data.subs})

        "/api/v1/rooms.get" ->
          Req.Test.json(conn, %{update: Enum.map(data.subs, &%{_id: &1.rid, lm: @time})})

        "/api/v1/subscriptions.getOne" ->
          Req.Test.json(conn, %{subscription: Enum.find(data.subs, &(&1.rid == query["roomId"]))})

        "/api/v1/channels.messages" ->
          assert query["sort"] == ~s({"ts":1,"_id":1})
          offset = String.to_integer(query["offset"])
          page = Enum.slice(data.messages, offset, String.to_integer(query["count"]))
          Req.Test.json(conn, %{messages: page, total: length(data.messages), offset: offset})

        "/api/v1/chat.getThreadMessages" ->
          if query["tmid"] == "two" and data.throttle do
            conn
            |> Plug.Conn.put_resp_header("retry-after", "12")
            |> Plug.Conn.send_resp(429, "private")
          else
            Req.Test.json(conn, %{
              messages: [%{msg: "reply-" <> query["tmid"], ts: @time}],
              total: 1
            })
          end
      end
    end)

    on_exit(fn -> :sys.replace_state(Quota, fn _ -> %{} end) end)
    {:ok, scope: scope, state: state}
  end

  defp messages(ids), do: Enum.map(ids, &%{_id: &1, ts: @time, rid: "a", msg: "private-" <> &1})
  defp meta(text), do: text |> String.split("\n") |> List.last() |> Jason.decode!()

  defp rows(md) do
    md
    |> String.split("<untrusted source=\"rocketchat\">\n")
    |> List.last()
    |> String.split("\n</untrusted>")
    |> hd()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp run(scope, tool, args) do
    assert {:ok, md} = Tools.run(scope, tool, args)
    {md, meta(md)}
  end

  test "all ages, mixed rooms, unknown counts, caching, fresh membership and fixed order", %{
    scope: s,
    state: state
  } do
    args = %{"limit" => 2}
    {first, %{"cursor" => id, "unchecked" => 2}} = run(s, "chat_unread", args)

    assert [
             %{"type" => "c", "unread" => 7, "last_activity" => @time},
             %{"type" => "p", "unread" => nil, "muted" => true}
           ] = rows(first)

    assert_received {"/api/v1/subscriptions.get", %{"updatedSince" => "1970" <> _}}
    assert_received {"/api/v1/rooms.get", _}
    {visible, _} = run(s, "chat_unread", %{"include_muted" => false})
    assert Enum.map(rows(visible), & &1["room"]) == ["a", "d"]
    refute_received {_, _}
    resume = Map.put(args, "cursor", id)
    {page, _} = run(s, "chat_unread", resume)

    assert [%{"type" => "d", "hidden" => true}, %{"unread" => 0, "unread_threads" => 4}] =
             rows(page)

    Agent.update(state, fn data ->
      %{data | subs: Enum.reverse(Enum.reject(data.subs, &(&1.rid == "c")))}
    end)

    {page, %{"cursor" => nil, "changed_or_inaccessible" => 1}} = run(s, "chat_unread", resume)
    assert [%{"room" => "d"}] = rows(page)
  end

  test "the byte cap advances only by rows actually returned", %{scope: s, state: state} do
    subs =
      for n <- 101..150, do: %{rid: String.duplicate("r", 64) <> to_string(n), t: "d", unread: 1}

    Agent.update(state, &%{&1 | subs: subs})
    args = %{"limit" => 50}
    {page, %{"cursor" => cursor, "unchecked" => pending}} = run(s, "chat_unread", args)
    assert pending > 0 and length(rows(page)) + pending == 50
    {last, %{"cursor" => nil}} = run(s, "chat_unread", Map.put(args, "cursor", cursor))
    assert Enum.map(rows(page) ++ rows(last), & &1["room"]) == Enum.map(subs, & &1.rid)
  end

  test "cursor rejects wrong identity, operation, arguments, replacement credential and expiry",
       %{scope: s} do
    {_, %{"cursor" => id}} = run(s, "chat_unread", %{"limit" => 1})
    args = %{"limit" => 1, "cursor" => id}

    for {caller, tool, query} <- [
          {reader(), "chat_unread", args},
          {s, "chat_inbox", args},
          {s, "chat_unread", Map.put(args, "limit", 2)}
        ] do
      assert {:error, "Invalid or expired" <> _} = Tools.run(caller, tool, query)
    end

    connection = Connections.get(s.user, "rocketchat")

    Repo.update!(
      Ecto.Changeset.change(connection, secret: %{"token" => "new", "user_id" => "reader"})
    )

    assert {:error, _} = Tools.run(s, "chat_unread", args)
    {_, %{"cursor" => other}} = run(s, "chat_unread", %{"limit" => 1})
    Cache.delete_match({Cursor, other})
    assert {:error, _} = Tools.run(s, "chat_unread", %{args | "cursor" => other})
  end

  test "partial inbox stops at 429 and retries the first unfinished thread after backoff", %{
    scope: s,
    state: state
  } do
    args = %{"include" => ["threads"]}

    {md,
     %{
       "cursor" => id,
       "unchecked" => 3,
       "retry" => %{"route" => "chat.getThreadMessages", "wait_ms" => ms}
     }} = run(s, "chat_inbox", args)

    assert md =~ "reply-one" and ms > 10_000
    refute md =~ "private"
    assert_received {"/api/v1/chat.getThreadMessages", %{"tmid" => "one"}}
    assert_received {"/api/v1/chat.getThreadMessages", %{"tmid" => "two"}}
    args = Map.put(args, "cursor", id)
    run(s, "chat_inbox", args)
    refute_received {"/api/v1/chat.getThreadMessages", _}
    Agent.update(state, &%{&1 | throttle: false})
    :sys.replace_state(Quota, fn _ -> %{} end)
    assert {:ok, rest} = Tools.run(s, "chat_inbox", args)
    refute rest =~ "reply-one"
    for n <- ~w(two three four), do: assert(rest =~ "reply-" <> n)
    refute inspect(Audit.list(%{user_id: s.user.id})) =~ id
  end

  test "ties, later arrivals, shifted boundary and membership loss", %{scope: s, state: state} do
    args = %{"target" => "a", "forward" => true, "limit" => 2}
    {md, %{"cursor" => id, "caught_up" => false}} = run(s, "chat_read", args)
    assert Enum.map(rows(md), & &1["id"]) == ~w(a b)
    Agent.update(state, &%{&1 | messages: messages(~w(a b c d))})

    {md, %{"cursor" => last, "caught_up" => true}} =
      run(s, "chat_read", Map.put(args, "cursor", id))

    assert Enum.map(rows(md), & &1["id"]) == ~w(c d)
    Agent.update(state, &%{&1 | messages: messages(~w(a b c cc d))})

    {_, %{"replay" => true, "caught_up" => false}} =
      run(s, "chat_read", Map.put(args, "cursor", last))

    Agent.update(state, &%{&1 | subs: []})

    assert {:error, "You are not a member" <> _} =
             Tools.run(s, "chat_read", Map.put(args, "cursor", id))

    audit = inspect(Audit.list(%{user_id: s.user.id}))
    refute audit =~ "private-"
    refute audit =~ id
  end

  test "output caps resume inside a message and before the next whole message", %{
    scope: s,
    state: state
  } do
    text = String.duplicate("é", 5400)

    Agent.update(
      state,
      &%{&1 | messages: Enum.map(messages(~w(a b)), fn m -> %{m | msg: text} end)}
    )

    args = %{"target" => "a", "forward" => true}
    {md, %{"cursor" => id, "caught_up" => false}} = run(s, "chat_read", args)
    assert [%{"id" => "a", "continued" => true, "text" => prefix}] = rows(md)

    {md, %{"cursor" => next, "caught_up" => false}} =
      run(s, "chat_read", Map.put(args, "cursor", id))

    assert [%{"id" => "a", "continued" => false, "text" => suffix}] = rows(md)
    assert prefix <> suffix == text
    {md, _} = run(s, "chat_read", Map.put(args, "cursor", next))
    assert [%{"id" => "b"}] = rows(md)
  end
end
