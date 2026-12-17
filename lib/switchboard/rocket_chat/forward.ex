defmodule Switchboard.RocketChat.Forward do
  @moduledoc """
  Walk messages in (timestamp,id) order. Re-read the preceding row to detect
  shifts at the boundary. If it moved, replay from the start instead of skipping
  an arrival. A large message can span pages, guarded by a content digest.
  """
  alias Switchboard.{Cursor, RocketChat, Untrusted}
  alias Switchboard.Tools.{ChatInbox, ChatRead}

  @start {0, nil, nil}
  @size 10_000

  def read(scope, cred, %{"target" => rid} = args, limit) do
    binding = Cursor.bind(scope, RocketChat.credential_cache_key(cred), ChatRead, args)

    with true <-
           (is_nil(args["before"]) and is_nil(args["thread"]) and
              Regex.match?(~r/\A[\w.-]{1,128}\z/, rid)) ||
             {:error, "Forward reads need a room id without before or thread."},
         {:ok, position} <- Cursor.get(binding, args["cursor"]),
         {:ok, %{"rid" => ^rid, "t" => type}} when type in ["c", "d", "p"] <-
           RocketChat.subscription(cred, rid),
         {offset, anchor, part} = position || @start,
         {:ok, messages, total} <-
           RocketChat.forward(cred, type, rid, max(0, offset - 1), min(limit + 1, 100)),
         true <- valid?(messages, rid) || {:error, :unexpected_response} do
      case {anchor, messages} do
        {nil, _} -> page(binding, {offset, nil, part}, messages, total, limit)
        {id, [%{"_id" => id} | rest]} -> page(binding, {offset, id, part}, rest, total, limit)
        _ -> replay(binding)
      end
    else
      {:ok, _} -> {:error, :not_member}
      error -> error
    end
  end

  defp valid?(messages, rid) do
    Enum.all?(messages, fn m ->
      m["rid"] == rid and is_binary(m["_id"]) and is_struct(RocketChat.ts(m["ts"]), DateTime)
    end) and
      Enum.sort_by(
        messages,
        &{DateTime.to_unix(RocketChat.ts(&1["ts"]), :microsecond), &1["_id"]}
      ) == messages
  end

  defp replay(binding), do: result(binding, @start, [], false, true)

  defp page(binding, {offset, _, part} = pos, messages, total, limit) do
    cond do
      part && (messages == [] or digest(hd(messages)) != elem(part, 0)) ->
        replay(binding)

      messages == [] and is_integer(total) and total > offset ->
        {:error, :unexpected_response}

      true ->
        case messages |> Enum.take(limit) |> Enum.reduce_while({pos, [], 0}, &consume/2) do
          :too_large ->
            {:error, :too_large}

          {next, rows, _} ->
            {done, _, partial} = next

            caught_up =
              is_nil(partial) and if(is_integer(total), do: done >= total, else: messages == [])

            result(binding, next, rows, caught_up, false)
        end
    end
  end

  defp consume(msg, {{offset, anchor, part}, rows, size} = acc) do
    text = msg["msg"] || ""
    start = if part, do: elem(part, 1), else: 0
    remaining = binary_part(text, start, byte_size(text) - start)

    row = %{
      id: msg["_id"],
      ts: msg["ts"],
      user: get_in(msg, ["u", "username"]),
      thread: msg["tmid"],
      files: ChatInbox.attachment_names(msg),
      byte_offset: start,
      text: remaining,
      continued: false
    }

    encoded = encode(row)

    cond do
      size + byte_size(encoded) + 1 <= @size ->
        {:cont, {{offset + 1, msg["_id"], nil}, [encoded | rows], size + byte_size(encoded) + 1}}

      rows != [] ->
        {:halt, acc}

      true ->
        # Even a JSON control character expands to at most six bytes.
        chunk = remaining |> String.slice(0, 1400)
        chunk_row = encode(%{row | text: chunk, continued: true})

        if byte_size(chunk_row) > @size or chunk == remaining do
          {:halt, :too_large}
        else
          {:halt, {{offset, anchor, {digest(msg), start + byte_size(chunk)}}, [chunk_row], @size}}
        end
    end
  end

  defp digest(msg), do: :crypto.hash(:sha256, :erlang.term_to_binary({msg["_id"], msg["msg"]}))
  defp encode(row), do: Jason.encode!(row, escape: :html_safe)

  defp result(binding, next, rows, caught_up, replay) do
    meta = %{cursor: Cursor.put(binding, next), caught_up: caught_up, replay: replay}
    body = rows |> Enum.reverse() |> Enum.join("\n") |> Untrusted.wrap("rocketchat")
    {:ok, body <> "\n" <> Jason.encode!(meta)}
  end
end
