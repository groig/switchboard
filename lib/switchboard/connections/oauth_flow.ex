defmodule Switchboard.Connections.OAuthFlow do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Query

  alias Switchboard.Repo

  @ttl 600
  @primary_key false
  schema "connection_oauth_flows" do
    field :user_id, :binary_id, primary_key: true
    field :system, :string, primary_key: true
    field :digest, :binary
    field :expires_at, :utc_datetime
  end

  def ttl, do: @ttl

  def begin(user_id, system) do
    state = random()
    verifier = random()

    Repo.insert!(
      %__MODULE__{
        user_id: user_id,
        system: system,
        digest: digest(state),
        expires_at: DateTime.add(DateTime.utc_now(:second), @ttl)
      },
      conflict_target: [:user_id, :system],
      on_conflict: {:replace, [:digest, :expires_at]}
    )

    {state, verifier}
  end

  def consume(user_id, system, state) do
    now = DateTime.utc_now(:second)
    digest = digest(state)

    {count, _} =
      Repo.delete_all(
        from f in __MODULE__,
          where:
            f.user_id == ^user_id and f.system == ^system and f.digest == ^digest and
              f.expires_at > ^now
      )

    count == 1
  end

  defp random, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  defp digest(state), do: :crypto.hash(:sha256, state)
end
