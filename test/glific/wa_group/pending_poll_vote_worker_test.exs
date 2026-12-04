defmodule Glific.WAGroup.PendingPollVoteWorkerTest do
  use Glific.DataCase
  use Oban.Testing, repo: Glific.Repo, prefix: "global"

  alias Glific.{
    Communications.GroupMessage,
    Fixtures,
    WAGroup.PendingPollVoteWorker,
    WAGroup.PollVoteRefreshWorker,
    WAGroup.WAMessage
  }

  @poll_api_id "c41b7e10-c710-11ee-a8e7-5fbaaf152c1d"
  @unknown_poll_id "true_120363238104@g.us_3EB0UNKNOWNPOLL00000_917834811114@c.us"

  @option_a %{"id" => 0, "name" => "Option A", "votes" => 1}

  defp vote(msg_id, option \\ @option_a), do: %{"msgId" => msg_id, "option" => option}

  defp lookup_args(organization_id, msg_id, retry, option \\ @option_a),
    do: %{
      msg_id: msg_id,
      option: option,
      option_name: option["name"],
      organization_id: organization_id,
      retry: retry
    }

  test "a vote for a poll that cannot be matched yet schedules a lookup",
       %{organization_id: organization_id} do
    assert {:error, :not_found} =
             GroupMessage.receive_poll_vote(vote(@unknown_poll_id), organization_id)

    assert_enqueued(
      worker: PendingPollVoteWorker,
      args: lookup_args(organization_id, @unknown_poll_id, 0)
    )
  end

  test "a newer vote for the same option replaces the waiting lookup's count",
       %{organization_id: organization_id} do
    option_b = %{"id" => 1, "name" => "Option B", "votes" => 1}

    GroupMessage.receive_poll_vote(vote(@unknown_poll_id), organization_id)
    GroupMessage.receive_poll_vote(vote(@unknown_poll_id, option_b), organization_id)

    GroupMessage.receive_poll_vote(
      vote(@unknown_poll_id, %{@option_a | "votes" => 2}),
      organization_id
    )

    assert [%{"name" => "Option A", "votes" => 2}, %{"name" => "Option B", "votes" => 1}] =
             [worker: PendingPollVoteWorker]
             |> all_enqueued()
             |> Enum.map(& &1.args["option"])
             |> Enum.sort_by(& &1["name"])
  end

  test "applies the vote's count and schedules a refresh once the poll is found",
       %{organization_id: organization_id} do
    poll =
      Fixtures.wa_message_fixture(%{
        organization_id: organization_id,
        flow: :outbound,
        type: :poll,
        bsp_id: @poll_api_id,
        poll_content: %{
          "text" => "Which option do you prefer?",
          "options" => [
            %{"id" => 0, "name" => "Option A", "votes" => 0, "voters" => []},
            %{"id" => 1, "name" => "Option B", "votes" => 0, "voters" => []}
          ]
        }
      })

    assert :ok =
             perform_job(PendingPollVoteWorker, lookup_args(organization_id, @poll_api_id, 0))

    assert [%{"name" => "Option A", "votes" => 1}, %{"votes" => 0}] =
             Repo.get!(WAMessage, poll.id).poll_content["options"]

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
