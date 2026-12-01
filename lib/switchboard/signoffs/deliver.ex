defmodule Switchboard.Signoffs.Deliver do
  @moduledoc "Delivers Plane effects as the requester and sends the requester a bot notice."
  use Oban.Worker,
    queue: :signoffs,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:signoff_id, :event], states: :all]

  use Gettext, backend: SwitchboardWeb.Gettext

  import Ecto.Query

  alias Switchboard.{
    Controls,
    DocuSeal,
    Markdown,
    Plane,
    Repo,
    RocketChat,
    Scope,
    Signoffs,
    Upstreams
  }

  alias Switchboard.Signoffs.Signoff
  alias Switchboard.Tools.NotifyMe

  def new_for(%Signoff{id: id}, event) do
    opts = if event == "requested", do: [schedule_in: 30], else: []
    new(%{signoff_id: id, event: event}, opts)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"signoff_id" => id, "event" => event}}) do
    with {:ok, settings} <- DocuSeal.settings(),
         %Signoff{requested_by: %{}} = signoff <-
           Repo.get(Signoff, id) |> Repo.preload(:requested_by),
         true <- event == "requested" or event == signoff.status do
      if Controls.read_only?() do
        {:snooze, 300}
      else
        scope = Scope.for_user(signoff.requested_by, client_name: "sign-off")

        item = %{
          "id" => signoff.plane_item_id,
          "project" => signoff.plane_project_id,
          "_identifier" => signoff.task_id
        }

        plane = Upstreams.credential(scope, :plane)
        requested = requested_comment(signoff, plane, item, scope.user.locale)

        results =
          if event == "requested",
            do: [requested],
            else: [requested | resolution(signoff, scope, item, plane, settings.labels)]

        if Enum.any?(results, &match?({:retry, _}, &1)), do: {:snooze, 60}, else: :ok
      end
    else
      _ -> :ok
    end
  end

  defp requested_comment(%Signoff{submission_id: nil}, _plane, _item, _locale), do: :ok

  defp requested_comment(signoff, {:ok, cred}, item, locale),
    do: Signoffs.request_comment(signoff, cred, item, locale)

  defp requested_comment(signoff, {:error, reason}, _item, _locale),
    do: Signoffs.deliver_once(signoff, "request_comment", fn -> {:skip, reason} end)

  defp resolution(%{status: "expired"} = signoff, _scope, item, plane, labels),
    do: [apply_label(signoff, plane, item, labels)]

  defp resolution(signoff, scope, item, plane, labels) do
    comment =
      Signoffs.deliver_once(signoff, signoff.status <> "_comment", fn ->
        with_credential(plane, fn cred ->
          Gettext.with_locale(SwitchboardWeb.Gettext, scope.user.locale || "es", fn ->
            links =
              Enum.reject(
                [
                  {gettext("Signed PDF"), signoff.document_url},
                  {gettext("Audit log"), signoff.audit_log_url}
                ],
                fn {_label, url} -> is_nil(url) end
              )

            Plane.comment(cred, item, plane_message(signoff), links)
          end)
        end)
      end)

    label = apply_label(signoff, plane, item, labels)

    dm =
      Signoffs.deliver_once(signoff, signoff.status <> "_dm", fn ->
        notify_requester(scope, signoff)
      end)

    [comment, label, dm]
  end

  defp apply_label(signoff, plane, item, labels) do
    if name = labels[signoff.status] do
      Signoffs.deliver_once(signoff, signoff.status <> "_label", fn ->
        with_credential(plane, fn cred ->
          # Serialize label changes per task so an older version cannot replace a newer result.
          Repo.transact(fn ->
            Signoffs.lock_task("labels:" <> signoff.task_id)

            latest =
              Repo.one(
                from(s in Signoff,
                  where:
                    s.task_id == ^signoff.task_id and
                      s.status in ["signed", "changes_requested", "rejected", "expired"],
                  order_by: [desc: s.scope_version],
                  limit: 1,
                  select: {s.id, s.status}
                )
              )

            result =
              with true <- latest == {signoff.id, signoff.status} || {:skip, :newer_outcome},
                   {:ok, current} <- Plane.fresh_item(cred, signoff.task_id),
                   true <- current["id"] == item["id"] || {:skip, :task_changed} do
                Plane.set_outcome_label(cred, current, name, Map.values(labels))
              end

            {:ok, result}
          end)
          |> case do
            {:ok, result} -> result
            error -> error
          end
        end)
      end)
    else
      :ok
    end
  end

  defp with_credential({:ok, credential}, fun), do: fun.(credential)
  defp with_credential({:error, reason}, _fun), do: {:skip, reason}

  defp notify_requester(scope, signoff) do
    with {:ok, username} <- NotifyMe.recipient(scope) do
      message =
        Gettext.with_locale(SwitchboardWeb.Gettext, scope.user.locale || "es", fn ->
          NotifyMe.notice(scope, dm_message(signoff))
        end)

      case RocketChat.deliver(username, message) do
        :ok -> {:ok, :sent}
        {:error, {:not_sent, reason}} -> {:error, reason}
        {:error, {:unsure, _reason}} -> {:error, :unconfirmed}
      end
    else
      {:error, _message} -> {:skip, :no_recipient}
    end
  end

  defp plane_message(signoff) do
    headline =
      gettext("Sign-off for scope v%{version} was recorded as %{decision}.",
        version: signoff.scope_version,
        decision: decision_label(signoff)
      )

    if signoff.decision_comment,
      do:
        headline <>
          "\n\n" <>
          gettext("Signer comment") <>
          "\n" <>
          Markdown.truncate(signoff.decision_comment, 4_000),
      else: headline
  end

  defp decision_label(%{status: "signed"}), do: gettext("Approved")

  defp decision_label(%{status: "changes_requested", decision: "Approved with changes"}),
    do: gettext("Approved with changes")

  defp decision_label(%{status: "changes_requested"}), do: gettext("Changes requested")
  defp decision_label(%{status: "rejected", decision: "Declined"}), do: gettext("Declined")
  defp decision_label(%{status: "rejected"}), do: gettext("Rejected")
  defp decision_label(%{status: "cancelled"}), do: gettext("Cancelled")

  defp dm_message(signoff) do
    message =
      case signoff do
        %{status: "signed"} ->
          gettext("The requester approved the scope.")

        %{status: "changes_requested"} ->
          gettext("The signer requested changes to the scope.")

        %{status: "rejected", decision: "Declined"} ->
          gettext("The signer declined to sign the scope.")

        %{status: "rejected"} ->
          gettext("The signer rejected the scope.")

        %{status: "cancelled"} ->
          gettext("The signature request was cancelled.")
      end

    gettext("%{task}, scope v%{version}. %{message}\n%{url}",
      task: signoff.task_id,
      version: signoff.scope_version,
      message: message,
      url: signoff.task_url
    )
  end
end
