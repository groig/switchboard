defmodule Switchboard.Markdown do
  @moduledoc "Helpers for compact, model-friendly Markdown: table cells, caps, HTML to text."

  @doc "A table cell: one line, pipes escaped, capped."
  def cell(value, max \\ 80)
  def cell(nil, _max), do: "–"
  def cell("", _max), do: "–"

  def cell(value, max) do
    value
    |> to_string()
    |> String.replace(~r/\s+/u, " ")
    |> String.replace("|", "\\|")
    |> String.trim()
    |> truncate(max)
  end

  @doc "A Markdown table from a header list and rows (lists of cells, already formatted)."
  def table(headers, rows) do
    head = "| " <> Enum.join(headers, " | ") <> " |"
    sep = "|" <> String.duplicate("---|", length(headers))
    body = Enum.map(rows, &("| " <> Enum.join(&1, " | ") <> " |"))
    Enum.join([head, sep | body], "\n")
  end

  def truncate(s, max) do
    if String.length(s) > max, do: String.slice(s, 0, max - 1) <> "…", else: s
  end

  @doc """
  Caps a whole result, cutting at a line boundary and saying so. `hint` says how to get the
  rest (default: narrow the request).
  """
  def cap(text, max \\ 12_000, hint \\ "narrow the request for more") do
    if String.length(text) <= max do
      text
    else
      cut = String.slice(text, 0, max)
      cut = String.slice(cut, 0, cut |> :binary.matches("\n") |> List.last({max, 0}) |> elem(0))
      cut <> "\n\n… (truncated at #{max} characters; #{hint})"
    end
  end

  @doc """
  Plain text from Plane/Outline HTML (good enough for models; not a sanitizer).

  With `rich: true` (Plane work item text), tables become Markdown rows (`| a | b |`) instead of
  one cell per line, task-list items become `- [x]`/`- [ ]`, and numeric entities (`&#128512;`)
  are decoded. Without it the output stays as it was (sign-off scope text depends on it).
  """
  def html_to_text(html, opts \\ [])
  def html_to_text(nil, _opts), do: ""

  def html_to_text(html, opts) do
    html = if opts[:rich], do: rich(html), else: html

    html
    |> String.replace(~r/<br\s*\/?>/i, "\n")
    |> String.replace(~r/<\/(p|div|li|h\d|tr|blockquote|pre)>/i, "\n")
    |> String.replace(~r/<li[^>]*>/i, "- ")
    |> String.replace(~r/<[^>]+>/, "")
    |> unescape()
    |> String.replace(~r/[ \t]+\n/, "\n")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
    |> then(&if(opts[:rich], do: numeric_entities(&1), else: &1))
  end

  defp rich(html) do
    html
    |> String.replace(~r/<table\b[^>]*>.*?<\/table>/is, &table_text/1)
    |> String.replace(~r/<li\b[^>]*\bdata-checked\s*=\s*"true"[^>]*>/i, "<li>[x] ")
    |> String.replace(~r/<li\b[^>]*\bdata-checked\s*=\s*"false"[^>]*>/i, "<li>[ ] ")
  end

  # One Markdown row per <tr>, cells as one line each (pipes escaped); a separator after the first
  # row so models read it as a table. Placed in its own paragraph.
  defp table_text(table) do
    rows =
      for [row] <- Regex.scan(~r/<tr\b[^>]*>(.*?)<\/tr>/is, table, capture: :all_but_first) do
        for [c] <- Regex.scan(~r/<t[dh]\b[^>]*>(.*?)<\/t[dh]>/is, row, capture: :all_but_first) do
          c
          |> html_to_text(rich: true)
          |> String.replace(~r/\s+/u, " ")
          |> String.replace("|", "\\|")
          |> String.trim()
          |> reescape()
        end
      end

    case Enum.reject(rows, &(&1 == [])) do
      [] ->
        ""

      [head | body] ->
        sep = "|" <> String.duplicate("---|", length(head))
        lines = Enum.map([head | body], &("| " <> Enum.join(&1, " | ") <> " |"))
        "<p>" <> Enum.join(List.insert_at(lines, 1, sep), "<br>") <> "</p>"
    end
  end

  # Cell text goes back into the HTML that the outer pass unescapes once more.
  defp reescape(s),
    do:
      s
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp numeric_entities(s) do
    Regex.replace(~r/&#(?:x([0-9a-f]{1,6})|(\d{1,7}));/i, s, fn whole, hex, dec ->
      code = if hex != "", do: String.to_integer(hex, 16), else: String.to_integer(dec)

      if code in 1..0x10FFFF and code not in 0xD800..0xDFFF,
        do: <<code::utf8>>,
        else: whole
    end)
  end

  defp unescape(s) do
    s
    |> String.replace("&nbsp;", " ")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
  end

  @doc "A date (`2026-11-26`) from an ISO 8601 string or DateTime, or `–`."
  def date(nil), do: "–"
  def date(%DateTime{} = dt), do: Date.to_iso8601(DateTime.to_date(dt))
  def date(s) when is_binary(s), do: String.slice(s, 0, 10)

  @doc "A UTC timestamp to the minute: `2026-11-26 14:05 UTC`."
  def datetime(nil), do: "–"

  def datetime(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> datetime(dt)
      _ -> s
    end
  end

  def datetime(%DateTime{} = dt),
    do: Calendar.strftime(DateTime.shift_zone!(dt, "Etc/UTC"), "%Y-%m-%d %H:%M UTC")
end
