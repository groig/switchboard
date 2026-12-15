defmodule Switchboard.Tools.MailRender do
  @moduledoc "Plain text rendering for Microsoft Graph mail. Wrap every upstream field together."
  alias Switchboard.{Markdown, Untrusted}

  @body_limit 12_000
  def body_limit, do: @body_limit

  def search([]), do: "No matching messages."

  def search(messages) do
    messages |> Enum.map_join("\n\n", &summary/1) |> Untrusted.wrap("microsoft")
  end

  defp summary(message) do
    """
    id: #{message["id"]}
    Subject: #{message["subject"]}
    From: #{address(message["from"])}
    Received: #{message["receivedDateTime"]}
    Preview: #{Markdown.truncate(message["bodyPreview"] || "", 255)}
    hasAttachments: #{message["hasAttachments"]}
    webLink: #{message["webLink"]}
    """
    |> String.trim()
  end

  defp address(%{"emailAddress" => %{"address" => address, "name" => name}})
       when is_binary(name) and name != "",
       do: "#{name} <#{address}>"

  defp address(%{"emailAddress" => %{"address" => address}}), do: address
  defp address(_), do: ""

  def message(message, text) do
    headers =
      for %{"name" => name, "value" => value} <- message["internetMessageHeaders"] || [] do
        "#{name}: #{value}"
      end

    attachments =
      for %{"name" => name, "size" => size} <- message["attachments"] || [] do
        "- #{name} (#{size} bytes)"
      end

    body =
      if String.length(text) > @body_limit do
        String.slice(text, 0, @body_limit) <> "\n[Body truncated at #{@body_limit} characters]"
      else
        text
      end

    details =
      [
        {"Subject", message["subject"]},
        {"From", address(message["from"])},
        {"To", recipients(message["toRecipients"])},
        {"Cc", recipients(message["ccRecipients"])},
        {"Sent", message["sentDateTime"]},
        {"Received", message["receivedDateTime"]},
        {"webLink", message["webLink"]}
      ]
      |> Enum.reject(fn {_, value} -> value in [nil, ""] end)
      |> Enum.map(fn {field, value} -> "#{field}: #{value}" end)

    headers = Enum.join(headers, "\n") |> Markdown.cap(8000, "open the message for all headers")

    attachments =
      if message["attachments@odata.nextLink"],
        do: attachments ++ ["[More attachments in the original message]"],
        else: attachments

    """
    #{Enum.join(details ++ [headers], "\n") |> String.trim()}

    Attachments:
    #{if attachments == [], do: "None", else: Enum.join(attachments, "\n")}

    Body:
    #{body}
    """
    |> Untrusted.wrap("microsoft")
  end

  defp recipients(recipients), do: Enum.map_join(recipients || [], ", ", &address/1)

  # Ask Graph for text, but handle HTML responses without loading external resources.
  def plain_text(%{"contentType" => type, "content" => content})
      when is_binary(type) and is_binary(content) do
    case String.downcase(type) do
      "text" ->
        {:ok, content}

      "html" ->
        text =
          content
          |> LazyHTML.from_document(
            max_depth: 128,
            max_memory: 16_000_000,
            max_attributes: 256,
            timeout: 500
          )
          |> LazyHTML.to_tree()
          |> Enum.map(&visible/1)
          |> IO.iodata_to_binary()
          |> String.replace(~r/\n{3,}/, "\n\n")
          |> String.trim()

        {:ok, text}

      _ ->
        {:error, :unexpected_response}
    end
  rescue
    _ in [ArgumentError, ErlangError, RuntimeError] -> {:error, :too_large}
  end

  def plain_text(_), do: {:error, :unexpected_response}

  defp visible(text) when is_binary(text), do: text

  defp visible({tag, _, _})
       when tag in ~w(head script style img picture svg template iframe noscript), do: []

  defp visible({tag, _, nodes}) when tag in ~w(p br div li tr blockquote pre h1 h2 h3 h4 h5 h6),
    do: [Enum.map(nodes, &visible/1), "\n"]

  defp visible({tag, _, nodes}) when tag in ~w(td th), do: [Enum.map(nodes, &visible/1), "\t"]
  defp visible({_, _, nodes}), do: Enum.map(nodes, &visible/1)
  defp visible(_), do: []
end
