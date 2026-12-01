defmodule Switchboard.Signoffs.Requester do
  @moduledoc false

  alias Switchboard.Markdown

  @labels ~w(Solicitante Requester)
  @line ~r/^\h*(?:#{Enum.join(@labels, "|")}):\h*(.*)$/imu
  @address ~S/[^\s@<>,;:]+@[^\s@<>,;:]+\.[^\s@<>,;:]+/
  @named ~r/\A([^<>]*)<\h*(#{@address})\h*>\z/u
  @bare ~r/\A#{@address}\z/u
  # Plane can autolink the address inside an existing pair of escaped angle brackets.
  @mailto ~r/(&lt;\h*)?<a\b[^>]*?\shref\s*=\s*(?:"mailto:([^"]*)"|'mailto:([^']*)'|mailto:([^\s>]+))[^>]*>(.*?)<\/a\s*>(?(1)\h*&gt;)/isu

  def from_item(%{"description_html" => html}) when is_binary(html) do
    html
    |> String.replace(~r/<!--.*?-->|<(script|style)\b[^>]*>.*?<\/\1\s*>/isu, "")
    |> String.replace(~r/<(#{@address})>/u, "&lt;\\1&gt;")
    |> expand_mailto()
    |> String.replace(~r/<(?:p|div|li|h[1-6]|blockquote|pre|tr|br)\b[^>]*>/iu, "\n")
    |> Markdown.html_to_text()
    |> parse()
  end

  def from_item(%{"description" => text}) when is_binary(text), do: parse(text)
  def from_item(_), do: nil

  def line?(line), do: Regex.match?(@line, line)

  def format({nil, email}), do: email
  def format({name, email}), do: "#{name} <#{email}>"

  def differs?({_name, requester_email}, email),
    do: String.downcase(requester_email) != String.downcase(email)

  def differs?(_requester, _email), do: false

  defp expand_mailto(html) do
    Regex.replace(@mailto, html, fn link, brackets, double, single, unquoted, label ->
      email =
        [double, single, unquoted]
        |> Enum.join()
        |> Markdown.html_to_text()
        |> String.split("?", parts: 2)
        |> hd()
        |> URI.decode()

      if String.valid?(email) and email =~ @bare do
        name = Markdown.html_to_text(label)
        name = if brackets != "" or String.contains?(name, ["@", "<", ">"]), do: "", else: name
        format({name, email}) |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
      else
        link
      end
    end)
  end

  defp parse(text) do
    matches =
      @line
      |> Regex.scan(String.replace(text, ~r/\r\n?/, "\n"), capture: :all_but_first)
      |> Enum.flat_map(fn [value] ->
        value = String.trim(value)

        case Regex.run(@named, value, capture: :all_but_first) do
          [name, email] -> [{name |> String.trim() |> empty_to_nil(), email}]
          nil -> if value =~ @bare, do: [{nil, value}], else: []
        end
      end)
      |> Enum.group_by(fn {_name, email} -> String.downcase(email) end)

    case Map.values(matches) do
      [] -> nil
      [requesters] -> Enum.find(requesters, hd(requesters), fn {name, _email} -> name end)
      _ -> :ambiguous
    end
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value
end
