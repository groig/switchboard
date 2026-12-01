defmodule Switchboard.Signoffs.Submission do
  @moduledoc false

  alias Switchboard.DocuSeal

  def fields(submission, field_map) do
    case submission["submitters"] do
      [%{"email" => email} = signer] when is_binary(email) and byte_size(email) in 1..254 ->
        values =
          for %{"field" => name, "value" => value} <- signer["values"] || [],
              into: %{},
              do: {name, value}

        fields = Map.new(field_map, fn {key, name} -> {key, values[name]} end)
        {:ok, signer, fields}

      _ ->
        {:error, :invalid_submitter}
    end
  end

  def outcome(submission, signer, fields, expires_at, now) do
    result =
      case submission["status"] do
        "completed" ->
          completed(submission, signer, fields)

        "declined" ->
          {:ok,
           %{
             status: "rejected",
             decision: "Declined",
             decision_comment: decline_reason(submission)
           }}

        "expired" ->
          {:ok, %{status: "expired"}}

        "pending" ->
          cond do
            submission["archived_at"] -> {:ok, %{status: "cancelled"}}
            DateTime.compare(now, expires_at) != :lt -> {:ok, %{status: "expired"}}
            true -> {:ok, %{status: "sent"}}
          end

        _ ->
          {:error, :unexpected_status}
      end

    case result do
      {:ok, %{status: "sent"}} ->
        result

      {:ok, outcome} ->
        resolved_at = outcome[:signed_at] || timestamp(signer["declined_at"]) || now
        {:ok, Map.put(outcome, :resolved_at, resolved_at)}

      error ->
        error
    end
  end

  def document_version(value) do
    case DocuSeal.positive_id(value) do
      {:ok, version} -> version
      _ -> nil
    end
  end

  def scope_hash(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()
    if value =~ ~r/\A[a-f0-9]{64}\z/, do: value
  end

  def scope_hash(_), do: nil

  def timestamp(value) do
    case Ecto.Type.cast(:utc_datetime_usec, value) do
      {:ok, date} -> date
      :error -> nil
    end
  end

  defp completed(submission, signer, fields) do
    with {status, decision} <- decision(fields["decision"]),
         %DateTime{} = signed_at <-
           timestamp(submission["completed_at"] || signer["completed_at"]) do
      {:ok,
       %{
         status: status,
         decision: decision,
         signed_at: signed_at,
         decision_comment: text(fields["decision_comment"]),
         document_url:
           first_document(submission["documents"]) || first_document(signer["documents"]) ||
             http_url(submission["combined_document_url"]),
         audit_log_url: http_url(submission["audit_log_url"])
       }}
    else
      _ -> {:error, :invalid_completed_submission}
    end
  end

  defp decision(value) when is_binary(value) do
    normalized =
      value
      |> String.trim()
      |> String.downcase()
      |> String.normalize(:nfd)
      |> String.replace(~r/\p{M}/u, "")

    case normalized do
      label when label in ["approved", "aprobado"] ->
        {"signed", "Approved"}

      label when label in ["approved with changes", "aprobado con cambios"] ->
        {"changes_requested", "Approved with changes"}

      label when label in ["changes requested", "cambios solicitados"] ->
        {"changes_requested", "Changes requested"}

      label when label in ["rejected", "rechazado"] ->
        {"rejected", "Rejected"}

      _ ->
        nil
    end
  end

  defp decision([value]), do: decision(value)
  defp decision(_), do: nil

  defp decline_reason(submission) do
    Enum.find_value(submission["submission_events"] || [], fn
      %{"event_type" => "decline_form", "data" => %{"reason" => reason}} -> text(reason)
      _ -> nil
    end)
  end

  def text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  def text(_), do: nil

  defp first_document(documents) when is_list(documents) do
    Enum.find_value(documents, fn
      %{"url" => url} -> http_url(url)
      _ -> nil
    end)
  end

  defp first_document(_), do: nil

  defp http_url(value) when is_binary(value) do
    with false <- String.match?(value, ~r/[\s<>\p{Cc}]/u),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.new(value) do
      value
    else
      _ -> nil
    end
  end

  defp http_url(_), do: nil
end
