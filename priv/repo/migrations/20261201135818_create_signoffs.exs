defmodule Switchboard.Repo.Migrations.CreateSignoffs do
  use Ecto.Migration

  def change do
    create table(:signoffs, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :task_id, :string, null: false
      add :task_project, :string, null: false
      add :plane_project_id, :string
      add :plane_item_id, :string
      add :task_url, :text, null: false
      add :requested_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :signer_email, :string, null: false
      add :signer_name, :text
      add :scope_version, :integer, null: false
      add :document_version, :bigint
      add :scope_hash, :string
      add :scope_text, :text
      add :submission_id, :bigint
      add :status, :string, null: false, default: "sent"
      add :decision, :string
      add :decision_comment, :text
      add :signed_at, :utc_datetime_usec
      add :resolved_at, :utc_datetime_usec
      add :document_url, :text
      add :audit_log_url, :text
      add :last_webhook_event_id, :string
      add :expires_at, :utc_datetime_usec, null: false
      add :checked_at, :utc_datetime_usec
      add :deliveries, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:signoffs, [:task_id, :scope_version])
    create unique_index(:signoffs, [:submission_id])

    create unique_index(:signoffs, [:task_id, :scope_hash],
             where: "status = 'sent' AND requested_by_id IS NOT NULL",
             name: :signoffs_one_pending_request_per_scope
           )

    create index(:signoffs, [:requested_by_id, :inserted_at])
    create index(:signoffs, [:checked_at, :inserted_at], where: "status = 'sent'")

    create constraint(:signoffs, :signoffs_status,
             check:
               "status IN ('sent', 'signed', 'changes_requested', 'rejected', 'expired', 'cancelled')"
           )
  end
end
