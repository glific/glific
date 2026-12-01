defmodule Glific.WAGroup.PendingPollVoteWorker do
  @moduledoc """
  Retries finding the poll a Maytapi poll vote refers to when the poll could not be matched yet.

  A vote can arrive before its poll can be matched by the id Maytapi sends. Once the poll is found,
  a refresh is scheduled, which stores every option's count and voters, so the vote itself does not
  need to be kept and one pending job per poll is enough. Each retry is scheduled as a new job
  after the next delay in `@retry_delays`; once they are used up the vote is recorded as skipped.
  """

  use Oban.Worker,
    queue: :wa_group,
    max_attempts: 3,
    # executing is left out so a running job can schedule its own next retry
    unique: [
      keys: [:msg_id, :organization_id],
      states: [:available, :scheduled],
      period: :infinity
    ]

  alias Glific.{
    Communications.GroupMessage,
    Repo,
    WAGroup.PollVoteRefreshWorker
  }

  @retry_delays [30, 120, 600]

  @doc """
  Schedules another lookup of the poll with the given WhatsApp or Maytapi message id
  """
  @spec enqueue(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Oban.Job.t()} | {:error, any()}
  def enqueue(msg_id, org_id, retry \\ 0) do
    %{msg_id: msg_id, organization_id: org_id, retry: retry}
    |> new(schedule_in: Enum.at(@retry_delays, retry))
    |> Oban.insert()
  end

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok
  def perform(%Oban.Job{
        args: %{"msg_id" => msg_id, "organization_id" => org_id, "retry" => retry}
      }) do
    Repo.put_process_state(org_id)

    case GroupMessage.fetch_by_whatsapp_id(msg_id, org_id) do
      {:ok, poll} ->
        {:ok, _job} = PollVoteRefreshWorker.enqueue(poll.id, org_id)
        :ok

      {:error, :not_found} when retry + 1 < length(@retry_delays) ->
        {:ok, _job} = enqueue(msg_id, org_id, retry + 1)
        :ok

      {:error, reason} ->
        GroupMessage.skip_poll_vote(reason, org_id)
    end
  end
end
