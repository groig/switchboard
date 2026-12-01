defmodule Switchboard.Signoffs.ScopeText do
  @moduledoc false

  alias Switchboard.Markdown

  @headings %{
    "summary" => "summary",
    "criteria" => "criteria",
    "acceptance criteria" => "criteria",
    "out of scope" => "out_of_scope",
    "risks" => "risks"
  }

  @doc """
  Canonical UTF-8 bytes: normalized title, two LF bytes, then normalized description.
  Prefer Plane's description_html to preserve link destinations and other markup in the
  frozen snapshot. Fall back to plain description if no HTML was returned. In each part,
  convert CRLF and CR to LF and strip spaces and tabs from the end of every line. Keep all
  other bytes, including blank lines. The digest is lowercase hexadecimal SHA-256.
  """
  def canonical(item) do
    normalize(item["name"] || "") <> "\n\n" <> normalize(description(item))
  end

  def hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  def readable(item), do: normalize(item["name"] || "") <> "\n\n" <> plain_description(item)

  def defaults(item) do
    {_, sections} =
      item
      |> plain_description()
      |> String.split("\n")
      |> Enum.reduce({"summary", %{}}, fn line, {section, sections} ->
        heading = line |> String.trim() |> String.trim_leading("#") |> String.trim()

        {label, content} =
          case String.split(heading, ":", parts: 2) do
            [label, content] -> {label, String.trim(content)}
            [label] -> {label, ""}
          end

        case @headings[String.downcase(label)] do
          nil -> {section, Map.update(sections, section, [line], &[line | &1])}
          key -> {key, Map.update(sections, key, [content], &[content | &1])}
        end
      end)

    Map.new(Map.values(@headings), fn key ->
      {key, sections |> Map.get(key, []) |> Enum.reverse() |> Enum.join("\n") |> String.trim()}
    end)
  end

  defp description(item), do: item["description_html"] || item["description"] || ""

  defp plain_description(%{"description_html" => html}) when is_binary(html),
    do: html |> normalize() |> Markdown.html_to_text()

  defp plain_description(item), do: normalize(description(item))

  defp normalize(text) do
    text |> String.replace(~r/\r\n?/, "\n") |> String.replace(~r/[ \t]+(?=\n|\z)/, "")
  end
end
