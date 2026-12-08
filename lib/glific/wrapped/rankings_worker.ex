defmodule Glific.Wrapped.RankingsWorker do
  @moduledoc """
  Queries an organization's Wrapped rankings from BigQuery and stores them, outside the request.

  Unique per organization and year while queued or running, so one run happens at a time. A
  single attempt keeps the org from being billed again for queries that already ran; a failure
  is recorded by `Glific.Wrapped`, which waits an hour before queueing another run.
  """

  use Oban.Worker,
    queue: :bigquery,
    max_attempts: 1,
    unique: [
      fields: [:args],
      keys: [:organization_id, :year],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Glific.{Repo, Wrapped}

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok | {:error, any()}
  def perform(%Oban.Job{args: %{"organization_id" => organization_id, "year" => year}}) do
    Repo.put_process_state(organization_id)
    Wrapped.store_bigquery_rankings(organization_id, year)
  end
end
