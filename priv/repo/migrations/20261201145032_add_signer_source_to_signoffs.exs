defmodule Switchboard.Repo.Migrations.AddSignerSourceToSignoffs do
  use Ecto.Migration

  def change do
    alter table(:signoffs) do
      add :signer_source, :string
    end
  end
end
