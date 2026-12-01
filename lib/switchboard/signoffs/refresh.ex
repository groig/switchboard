defmodule Switchboard.Signoffs.Refresh do
  @moduledoc "Fetches the authoritative submission for a webhook or reconciliation check."
  use Oban.Worker, queue: :signoffs, max_attempts: 5

  import Ecto.Query

  alias Switchboard.{DocuSeal, Plane, Repo, Signoffs}
  alias Switchboard.Signoffs.{Deliver, Signoff, Submission}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case DocuSeal.settings() do
      {:ok, settings} -> refresh(args, settings)
      {:error, :not_configured} -> :ok
    end
  end

  defp refresh(%{"submission_id" => id} = args, settings) do
    fetch_and_apply(id, args["event_id"], settings)
  end

  defp refresh(%{"signoff_id" => id}, settings) do
    case Repo.get(Signoff, id) do
      %Signoff{status: "sent"} = signoff ->
        case submission_id(signoff, settings) do
          {:ok, submission_id} ->
            case fetch_and_apply(submission_id, nil, settings) do
              {:error, :not_found} -> settle_missing(signoff)
              result -> result
            end

          {:error, :not_found} ->
            settle_missing(signoff)

          error ->
            error
        end

      _ ->
        :ok
    end
  end

  defp submission_id(%Signoff{submission_id: id}, _settings) when is_integer(id), do: {:ok, id}

  defp submission_id(signoff, settings),
    do: DocuSeal.find_submission(settings, Signoffs.external_id(signoff))

  defp fetch_and_apply(id, event_id, settings) do
    with {:ok, %{"template" => %{"id" => template_id}} = submission} <- DocuSeal.submission(id),
         true <- template_id == settings.template_id,
         {:ok, signer, fields} <- Submission.fields(submission, settings.field_map) do
      apply_submission(submission, signer, fields, event_id, settings.expiry_days)
    else
      false -> :ok
      {:ok, _} -> {:error, :invalid_submission}
      error -> error
    end
  end

  defp apply_submission(submission, signer, fields, event_id, expiry_days) do
    id = submission["id"]
    now = DateTime.utc_now()

    Repo.transact(fn ->
      case find_signoff(id, signer) do
        %Signoff{} = signoff ->
          update_existing(signoff, submission, signer, fields, event_id, now)

        nil ->
          import_manual(submission, signer, fields, event_id, expiry_days, now)
      end
    end)
    |> Signoffs.broadcast_result()
  end

  defp find_signoff(submission_id, signer) do
    query = from(s in Signoff, where: s.submission_id == ^submission_id, lock: "FOR UPDATE")

    Repo.one(query) ||
      case signer["external_id"] do
        "switchboard-signoff:" <> id ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} ->
              Repo.one(from(s in Signoff, where: s.id == ^uuid, lock: "FOR UPDATE"))

            :error ->
              nil
          end

        _ ->
          nil
      end
  end

  defp update_existing(signoff, submission, signer, fields, event_id, now) do
    with true <-
           signoff.submission_id in [nil, submission["id"]] ||
             {:error, :unexpected_submission_id},
         {:ok, outcome} <- Submission.outcome(submission, signer, fields, signoff.expires_at, now),
         :ok <- check_binding(signoff, signer, fields, outcome) do
      changes =
        if transition?(signoff, outcome),
          do: outcome,
          else: %{}

      attached? = is_nil(signoff.submission_id)

      changes =
        changes
        |> manual_binding(signoff, fields)
        |> Map.put(:submission_id, submission["id"])
        |> Map.put(:checked_at, now)
        |> put_event(event_id)

      updated = signoff |> Ecto.Changeset.change(changes) |> Repo.update!()

      if updated.requested_by_id && attached?, do: enqueue(updated, "requested")

      if updated.requested_by_id && updated.status != signoff.status,
        do: enqueue(updated, updated.status)

      {:ok, updated}
    end
  end

  # Existing manual submissions carry only the evidence available in DocuSeal. The live
  # Plane task cannot supply a historical hash or snapshot for them.
  defp import_manual(submission, signer, fields, event_id, expiry_days, now) do
    with {:ok, task_id} <- Signoffs.task_id(fields["task_id"]),
         expires_at <- manual_expiry(submission, expiry_days, now),
         {:ok, outcome} <- Submission.outcome(submission, signer, fields, expires_at, now) do
      Signoffs.lock_task(task_id)

      case find_signoff(submission["id"], signer) do
        nil ->
          attrs =
            Map.merge(outcome, %{
              task_id: task_id,
              task_project: Signoffs.task_project(task_id),
              task_url: Plane.browse_url(task_id),
              signer_email: signer["email"],
              signer_name: Submission.text(signer["name"]),
              scope_version: Signoffs.next_version(task_id),
              document_version: Submission.document_version(fields["version"]),
              scope_hash: Submission.scope_hash(fields["hash"]),
              submission_id: submission["id"],
              last_webhook_event_id: event_id,
              expires_at: expires_at,
              checked_at: now
            })

          {:ok, Repo.insert!(struct!(Signoff, attrs))}

        signoff ->
          update_existing(signoff, submission, signer, fields, event_id, now)
      end
    else
      {:error, :invalid_task} -> {:ok, :ignored}
      error -> error
    end
  end

  defp check_binding(%{scope_text: nil}, _signer, _fields, _outcome), do: :ok

  defp check_binding(signoff, signer, fields, %{signed_at: %DateTime{}}) do
    if Signoffs.task_id(fields["task_id"]) == {:ok, signoff.task_id} and
         String.downcase(signer["email"]) == String.downcase(signoff.signer_email) and
         Submission.scope_hash(fields["hash"]) == signoff.scope_hash and
         Submission.document_version(fields["version"]) == signoff.scope_version do
      :ok
    else
      {:error, :scope_binding_mismatch}
    end
  end

  defp check_binding(_signoff, _signer, _fields, _outcome), do: :ok

  defp manual_binding(%{signed_at: %DateTime{}} = changes, %{scope_text: nil}, fields) do
    Map.merge(changes, %{
      scope_hash: Submission.scope_hash(fields["hash"]),
      document_version: Submission.document_version(fields["version"])
    })
  end

  defp manual_binding(changes, _signoff, _fields), do: changes

  defp transition?(%{status: "sent"}, _outcome), do: true

  # An older response or a racing expiry check can't overwrite a recorded decision.
  # A completed document timestamped before the deadline can supersede local expiry.
  defp transition?(%{status: "expired", expires_at: deadline}, %{signed_at: signed_at}),
    do: DateTime.compare(signed_at, deadline) != :gt

  defp transition?(_signoff, _outcome), do: false

  defp manual_expiry(submission, days, now) do
    deadline = DateTime.add(Submission.timestamp(submission["created_at"]) || now, days, :day)

    case Submission.timestamp(submission["expire_at"]) do
      %DateTime{} = earlier -> Enum.min([earlier, deadline], DateTime)
      nil -> deadline
    end
  end

  defp put_event(changes, nil), do: changes
  defp put_event(changes, event), do: Map.put(changes, :last_webhook_event_id, event)

  defp settle_missing(%Signoff{id: id, submission_id: expected_id}) do
    Repo.transact(fn ->
      signoff = Repo.one(from(s in Signoff, where: s.id == ^id, lock: "FOR UPDATE"))
      now = DateTime.utc_now()

      case signoff do
        %Signoff{status: "sent", submission_id: ^expected_id, expires_at: deadline} ->
          if DateTime.compare(now, deadline) != :lt do
            updated =
              signoff
              |> Ecto.Changeset.change(status: "expired", resolved_at: now)
              |> Repo.update!()

            if updated.requested_by_id, do: enqueue(updated, "expired")
            {:ok, updated}
          else
            {:ok, :pending}
          end

        _ ->
          {:ok, :ignored}
      end
    end)
    |> Signoffs.broadcast_result()
  end

  defp enqueue(signoff, event), do: Oban.insert!(Deliver.new_for(signoff, event))
end
