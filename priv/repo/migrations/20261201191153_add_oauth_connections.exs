defmodule Switchboard.Repo.Migrations.AddOauthConnections do
  use Ecto.Migration

  def change do
    alter table(:connections) do
      add :kind, :string, default: "personal", null: false
    end

    execute(
      "UPDATE connections SET kind = 'oauth' WHERE system IN ('forgejo', 'github')",
      "UPDATE connections SET kind = 'personal' WHERE system IN ('forgejo', 'github')"
    )

    create table(:connection_oauth_flows, primary_key: false) do
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :system, :string, primary_key: true
      add :digest, :binary, null: false
      add :expires_at, :utc_datetime, null: false
    end
  end
end
