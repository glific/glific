defmodule Glific.WAGroup.PollVoteRefreshWorker do
  @moduledoc """
  Refreshes a group poll's options, vote counts and voters from Maytapi's `getMessage`.

  A `pollVoteUpdate` webhook only carries the option whose count changed and no voter list, so
  after votes arrive the whole poll is fetched once. Jobs are unique per poll while they wait, so a
  burst of votes on the same poll is refreshed by a single call.
  """

  use Oban.Worker,
    queue: :wa_group,
    max_attempts: 3,
    unique: [
      keys: [:wa_message_id, :organization_id],
      states: [:available, :scheduled],
      period: :infinity
    ]

  alias Glific.{
    Communications.GroupMessage,
    Repo
  }

  @refresh_delay 10
  # retrying these would only repeat the same answer, so the job stops at the first one
  @final_errors [:not_found, :missing_managed_phone, :missing_poll_options]

  @doc """
  Schedules a refresh of the given poll, unless one is already waiting
  """
  @spec enqueue(non_neg_integer(), non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, any()}
  def enqueue(wa_message_id, org_id) do
    %{wa_message_id: wa_message_id, organization_id: org_id}
    |> new(schedule_in: @refresh_delay)
    |> Oban.insert()
  end

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok | {:error, any()} | {:cancel, any()}
  def perform(%Oban.Job{args: %{"wa_message_id" => wa_message_id, "organization_id" => org_id}}) do
    Repo.put_process_state(org_id)

    case GroupMessage.refresh_poll(wa_message_id, org_id) do
      {:ok, _poll} -> :ok
      {:error, reason} when reason in @final_errors -> {:cancel, reason}
      {:error, {:rejected, _message} = reason} -> {:cancel, reason}
      {:error, [_schema, "Resource not found"]} -> {:cancel, :not_found}
      {:error, _reason} = error -> error
    end
  end
end
