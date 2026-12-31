defmodule Glific.WAGroup.PollVoteRefreshWorkerTest do
  use Glific.DataCase
  use Oban.Testing, repo: Glific.Repo, prefix: "global"

  import Ecto.Query

  alias Glific.{
    Communications.GroupMessage,
    Fixtures,
    Partners,
    Repo,
    WAGroup.PollVoteRefreshWorker,
    WAGroup.WAMessage
  }

  @poll_api_id "c41b7e10-c710-11ee-a8e7-5fbaaf152c1d"
  @get_message_url "https://api.maytapi.com/api/3fa22108-f464-41e5-81d9-d8a298854430/242/getMessage/#{@poll_api_id}"

  setup %{organization_id: organization_id} do
    Partners.create_credential(%{
      organization_id: organization_id,
      shortcode: "maytapi",
      keys: %{},
      secrets: %{
        "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
        "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
      },
      is_active: true
    })

    poll =
      Fixtures.wa_message_fixture(%{
        organization_id: organization_id,
        flow: :outbound,
        type: :poll,
        bsp_id: @poll_api_id,
        poll_content: %{
          "text" => "Which option do you prefer?",
          "options" => [
            %{"id" => 0, "name" => "Option A", "votes" => 0},
            %{"id" => 1, "name" => "Option B", "votes" => 1}
          ]
        }
      })

    %{poll: poll}
  end

  defp mock_get_message(response) do
    Tesla.Mock.mock(fn %Tesla.Env{method: :get, url: @get_message_url} -> response end)
  end

  defp get_message_body(options) do
    {:ok,
     %Tesla.Env{
       status: 200,
       body:
         Jason.encode!(%{
           "success" => true,
           "data" => %{
             "fromMe" => true,
             "message" => %{
               "type" => "poll",
               "text" => "Which option do you prefer?",
               "options" => options,
               "only_one" => true
             }
           }
         })
     }}
  end

  defp poll_options(poll_id), do: Repo.get!(WAMessage, poll_id).poll_content["options"]

  test "replaces the poll's options with Maytapi's counts and voters",
       %{organization_id: organization_id, poll: poll} do
    mock_get_message(
      get_message_body([
        %{
          "id" => 0,
          "name" => "Option A",
          "votes" => 2,
          "voters" => ["905301234568@c.us", "100000000000004@lid"]
        },
        %{"id" => 1, "name" => "Option B", "votes" => 1, "voters" => ["905301234569@c.us"]}
      ])
    )

    assert :ok =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })

    assert [
             %{
               "name" => "Option A",
               "votes" => 2,
               "voters" => ["905301234568", "100000000000004@lid"]
             },
             %{"name" => "Option B", "votes" => 1, "voters" => ["905301234569"]}
           ] = poll_options(poll.id)

    assert %{"text" => "Which option do you prefer?"} = Repo.get!(WAMessage, poll.id).poll_content
  end

  test "keeps the stored result when Maytapi returns no options",
       %{organization_id: organization_id, poll: poll} do
    mock_get_message(get_message_body([]))

    assert {:cancel, :missing_poll_options} =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })

    assert [%{"votes" => 0}, %{"votes" => 1}] = poll_options(poll.id)
  end

  test "keeps the stored result when Maytapi reports a failure",
       %{organization_id: organization_id, poll: poll} do
    mock_get_message(
      {:ok,
       %Tesla.Env{
         status: 200,
         body: Jason.encode!(%{"success" => false, "message" => "Message not found"})
       }}
    )

    assert {:cancel, {:rejected, _message}} =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })

    assert [%{"votes" => 0}, %{"votes" => 1}] = poll_options(poll.id)
  end

  test "keeps a vote that was written while getMessage was in flight",
       %{organization_id: organization_id, poll: poll} do
    Tesla.Mock.mock(fn %Tesla.Env{method: :get, url: @get_message_url} ->
      newer_vote = %{
        "text" => "Which option do you prefer?",
        "options" => [
          %{"id" => 0, "name" => "Option A", "votes" => 5},
          %{"id" => 1, "name" => "Option B", "votes" => 1}
        ]
      }

      WAMessage
      |> where([wa_message], wa_message.id == ^poll.id)
      |> Repo.update_all(set: [poll_content: newer_vote])

      get_message_body([
        %{"id" => 0, "name" => "Option A", "votes" => 0, "voters" => []},
        %{"id" => 1, "name" => "Option B", "votes" => 1, "voters" => ["905301234569@c.us"]}
      ])
    end)

    assert {:ok, _poll} = GroupMessage.refresh_poll(poll.id, organization_id)
    assert [%{"name" => "Option A", "votes" => 5}, _option_b] = poll_options(poll.id)
  end

  test "fails without calling Maytapi when the poll has no managed phone",
       %{organization_id: organization_id, poll: poll} do
    WAMessage
    |> where([wa_message], wa_message.id == ^poll.id)
    |> Repo.update_all(set: [wa_managed_phone_id: nil])

    assert {:cancel, :missing_managed_phone} =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })
  end

  test "stops when the poll is deleted while getMessage is in flight",
       %{organization_id: organization_id, poll: poll} do
    Tesla.Mock.mock(fn %Tesla.Env{method: :get, url: @get_message_url} ->
      Repo.delete!(Repo.get!(WAMessage, poll.id))

      get_message_body([
        %{"id" => 0, "name" => "Option A", "votes" => 1, "voters" => ["905301234568@c.us"]},
        %{"id" => 1, "name" => "Option B", "votes" => 1, "voters" => ["905301234569@c.us"]}
      ])
    end)

    assert {:cancel, :not_found} =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })
  end

  test "stops when the poll no longer exists", %{organization_id: organization_id, poll: poll} do
    Repo.delete!(Repo.get!(WAMessage, poll.id))

    assert {:cancel, :not_found} =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })
  end

  test "retries when Maytapi returns an unreadable body",
       %{organization_id: organization_id, poll: poll} do
    mock_get_message({:ok, %Tesla.Env{status: 200, body: "not json"}})

    assert {:error, _message} =
             perform_job(PollVoteRefreshWorker, %{
               wa_message_id: poll.id,
               organization_id: organization_id
             })

    assert [%{"votes" => 0}, %{"votes" => 1}] = poll_options(poll.id)
  end

  test "votes on the same poll share one waiting refresh",
       %{organization_id: organization_id, poll: poll} do
    assert {:ok, _job} = PollVoteRefreshWorker.enqueue(poll.id, organization_id)
    assert {:ok, _job} = PollVoteRefreshWorker.enqueue(poll.id, organization_id)

    assert [_job] = all_enqueued(worker: PollVoteRefreshWorker)
  end
end
