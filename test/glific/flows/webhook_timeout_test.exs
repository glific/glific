defmodule Glific.Flows.WebhookTimeoutTest do
  @moduledoc """
  Covers the async-webhook timeout path in FlowContext: when a flow parked at an async
  webhook node is woken with no callback message, it records a timeout on the webhook log
  and reports the timeout failure. A callback arriving after the timeout must not resume
  the flow, wherever the Failure branch has taken it.
  """
  use Glific.DataCase, async: false

  import Glific.WebhookTestHelpers,
    only: [
      async_then_wait_for_result_flow: 1,
      build_await_context: 2,
      wait_for_result_node_uuid: 0
    ]

  alias Glific.Fixtures
  alias Glific.Flows.{Flow, FlowContext, WakeupWorker, Webhook, WebhookLog}
  alias Glific.LlmCalls.LlmCall
  alias Glific.Repo

  @timeout_error "Timeout: taking long to process response"

  setup do
    # the failure branch may try to send a message downstream; keep it from hitting the network
    Tesla.Mock.mock_global(fn _ -> %Tesla.Env{status: 200, body: %{}} end)
    :ok
  end

  test "an async webhook node woken with no callback records a timeout on the webhook log", %{
    organization_id: organization_id
  } do
    {_contact, _flow, webhook_log} = time_out_async_webhook(organization_id)

    assert Repo.get!(WebhookLog, webhook_log.id).error ==
             "Timeout: taking long to process response"
  end

  test "a callback arriving after the timeout ended the flow is dropped", %{
    organization_id: organization_id
  } do
    {contact, flow, webhook_log} = time_out_async_webhook(organization_id)
    timed_out_log = Repo.get!(WebhookLog, webhook_log.id)
    context = Repo.get!(FlowContext, webhook_log.flow_context_id)
    assert context.completed_at != nil

    Webhook.resume(
      organization_id,
      %{"success" => true},
      late_callback(contact, flow, webhook_log)
    )

    log = Repo.get!(WebhookLog, webhook_log.id)
    assert log.error == @timeout_error
    assert log.status_code == timed_out_log.status_code
    assert log.response_json == timed_out_log.response_json
    refute Map.has_key?(Repo.get!(FlowContext, context.id).results, "late_answer")
    assert Repo.aggregate(LlmCall, :count) == 0
  end

  test "a late callback does not resume the flow parked on a newer async webhook call", %{
    organization_id: organization_id
  } do
    {contact, flow, timed_out_log} = time_out_async_webhook(organization_id)

    # the contact moves on and the same flow parks again on a fresh async call
    {:ok, context} =
      FlowContext
      |> Repo.get!(timed_out_log.flow_context_id)
      |> FlowContext.update_flow_context(%{
        node_uuid: hd(flow.nodes).uuid,
        is_await_result: true,
        completed_at: nil,
        wakeup_at: DateTime.add(DateTime.utc_now(), 60)
      })

    current_log =
      Fixtures.webhook_log_fixture(%{
        organization_id: organization_id,
        flow_context_id: context.id
      })

    Webhook.resume(organization_id, %{"success" => true}, %{
      "contact_id" => contact.id,
      "flow_id" => flow.id,
      "webhook_log_id" => timed_out_log.id,
      "result_name" => "stale_answer",
      "success" => true,
      "message" => "answer to the earlier question"
    })

    context = Repo.get!(FlowContext, context.id)
    assert context.is_await_result
    assert context.completed_at == nil
    refute Map.has_key?(context.results, "stale_answer")
    assert Repo.get!(WebhookLog, current_log.id).updated_at == current_log.updated_at

    Webhook.resume(organization_id, %{"success" => true}, %{
      "contact_id" => contact.id,
      "flow_id" => flow.id,
      "webhook_log_id" => current_log.id,
      "result_name" => "current_answer",
      "success" => true,
      "message" => "answer to the current question"
    })

    context = Repo.get!(FlowContext, context.id)
    refute context.is_await_result
    assert context.results["current_answer"]["message"] == "answer to the current question"
  end

  test "a late callback does not resume the flow the Failure branch parked on wait_for_result",
       %{organization_id: organization_id} do
    flow = async_then_wait_for_result_flow(organization_id)
    {contact, flow, webhook_log} = time_out_async_webhook(organization_id, flow)

    # Failure branch parked the same context on wait_for_result: awaiting a result, no new log
    context = Repo.get!(FlowContext, webhook_log.flow_context_id)
    assert context.is_await_result
    assert context.completed_at == nil
    assert context.node_uuid == wait_for_result_node_uuid()

    assert [webhook_log.id] ==
             WebhookLog
             |> where([w], w.flow_context_id == ^context.id)
             |> select([w], w.id)
             |> Repo.all()

    Webhook.resume(
      organization_id,
      %{"success" => true},
      late_callback(contact, flow, webhook_log)
    )

    context = Repo.get!(FlowContext, context.id)
    assert context.is_await_result
    assert context.node_uuid == wait_for_result_node_uuid()
    refute Map.has_key?(context.results, "late_answer")
    assert Repo.get!(WebhookLog, webhook_log.id).error == @timeout_error
    assert Repo.aggregate(LlmCall, :count) == 0
  end

  test "the timeout worker fails a parked async call and a later callback is dropped", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id, nil)

    {:ok, _context} =
      FlowContext
      |> Repo.get!(webhook_log.flow_context_id)
      |> FlowContext.update_flow_context(%{wakeup_at: DateTime.add(DateTime.utc_now(), -1)})

    WakeupWorker.perform(%Oban.Job{args: %{"organization_id" => organization_id}})
    assert Repo.get!(WebhookLog, webhook_log.id).error == @timeout_error

    Webhook.resume(
      organization_id,
      %{"success" => true},
      late_callback(contact, flow, webhook_log)
    )

    assert Repo.get!(WebhookLog, webhook_log.id).error == @timeout_error
    assert Repo.aggregate(LlmCall, :count) == 0
  end

  test "the timeout cannot claim a context a callback resumed after the worker loaded it", %{
    organization_id: organization_id
  } do
    flow = async_then_wait_for_result_flow(organization_id)
    {contact, webhook_log, flow} = build_await_context(organization_id, flow)
    loaded_by_worker = Repo.get!(FlowContext, webhook_log.flow_context_id)

    Webhook.resume(
      organization_id,
      %{"success" => true},
      late_callback(contact, flow, webhook_log)
    )

    assert Repo.get!(FlowContext, loaded_by_worker.id).node_uuid == wait_for_result_node_uuid()

    assert FlowContext.claim_wakeup(loaded_by_worker) == nil
    refute Repo.get!(WebhookLog, webhook_log.id).error == @timeout_error
  end

  defp late_callback(contact, flow, webhook_log) do
    %{
      "contact_id" => contact.id,
      "flow_id" => flow.id,
      "webhook_log_id" => webhook_log.id,
      "result_name" => "late_answer",
      "call_type" => "llm",
      "success" => true,
      "message" => "late answer"
    }
  end

  defp time_out_async_webhook(organization_id, flow \\ nil) do
    contact = Fixtures.contact_fixture(%{organization_id: organization_id})

    flow =
      flow || Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

    [node | _] = flow.nodes

    {:ok, context} =
      FlowContext.create_flow_context(%{
        contact_id: contact.id,
        flow_id: flow.id,
        flow_uuid: flow.uuid,
        uuid_map: %{},
        organization_id: organization_id,
        is_await_result: true,
        wakeup_at: DateTime.add(DateTime.utc_now(), -1),
        node_uuid: node.uuid
      })

    webhook_log =
      Fixtures.webhook_log_fixture(%{
        organization_id: organization_id,
        flow_context_id: context.id
      })

    context = Repo.preload(context, [:contact, :flow])

    # Woken with no message simulates the Kaapi callback never arriving (timeout).
    FlowContext.wakeup_one(context)

    {contact, flow, webhook_log}
  end
end
