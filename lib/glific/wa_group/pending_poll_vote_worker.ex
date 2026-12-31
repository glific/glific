defmodule Glific.WAGroup.PendingPollVoteWorker do
  @moduledoc """
  Retries finding the poll a Maytapi poll vote refers to when the poll could not be matched yet.

  A vote can arrive before its poll can be matched by the id Maytapi sends. The job carries the
  vote's option, so once the poll is found its count is written before the full refresh is
  scheduled, and the vote survives even if that refresh fails. There is one pending job per poll
  and option; a newer vote for the same option replaces the waiting job's option, since its count
  is the latest. Each retry is scheduled as a new job after the next delay in `@retry_delays`;
  once they are used up the vote is recorded as skipped.
  """

  use Oban.Worker,
    queue: :wa_group,
    max_attempts: 3,
    # executing is left out so a running job can schedule its own next retry
    unique: [
      keys: [:msg_id, :organization_id, :option_name],
      states: [:available, :scheduled],
      period: :infinity
    ]

  alias Glific.{
    Communications.GroupMessage,
    Repo
  }

  @retry_delays [30, 120, 600]

  @doc """
  Schedules a lookup of the poll with the given WhatsApp or Maytapi message id for a vote
  """
  @spec enqueue(String.t(), any(), non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, any()}
  def enqueue(msg_id, option, org_id) do
    # only a new vote replaces a waiting job's option; a retry carries an older count
    insert_lookup(msg_id, option, org_id, 0, replace: [available: [:args], scheduled: [:args]])
  end

  @spec insert_lookup(String.t(), any(), non_neg_integer(), non_neg_integer(), Keyword.t()) ::
          {:ok, Oban.Job.t()} | {:error, any()}
  defp insert_lookup(msg_id, option, org_id, retry, opts \\ []) do
    %{
      msg_id: msg_id,
      option: option,
      option_name: option_name(option),
      organization_id: org_id,
      retry: retry
    }
    |> new([schedule_in: Enum.at(@retry_delays, retry)] ++ opts)
    |> Oban.insert()
  end

  @spec option_name(any()) :: String.t() | nil
  defp option_name(%{"name" => name}) when is_binary(name), do: name
  defp option_name(_option), do: nil

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok
  def perform(%Oban.Job{
        args: %{"msg_id" => msg_id, "organization_id" => org_id, "retry" => retry} = args
      }) do
    Repo.put_process_state(org_id)

    case GroupMessage.fetch_by_whatsapp_id(msg_id, org_id) do
      {:ok, poll} ->
        GroupMessage.apply_poll_vote(poll.id, args["option"], org_id)
        :ok

      {:error, :not_found} when retry + 1 < length(@retry_delays) ->
        {:ok, _job} = insert_lookup(msg_id, args["option"], org_id, retry + 1)
        :ok

      {:error, reason} ->
        GroupMessage.skip_poll_vote(reason, org_id)
    end
  end
end
