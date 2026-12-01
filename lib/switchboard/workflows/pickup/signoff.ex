defmodule Switchboard.Workflows.Pickup.Signoff do
  @moduledoc false

  import Switchboard.Tools.Support

  alias Switchboard.{Markdown, Signoffs}
  alias Switchboard.Signoffs.{Requester, Signoff}
  alias Switchboard.Tools.PlaneGetItem

  @wait " Continue with read-only preparation. Wait for current approval before starting work " <>
          "or offering In Progress. If the user explicitly asks to proceed anyway, continue " <>
          "with their request and get separate confirmation for each write."

  def review(scope, id, {:ok, item}, can_request?) do
    details = Signoffs.task_details(id, item)
    requester = details.requester

    case List.first(details.history) do
      nil ->
        unsigned(id, requester, can_request?)

      %Signoff{status: "sent"} = signoff ->
        pending(scope, id, signoff)

      %Signoff{status: "signed"} = signoff ->
        signed(scope, id, signoff, details.scope_hash, requester, can_request?)

      %Signoff{status: status} = signoff when status in ["changes_requested", "rejected"] ->
        decided(id, signoff)

      %Signoff{status: status} when status in ["expired", "cancelled"] ->
        renew(id, "The last signature request was #{status}.", requester, can_request?)
    end
  end

  def review(_scope, id, {:error, reason}, _can_request?) do
    step = "Tell the user the sign-off couldn't be checked because Plane didn't return the task."
    held(step, {:error, PlaneGetItem.item_problem(id, reason)}, false)
  end

  defp unsigned(id, {_name, _email} = requester, can_request?) do
    renew(id, "The scope is unsigned. No sign-off has been requested.", requester, can_request?)
  end

  defp unsigned(id, requester, can_request?) do
    step =
      "Tell the user the scope is unsigned and explain the requester issue in Sign-off. " <>
        requester_hint(can_request?) <> " Then continue with pickup."

    %{step: step, fact: {:ok, requester_fact(id, requester)}, wait?: false, request?: true}
  end

  defp pending(scope, id, signoff) do
    step = "Report who the signature is waiting on and since when, using the Sign-off facts."

    waiting =
      if signoff.submission_id,
        do: "Waiting for #{signer(signoff)} since",
        else: "Awaiting send confirmation for #{signer(signoff)} since"

    fact = "#{waiting} #{time(signoff.inserted_at, scope)} (scope v#{signoff.scope_version})."
    held(step, {:ok, untrusted(fact, "docuseal", item: id)}, false)
  end

  defp signed(scope, id, signoff, hash, requester, can_request?) do
    case Signoffs.scope_freshness(signoff, hash) do
      :current ->
        step =
          "Report the signer, date and scope version in one line and say the signature is current."

        fact =
          "Signed by #{signer(signoff)} on #{time(signoff.signed_at, scope)}, " <>
            "scope v#{signoff.scope_version}, current."

        %{
          step: step,
          fact: {:ok, untrusted(fact, "docuseal", item: id)},
          wait?: false,
          request?: false
        }

      :stale ->
        renew(
          id,
          "Scope changed after signing. The signature covers scope v#{signoff.scope_version}, " <>
            "so the updated scope needs a new signature.",
          requester,
          can_request?
        )

      _ ->
        renew(
          id,
          "Switchboard couldn't verify that the recorded approval covers the current scope.",
          requester,
          can_request?
        )
    end
  end

  defp decided(id, signoff) do
    step =
      "Show the decision and signer comment from Sign-off. Recommend updating the scope " <>
        "with the requester first."

    decision = signoff.decision || String.capitalize(String.replace(signoff.status, "_", " "))
    fact = "Decision for scope v#{signoff.scope_version} is #{decision}."

    comment =
      if signoff.decision_comment,
        do: "\n\nSigner comment\n" <> Markdown.truncate(signoff.decision_comment, 4_000)

    held(step, {:ok, untrusted(fact <> (comment || ""), "docuseal", item: id)}, false)
  end

  defp renew(id, summary, requester, can_request?) do
    step =
      "Start with the Sign-off facts. #{summary} " <>
        request_offer(id, requester, can_request?)

    fact = summary <> "\n\n" <> requester_fact(id, requester)
    held(String.trim_trailing(step), {:ok, fact}, true)
  end

  defp request_offer(_id, _requester, false), do: ""

  defp request_offer(id, {_name, _email}, true) do
    "Offer to send `request_signoff` for #{id} to the task requester. Show their name and " <>
      "email and the document details, and wait for the user's explicit OK before calling it."
  end

  defp request_offer(id, _requester, true) do
    requester_hint(true) <>
      " Offer to send a new `request_signoff` for #{id} once the user " <>
      "confirms who should sign and explicitly approves the request details."
  end

  defp requester_hint(can_request?) do
    "Suggest adding `Solicitante: Nombre <correo>` to the task description" <>
      if(can_request?, do: " or passing `signer_email` to `request_signoff`.", else: ".")
  end

  defp requester_fact(_id, nil), do: "No requester listed on the task."
  defp requester_fact(_id, :ambiguous), do: "The task lists different requester emails."

  defp requester_fact(id, requester) do
    "**Task requester (Solicitante)**\n\n" <>
      untrusted(Requester.format(requester), "plane", item: id)
  end

  defp signer(signoff), do: Requester.format({signoff.signer_name, signoff.signer_email})

  defp held(step, fact, request?),
    do: %{step: step <> @wait, fact: fact, wait?: true, request?: request?}
end
