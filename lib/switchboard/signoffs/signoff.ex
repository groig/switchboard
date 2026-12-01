defmodule Switchboard.Signoffs.Signoff do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "signoffs" do
    field :task_id, :string
    field :task_project, :string
    field :plane_project_id, :string
    field :plane_item_id, :string
    field :task_url, :string
    belongs_to :requested_by, Switchboard.Accounts.User
    field :signer_email, :string, redact: true
    field :signer_name, :string, redact: true
    field :signer_source, Ecto.Enum, values: [:task, :explicit, :override]
    field :scope_version, :integer
    field :document_version, :integer
    field :scope_hash, :string
    field :scope_text, :string, redact: true
    field :submission_id, :integer
    field :status, :string, default: "sent"
    field :decision, :string
    field :decision_comment, :string, redact: true
    field :signed_at, :utc_datetime_usec
    field :resolved_at, :utc_datetime_usec
    field :document_url, :string, redact: true
    field :audit_log_url, :string, redact: true
    field :last_webhook_event_id, :string
    field :expires_at, :utc_datetime_usec
    field :checked_at, :utc_datetime_usec
    field :deliveries, :map, default: %{}

    timestamps(type: :utc_datetime_usec)
  end
end
