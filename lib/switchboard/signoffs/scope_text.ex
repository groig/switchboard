defmodule Switchboard.Signoffs.ScopeText do
  @moduledoc false
  use Gettext, backend: SwitchboardWeb.Gettext

  alias Switchboard.Markdown
  alias Switchboard.Signoffs.Requester

  @list_marker ~r/\A\h*(?:[-*+•]|\d+[.)])\h+/u

  @headings %{
    "criteria" => {"criteria", "en"},
    "acceptance criteria" => {"criteria", "en"},
    "criterios de aceptacion" => {"criteria", "es"},
    "out of scope" => {"out_of_scope", "en"},
    "fuera de alcance" => {"out_of_scope", "es"},
    "risks" => {"risks", "en"},
    "riesgos" => {"risks", "es"},
    "riesgos y efectos conocidos" => {"risks", "es"}
  }

  # PDF field budgets at 8 pt, in graphemes including the truncation marker.
  @field_budgets %{
    "title" => 120,
    "summary" => 600,
    "criteria" => 900,
    "out_of_scope" => 450,
    "risks" => 450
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

  @doc "Fitted document defaults and the language detected from the description's section labels."
  def document_defaults(item) do
    {_, sections, locale} =
      item
      |> document_description()
      |> String.split("\n")
      |> Enum.reject(&Requester.line?(String.replace(&1, @list_marker, "")))
      |> Enum.reduce({"summary", %{}, "en"}, &collect_line/2)

    fields =
      Map.new(~w(summary criteria out_of_scope risks), fn key ->
        {key, sections |> Map.get(key, []) |> section_text()}
      end)
      |> Map.put("title", String.trim(item["name"] || ""))

    {fit_fields(fields, locale), locale}
  end

  @doc "Fits the PDF text fields within their budgets, including any caller-supplied values."
  def fit_fields(fields, locale) do
    marker =
      Gettext.with_locale(SwitchboardWeb.Gettext, locale, fn ->
        gettext("… (full text in the task)")
      end)

    Map.new(fields, fn {key, text} ->
      max = Map.fetch!(@field_budgets, key)

      if String.length(text) > max do
        {key, String.trim_trailing(String.slice(text, 0, max - String.length(marker))) <> marker}
      else
        {key, text}
      end
    end)
  end

  defp collect_line(line, {section, sections, locale}) do
    line = String.trim(line)

    case section_heading(line) do
      {key, language, content} ->
        {key, add_line(sections, key, content), if(language == "es", do: "es", else: locale)}

      nil ->
        {section, add_line(sections, section, line), locale}
    end
  end

  defp section_heading(line) do
    heading = String.replace(line, ~r/\A\#{1,6}\h+/u, "")

    case String.split(heading, ":", parts: 2) do
      [label, content] -> heading_details(label, String.trim(content))
      [label] when heading != line -> heading_details(label, "")
      [_] -> nil
    end
  end

  defp heading_details(label, content) do
    label =
      label
      |> String.trim()
      |> String.downcase()
      |> String.normalize(:nfd)
      |> String.replace(~r/\p{M}/u, "")
      |> String.replace(~r/\h+/u, " ")

    case @headings[label] do
      {key, locale} -> {key, locale, content}
      nil -> nil
    end
  end

  defp add_line(sections, key, line) do
    line = String.replace(line, @list_marker, "- ")
    Map.update(sections, key, [line], &[line | &1])
  end

  defp section_text(lines) do
    lines
    |> Enum.reverse()
    |> Enum.join("\n")
    |> String.trim()
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.replace(~r/(^- [^\n]*)\n{2,}(?=- )/m, "\\1\n")
  end

  defp document_description(%{"description_html" => html}) when is_binary(html) do
    html
    |> normalize()
    |> String.replace(~r/(<li\b[^>]*>)\s*<(?:p|div)\b[^>]*>/iu, "\\1")
    |> String.replace(~r/<h[1-6]\b[^>]*>/iu, "\n# ")
    |> String.replace(~r/<(?:p|div|li|blockquote|tr)\b[^>]*>/iu, "\n\\0")
    |> Markdown.html_to_text()
  end

  defp document_description(item), do: plain_description(item)

  defp description(item), do: item["description_html"] || item["description"] || ""

  defp plain_description(%{"description_html" => html}) when is_binary(html),
    do: html |> normalize() |> Markdown.html_to_text()

  defp plain_description(item), do: normalize(description(item))

  defp normalize(text) do
    text |> String.replace(~r/\r\n?/, "\n") |> String.replace(~r/[ \t]+(?=\n|\z)/, "")
  end
end
