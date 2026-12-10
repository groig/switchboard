defmodule Switchboard.Plane.Html do
  @moduledoc """
  Converts the small Markdown subset agents write for a work item description into the HTML
  Plane stores (`description_html`). Everything is escaped first: paragraphs, `#` headings,
  `-`/`*`/`1.` lists, fenced code, `` `code` `` and `**bold**`. Anything else stays plain text.
  """

  @doc "Markdown to escaped HTML."
  def from_markdown(text) when is_binary(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> blocks([])
    |> Enum.reverse()
    |> Enum.join()
  end

  defp blocks([], acc), do: acc

  defp blocks([line | rest], acc) do
    cond do
      String.trim(line) == "" ->
        blocks(rest, acc)

      fence?(line) ->
        {code, rest} = take_fenced(rest, [])
        blocks(rest, ["<pre><code>#{esc(Enum.join(code, "\n"))}</code></pre>" | acc])

      m = Regex.run(~r/^\s{0,3}(\#{1,6})\s+(.*?)\s*\#*\s*$/, line) ->
        [_, hashes, title] = m
        n = String.length(hashes)
        blocks(rest, ["<h#{n}>#{inline(title)}</h#{n}>" | acc])

      item(line) ->
        {tag, _} = item(line)
        {items, rest} = take_items(rest, tag, [item_text(line)])
        lis = Enum.map_join(Enum.reverse(items), &"<li><p>#{inline(&1)}</p></li>")
        blocks(rest, ["<#{tag}>#{lis}</#{tag}>" | acc])

      true ->
        {para, rest} = Enum.split_while(rest, &paragraph_line?/1)
        lines = Enum.map_join([line | para], "<br>", &inline(String.trim(&1)))
        blocks(rest, ["<p>#{lines}</p>" | acc])
    end
  end

  defp fence?(line), do: line =~ ~r/^\s{0,3}(```|~~~)/

  defp take_fenced([], acc), do: {Enum.reverse(acc), []}

  defp take_fenced([l | rest], acc),
    do: if(fence?(l), do: {Enum.reverse(acc), rest}, else: take_fenced(rest, [l | acc]))

  defp item(line) do
    cond do
      line =~ ~r/^\s{0,3}[-*+]\s+\S/ -> {"ul", :bullet}
      line =~ ~r/^\s{0,3}\d{1,9}[.)]\s+\S/ -> {"ol", :number}
      true -> nil
    end
  end

  defp item_text(line), do: String.replace(line, ~r/^\s{0,3}(?:[-*+]|\d{1,9}[.)])\s+/, "")

  defp take_items([line | rest], tag, acc) do
    case item(line) do
      {^tag, _} -> take_items(rest, tag, [item_text(line) | acc])
      _ -> {acc, [line | rest]}
    end
  end

  defp take_items([], _tag, acc), do: {acc, []}

  defp paragraph_line?(line),
    do:
      String.trim(line) != "" and not fence?(line) and is_nil(item(line)) and
        not (line =~ ~r/^\s{0,3}\#{1,6}\s/)

  defp inline(text) do
    text
    |> split_code()
    |> Enum.map_join(fn
      {:code, c} -> "<code>#{esc(c)}</code>"
      {:text, t} -> t |> esc() |> String.replace(~r/\*\*(.+?)\*\*/, "<strong>\\1</strong>")
    end)
  end

  defp split_code(text) do
    Regex.split(~r/`([^`]+)`/, text, include_captures: true)
    |> Enum.map(fn part ->
      case Regex.run(~r/^`([^`]+)`$/, part) do
        [_, c] -> {:code, c}
        _ -> {:text, part}
      end
    end)
  end

  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
