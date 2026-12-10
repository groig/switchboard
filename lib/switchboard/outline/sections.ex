defmodule Switchboard.Outline.Sections do
  @moduledoc """
  Pure Markdown edits for `docs_update`: find ATX headings (outside fenced code), and apply
  `append`, `replace_section`, `insert_before`, `insert_after` or `replace_all` to a document body.
  A section starts at its heading line and runs to the next heading of the same or a higher level
  (or the end). Heading text is matched exactly, including its level.
  """

  @type heading :: %{level: pos_integer, title: String.t(), line: non_neg_integer}

  @doc "Headings of a Markdown body, in order. Lines inside ``` or ~~~ fences are ignored."
  @spec headings(String.t()) :: [heading]
  def headings(text) do
    text
    |> lines()
    |> Enum.with_index()
    |> Enum.reduce({nil, []}, fn {line, i}, {fence, acc} ->
      case {fence, fence_marker(line)} do
        {nil, nil} -> {nil, acc ++ heading_at(line, i)}
        {nil, marker} -> {marker, acc}
        {open, marker} when marker == open -> {nil, acc}
        {open, _} -> {open, acc}
      end
    end)
    |> elem(1)
  end

  @doc "Parses a heading argument like `## Steps` into `{level, title}`."
  def parse_heading(arg) do
    case Regex.run(~r/^(\#{1,6})\s+(.+?)\s*\#*\s*$/, String.trim(arg)) do
      [_, hashes, title] -> {:ok, {String.length(hashes), String.trim(title)}}
      _ -> :error
    end
  end

  @doc """
  Applies an edit. Returns `{:ok, new_text}` or `{:error, message}` (heading missing, or found
  more than once; the message lists the headings found).
  """
  def apply_edit(text, "append", _heading, new), do: {:ok, text <> append(text, new)}

  def apply_edit(_text, "replace_all", _heading, new),
    do: {:ok, String.trim_trailing(new) <> "\n"}

  def apply_edit(text, mode, heading, new)
      when mode in ~w(replace_section insert_before insert_after) do
    with {:ok, h} <- locate(text, heading) do
      all = lines(text)
      stop = section_end(text, h)
      before = Enum.take(all, h.line)
      section = Enum.slice(all, h.line, stop - h.line)
      after_ = Enum.drop(all, stop)
      add = lines(String.trim_trailing(new))

      parts =
        case mode do
          "replace_section" -> [before, add ++ [""], after_]
          "insert_before" -> [before, add ++ [""], section, after_]
          "insert_after" -> [before, trim_end(section) ++ [""], add ++ [""], after_]
        end

      {:ok,
       parts |> Enum.concat() |> Enum.join("\n") |> String.trim_trailing() |> Kernel.<>("\n")}
    end
  end

  @doc "How `new` is joined at the end of `text` for `append` (Outline concatenates)."
  def append(text, new) do
    sep =
      if text == "" or String.ends_with?(text, "\n\n"),
        do: "",
        else: if(String.ends_with?(text, "\n"), do: "\n", else: "\n\n")

    sep <> String.trim_trailing(new) <> "\n"
  end

  defp trim_end(lines),
    do: lines |> Enum.reverse() |> Enum.drop_while(&(String.trim(&1) == "")) |> Enum.reverse()

  defp locate(text, heading) do
    with {:ok, {level, title}} <- parse_heading(heading) |> or_error() do
      found = headings(text)

      case Enum.filter(found, &(&1.level == level and &1.title == title)) do
        [h] ->
          {:ok, h}

        [] ->
          {:error,
           "No heading #{String.duplicate("#", level)} #{title} in the document. " <>
             listing(found)}

        many ->
          {:error,
           "The heading #{String.duplicate("#", level)} #{title} appears #{length(many)} times, so it is ambiguous; nothing can be changed there. " <>
             listing(found)}
      end
    end
  end

  defp or_error(:error),
    do: {:error, "`heading` must be a Markdown heading with its level, like `## Steps`."}

  defp or_error(ok), do: ok

  defp listing([]), do: "The document has no headings."

  defp listing(found),
    do:
      "Headings found: " <>
        Enum.map_join(found, "; ", &"#{String.duplicate("#", &1.level)} #{&1.title}")

  # Line index where the section starting at `h` stops (exclusive).
  defp section_end(text, h) do
    total = length(lines(text))

    case Enum.find(headings(text), &(&1.line > h.line and &1.level <= h.level)) do
      nil -> total
      next -> next.line
    end
  end

  defp lines(text),
    do: text |> String.replace("\r\n", "\n") |> String.trim_trailing("\n") |> String.split("\n")

  defp fence_marker(line) do
    case Regex.run(~r/^\s{0,3}(```+|~~~+)/, line) do
      [_, m] -> String.first(m)
      _ -> nil
    end
  end

  defp heading_at(line, i) do
    case Regex.run(~r/^ {0,3}(\#{1,6})[ \t]+(.+?)[ \t]*\#*[ \t]*$/, line) do
      [_, hashes, title] -> [%{level: String.length(hashes), title: String.trim(title), line: i}]
      _ -> []
    end
  end
end
