defmodule Switchboard.Tools.ReadResult do
  @moduledoc """
  Monitoring reads share an envelope. Only generated metadata sits outside
  untrusted. The text fallback encodes the same object inside one trust block.
  """
  alias Switchboard.{Markdown, Untrusted}

  def result(source, data, issues \\ [], meta \\ %{}) do
    payload =
      Map.merge(meta, %{source: source, untrusted: data, partial: issues != [], issues: issues})

    json = Jason.encode!(payload, escape: :html_safe)

    if byte_size(json) <= 96_000 do
      {:ok, %{text: Untrusted.wrap(json, to_string(source)), structured: payload}}
    else
      {:error, "Result exceeds the byte limit. Retry with fewer items or a smaller page."}
    end
  end

  # Keep provider error bodies and transport details out of both formats.
  def issue(field, {:rate_limited, seconds}),
    do: %{field: field, reason: :rate_limited, wait_ms: seconds * 1_000}

  def issue(field, :rate_limited), do: %{field: field, reason: :rate_limited, wait_ms: nil}
  def issue(field, {:status, code}), do: %{field: field, reason: :http_error, status: code}
  def issue(field, {:sso, _}), do: issue(field, :sso_required)
  def issue(field, reason) when is_atom(reason), do: %{field: field, reason: reason}
  def issue(field, _), do: issue(field, :unavailable)

  def short(text, n) when is_binary(text), do: Markdown.truncate(text, n)
  def short(_, _), do: nil
end
