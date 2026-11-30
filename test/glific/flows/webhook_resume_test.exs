defmodule Glific.Flows.WebhookResumeTest do
  @moduledoc """
  Covers which async webhook callbacks resume a flow: only a signed callback for the call the
  contact's flow is still parked on resumes it; duplicate and stale callbacks are dropped.
  """
  use Glific.DataCase, async: false

  import Glific.WebhookTestHelpers
  import Mock

  alias Glific.{
    Fixtures,
    Flows.FlowContext,
    Flows.Webhook,
    Flows.WebhookLog,
    Flows.Webhooks.Kaapi,
    GCS.GcsWorker,
    LlmCalls.LlmCall,
    Repo
  }

  setup do
    # the resumed flow may send a message downstream; keep it from hitting the network
    Tesla.Mock.mock_global(fn _ -> %Tesla.Env{status: 200, body: %{}} end)
    :ok
  end

  test "the first callback for the parked call resumes the flow", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)
    context = Repo.get_by!(FlowContext, id: webhook_log.flow_context_id)

    Webhook.resume(organization_id, %{"success" => true}, callback(contact, flow, webhook_log))

    context = Repo.get!(FlowContext, context.id)
    refute context.is_await_result
    assert context.results["answer"]["message"] == "first answer"
    assert Repo.get!(WebhookLog, webhook_log.id).response_json["message"] == "first answer"
    assert Repo.aggregate(LlmCall, :count) == 1
  end

  test "a duplicate callback for an answered call is dropped", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)
    context_id = webhook_log.flow_context_id

    Webhook.resume(organization_id, %{"success" => true}, callback(contact, flow, webhook_log))
    answered_log = Repo.get!(WebhookLog, webhook_log.id)

    Webhook.resume(
      organization_id,
      %{"success" => true},
      callback(contact, flow, webhook_log, "duplicate answer")
    )

    assert Repo.get!(WebhookLog, webhook_log.id).response_json == answered_log.response_json
    assert Repo.get!(FlowContext, context_id).results["answer"]["message"] == "first answer"
    assert Repo.aggregate(LlmCall, :count) == 1
  end

  test "only the TTS callback that claims the flow uploads its audio", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)

    tts_callback =
      contact
      |> callback(flow, webhook_log, Base.encode64("audio bytes"))
      |> Map.merge(%{"output_type" => "audio", "organization_id" => organization_id})

    with_mock GcsWorker, [:passthrough],
      upload_media: fn _local, _remote, _organization_id -> {:ok, %{url: "https://audio.mp3"}} end do
      Webhook.resume(organization_id, %{"success" => true}, tts_callback)
      Webhook.resume(organization_id, %{"success" => true}, tts_callback)

      assert_called_exactly(GcsWorker.upload_media(:_, :_, :_), 1)
    end
  end

  test "overlapping deliveries of one callback resume the flow once", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)

    1..5
    |> Enum.map(fn n ->
      Task.async(fn ->
        Repo.put_process_state(organization_id)

        Webhook.resume(
          organization_id,
          %{"success" => true},
          callback(contact, flow, webhook_log, "answer #{n}")
        )
      end)
    end)
    |> Task.await_many()

    assert Repo.aggregate(LlmCall, :count) == 1
  end

  test "a delivery that read the context before another resumed it cannot claim it", %{
    organization_id: organization_id
  } do
    flow = async_then_wait_for_result_flow(organization_id)
    {contact, webhook_log, flow} = build_await_context(organization_id, flow)

    stale_read = FlowContext.await_webhook_context(contact.id, flow.id, webhook_log.id)
    Webhook.resume(organization_id, %{"success" => true}, callback(contact, flow, webhook_log))

    context = Repo.get!(FlowContext, stale_read.id)
    assert context.is_await_result
    assert context.node_uuid == wait_for_result_node_uuid()

    assert FlowContext.claim_await_result(stale_read, webhook_log.id) == nil
    assert Repo.get!(FlowContext, stale_read.id).is_await_result
  end

  test "a delivery that read the context cannot claim it once re-parked on a newer call", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)

    stale_read = FlowContext.await_webhook_context(contact.id, flow.id, webhook_log.id)
    Webhook.resume(organization_id, %{"success" => true}, callback(contact, flow, webhook_log))

    # the same flow parks again on a fresh async call at the same node
    {:ok, _context} =
      FlowContext
      |> Repo.get!(stale_read.id)
      |> FlowContext.update_flow_context(%{
        node_uuid: stale_read.node_uuid,
        is_await_result: true,
        completed_at: nil
      })

    Fixtures.webhook_log_fixture(%{
      organization_id: organization_id,
      flow_context_id: stale_read.id
    })

    assert FlowContext.claim_await_result(stale_read, webhook_log.id) == nil
    assert Repo.get!(FlowContext, stale_read.id).is_await_result
  end

  test "a duplicate callback does not resume the flow that moved on to wait_for_result", %{
    organization_id: organization_id
  } do
    flow = async_then_wait_for_result_flow(organization_id)
    {contact, webhook_log, flow} = build_await_context(organization_id, flow)
    context_id = webhook_log.flow_context_id

    Webhook.resume(organization_id, %{"success" => true}, callback(contact, flow, webhook_log))
    answered_log = Repo.get!(WebhookLog, webhook_log.id)

    # Success branch parked the same context on wait_for_result: awaiting a result, no new log
    context = Repo.get!(FlowContext, context_id)
    assert context.is_await_result
    assert context.node_uuid == wait_for_result_node_uuid()

    Webhook.resume(
      organization_id,
      %{"success" => true},
      callback(contact, flow, webhook_log, "duplicate answer")
    )

    context = Repo.get!(FlowContext, context_id)
    assert context.is_await_result
    assert context.node_uuid == wait_for_result_node_uuid()
    assert context.results["answer"]["message"] == "first answer"
    assert Repo.get!(WebhookLog, webhook_log.id).response_json == answered_log.response_json
    assert Repo.aggregate(LlmCall, :count) == 1
  end

  test "a callback for an earlier call does not resume the flow parked on a newer call", %{
    organization_id: organization_id
  } do
    {contact, earlier_log, flow} = build_await_context(organization_id)
    Webhook.resume(organization_id, %{"success" => true}, callback(contact, flow, earlier_log))
    answered_log = Repo.get!(WebhookLog, earlier_log.id)

    # the contact moves on and the same flow parks again on a fresh async call
    {:ok, context} =
      FlowContext
      |> Repo.get!(earlier_log.flow_context_id)
      |> FlowContext.update_flow_context(%{
        node_uuid: hd(flow.nodes).uuid,
        is_await_result: true,
        completed_at: nil,
        results: %{},
        wakeup_at: DateTime.add(DateTime.utc_now(), 60)
      })

    current_log =
      Fixtures.webhook_log_fixture(%{
        organization_id: organization_id,
        flow_context_id: context.id
      })

    Webhook.resume(
      organization_id,
      %{"success" => true},
      callback(contact, flow, earlier_log, "answer to the earlier question")
    )

    context = Repo.get!(FlowContext, context.id)
    assert context.is_await_result
    assert context.completed_at == nil
    refute Map.has_key?(context.results, "answer")
    assert Repo.get!(WebhookLog, earlier_log.id).response_json == answered_log.response_json
    assert Repo.get!(WebhookLog, current_log.id).updated_at == current_log.updated_at
    assert Repo.aggregate(LlmCall, :count) == 1
  end

  test "the callback signature covers the webhook log id", %{organization_id: organization_id} do
    {contact, webhook_log, flow} = build_await_context(organization_id)

    {_callback_url, metadata} =
      Kaapi.build_flow_resume_metadata(organization_id, flow.id, contact.id, %{
        "webhook_log_id" => webhook_log.id
      })

    callback_metadata = metadata |> Jason.encode!() |> Jason.decode!()

    assert Webhook.valid_callback?(organization_id, callback_metadata)

    refute Webhook.valid_callback?(
             organization_id,
             Map.put(callback_metadata, "webhook_log_id", webhook_log.id + 1)
           )

    refute Webhook.valid_callback?(
             organization_id,
             Map.delete(callback_metadata, "webhook_log_id")
           )
  end

  defp callback(contact, flow, webhook_log, message \\ "first answer") do
    %{
      "contact_id" => contact.id,
      "flow_id" => flow.id,
      "webhook_log_id" => webhook_log.id,
      "result_name" => "answer",
      "call_type" => "llm",
      "success" => true,
      "message" => message
    }
  end
end
