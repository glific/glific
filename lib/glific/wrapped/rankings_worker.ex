defmodule Glific.Wrapped.RankingsWorker do
  @moduledoc """
  Queries an organization's Wrapped rankings from BigQuery and stores them, outside the request.

  Unique per organization and year for an hour in every state, so one run happens at a time and
  a failed run is retried at most hourly, by the next request after that. A single attempt keeps
  the org from being billed again for queries that already ran.
  """

  use Oban.Worker,
    queue: :bigquery,
    max_attempts: 1,
    unique: [
      fields: [:args],
      keys: [:organization_id, :year],
      period: 3600,
      states: [:available, :scheduled, :executing, :retryable, :completed, :discarded]
    ]

  alias Glific.{Repo, Wrapped}

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok | {:error, any()}
  def perform(%Oban.Job{args: %{"organization_id" => organization_id, "year" => year}}) do
    Repo.put_process_state(organization_id)
    Wrapped.store_bigquery_rankings(organization_id, year)
  end
end
