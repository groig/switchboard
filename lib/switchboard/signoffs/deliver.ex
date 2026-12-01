defmodule Switchboard.Signoffs.Deliver do
  @moduledoc "Delivers each Plane or Rocket.Chat effect once, with the sign-off requester's keys."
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
        requested = requested_comment(signoff, plane, item)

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

  defp requested_comment(%Signoff{submission_id: nil}, _plane, _item), do: :ok

  defp requested_comment(signoff, {:ok, cred}, item),
    do: Signoffs.request_comment(signoff, cred, item)

  defp requested_comment(signoff, {:error, reason}, _item),
    do: Signoffs.deliver_once(signoff, "request_comment", fn -> {:skip, reason} end)

  defp resolution(%{status: "expired"} = signoff, _scope, item, plane, labels),
    do: [apply_label(signoff, plane, item, labels)]

  defp resolution(signoff, scope, item, plane, labels) do
    comment =
      Signoffs.deliver_once(signoff, signoff.status <> "_comment", fn ->
        with_credential(plane, fn cred ->
          links =
            Enum.reject(
              [{"Signed PDF", signoff.document_url}, {"Audit log", signoff.audit_log_url}],
              fn {_label, url} -> is_nil(url) end
            )

          Plane.comment(cred, item, plane_message(signoff), links)
        end)
      end)

    label = apply_label(signoff, plane, item, labels)

    dm =
      Signoffs.deliver_once(signoff, signoff.status <> "_dm", fn ->
        with_credential(Upstreams.credential(scope, :rocketchat), fn cred ->
          Gettext.with_locale(SwitchboardWeb.Gettext, scope.user.locale || "en", fn ->
            RocketChat.post_to_self(cred, dm_message(signoff))
          end)
        end)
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

  defp plane_message(signoff) do
    headline =
      "Sign-off for scope v#{signoff.scope_version}: #{signoff.decision || signoff.status}."

    if signoff.decision_comment,
      do:
        headline <> "\n\nSigner comment: " <> Markdown.truncate(signoff.decision_comment, 4_000),
      else: headline
  end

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
