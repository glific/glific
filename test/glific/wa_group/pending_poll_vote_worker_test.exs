defmodule Glific.WAGroup.PendingPollVoteWorkerTest do
  use Glific.DataCase
  use Oban.Testing, repo: Glific.Repo, prefix: "global"

  alias Glific.{
    Communications.GroupMessage,
    Fixtures,
    WAGroup.PendingPollVoteWorker,
    WAGroup.PollVoteRefreshWorker
  }

  @poll_api_id "c41b7e10-c710-11ee-a8e7-5fbaaf152c1d"
  @unknown_poll_id "true_120363238104@g.us_3EB0UNKNOWNPOLL00000_917834811114@c.us"

  defp vote(msg_id),
    do: %{"msgId" => msg_id, "option" => %{"id" => 0, "name" => "Option A", "votes" => 1}}

  defp lookup_args(organization_id, msg_id, retry),
    do: %{msg_id: msg_id, organization_id: organization_id, retry: retry}

  test "a vote for a poll that cannot be matched yet schedules a lookup",
       %{organization_id: organization_id} do
    assert {:error, :not_found} =
             GroupMessage.receive_poll_vote(vote(@unknown_poll_id), organization_id)

    assert_enqueued(
      worker: PendingPollVoteWorker,
      args: lookup_args(organization_id, @unknown_poll_id, 0)
    )
  end

  test "votes for the same unmatched poll share one pending lookup",
       %{organization_id: organization_id} do
    GroupMessage.receive_poll_vote(vote(@unknown_poll_id), organization_id)
    GroupMessage.receive_poll_vote(vote(@unknown_poll_id), organization_id)

    assert [_job] = all_enqueued(worker: PendingPollVoteWorker)
  end

  test "schedules a refresh of the poll once it is found", %{organization_id: organization_id} do
    poll =
      Fixtures.wa_message_fixture(%{
        organization_id: organization_id,
        flow: :outbound,
        type: :poll,
        bsp_id: @poll_api_id
      })

    assert :ok =
             perform_job(PendingPollVoteWorker, lookup_args(organization_id, @poll_api_id, 0))

    assert_enqueued(
      worker: PollVoteRefreshWorker,
      args: %{wa_message_id: poll.id, organization_id: organization_id}
    )
  end

  test "schedules the next lookup while the poll is still missing",
       %{organization_id: organization_id} do
    assert :ok =
             perform_job(PendingPollVoteWorker, lookup_args(organization_id, @unknown_poll_id, 0))

    assert_enqueued(
      worker: PendingPollVoteWorker,
      args: lookup_args(organization_id, @unknown_poll_id, 1)
    )
  end

  test "gives up after the last lookup", %{organization_id: organization_id} do
    assert :ok =
             perform_job(PendingPollVoteWorker, lookup_args(organization_id, @unknown_poll_id, 2))

    refute_enqueued(worker: PendingPollVoteWorker)
    refute_enqueued(worker: PollVoteRefreshWorker)
  end
end
