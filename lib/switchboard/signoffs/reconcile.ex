defmodule Switchboard.Signoffs.Reconcile do
  @moduledoc "Queues a bounded batch of pending sign-offs, least recently checked first."
  use Oban.Worker, queue: :signoffs, max_attempts: 3

  import Ecto.Query

  alias Switchboard.{Repo, Signoffs}
  alias Switchboard.Signoffs.{Refresh, Signoff}

  @batch_size 100

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Signoffs.enabled?() do
      Repo.transact(fn ->
        now = DateTime.utc_now()

        pending =
          Repo.all(
            from(s in Signoff,
              where: s.status == "sent",
              order_by: [asc_nulls_first: s.checked_at, asc: s.inserted_at, asc: s.id],
              limit: @batch_size,
              lock: "FOR UPDATE SKIP LOCKED",
              select: s.id
            )
          )

        from(s in Signoff, where: s.id in ^pending)
        |> Repo.update_all(set: [checked_at: now])

        for id <- pending do
          Oban.insert!(
            Refresh.new(%{signoff_id: id},
              unique: [period: 300, keys: [:signoff_id], states: :incomplete]
            )
          )
        end

        {:ok, length(pending)}
      end)
    end

    :ok
  end
end
