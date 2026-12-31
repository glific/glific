defmodule Glific.Flows.BroadcastTest do
  use Glific.DataCase

  import ExUnit.CaptureLog

  alias Glific.{
    Contacts.Contact,
    Fixtures,
    Flows.Broadcast,
    Flows.MessageBroadcast,
    Flows.MessageBroadcastContact
  }

  setup do
    level = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: level) end)
    :ok
  end

  test "log_task_timeouts/2 logs timed-out contacts and groups as errors with org_id", %{
    organization_id: organization_id
  } do
    log =
      capture_log(fn ->
        Broadcast.log_task_timeouts(
          [
            {:ok, :ok},
            {:exit, {%Contact{id: 11}, :timeout}},
            {:exit, {42, :timeout}},
            {:exit, {%Contact{id: 12}, :killed}}
          ],
          organization_id
        )
      end)

    assert log =~ "org_id=#{organization_id}"
    assert log =~ "Broadcast task timed out for contact_id: 11"
    assert log =~ "Broadcast task timed out for wa_group_id: 42"
    assert log =~ "Broadcast task failed: {:exit, {%Glific.Contacts.Contact{"
    assert log =~ ":killed}}"
    refute log =~ "{:ok, :ok}"
  end

  test "broadcast_stats/1 counts the broadcast's messages by category", %{
    organization_id: organization_id
  } do
    group = Fixtures.group_fixture()
    broadcast_message = Fixtures.message_fixture()

    {:ok, message_broadcast} =
      %MessageBroadcast{}
      |> MessageBroadcast.changeset(%{
        group_id: group.id,
        message_id: broadcast_message.id,
        started_at: DateTime.utc_now(),
        organization_id: organization_id
      })
      |> Repo.insert()

    Enum.each(
      [{:sent, :read}, {:sent, :delivered}, {:sent, :enqueued}, {:error, :error}],
      fn {status, bsp_status} ->
        contact = Fixtures.contact_fixture()

        {:ok, _message_broadcast_contact} =
          %MessageBroadcastContact{}
          |> MessageBroadcastContact.changeset(%{
            message_broadcast_id: message_broadcast.id,
            contact_id: contact.id,
            organization_id: organization_id,
            status: "processed",
            processed_at: DateTime.utc_now()
          })
          |> Repo.insert()

        Fixtures.message_fixture(%{
          sender_id: broadcast_message.sender_id,
          receiver_id: contact.id,
          flow: :outbound,
          message_broadcast_id: message_broadcast.id,
          status: status,
          bsp_status: bsp_status
        })
      end
    )

    assert {:ok, %{msg_categories: msg_categories}} = Broadcast.broadcast_stats(message_broadcast)

    assert msg_categories == %{sent: 3, read: 1, delivered: 1, enqueued: 1, error: 1}
  end
end
