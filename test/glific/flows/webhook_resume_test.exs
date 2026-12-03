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

  test "a dropped callback is counted in AppSignal and a resumed one is not", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)
    first = Map.put(callback(contact, flow, webhook_log), "webhook_name", "filesearch-gpt")

    with_mock Appsignal, [:passthrough], increment_counter: fn _, _, _ -> :ok end do
      Webhook.resume(organization_id, %{"success" => true}, first)

      refute called(Appsignal.increment_counter("flow_webhook_callback_dropped", :_, :_))

      Webhook.resume(organization_id, %{"success" => true}, first)

      assert_called_exactly(
        Appsignal.increment_counter("flow_webhook_callback_dropped", 1, %{
          webhook_name: "filesearch-gpt"
        }),
        1
      )
    end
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

  test "a signed callback validates without a webhook log id", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)

    {_callback_url, metadata} =
      Kaapi.build_flow_resume_metadata(organization_id, flow.id, contact.id, %{
        "webhook_log_id" => webhook_log.id
      })

    callback_metadata = metadata |> Jason.encode!() |> Jason.decode!()

    assert Webhook.valid_callback?(organization_id, callback_metadata)

    assert Webhook.valid_callback?(
             organization_id,
             Map.delete(callback_metadata, "webhook_log_id")
           )
  end

  test "a callback without a webhook log id resumes a flow waiting at wait_for_result", %{
    organization_id: organization_id
  } do
    flow = async_then_wait_for_result_flow(organization_id)
    contact = Fixtures.contact_fixture(%{organization_id: organization_id})

    {:ok, context} =
      FlowContext.create_flow_context(%{
        contact_id: contact.id,
        flow_id: flow.id,
        flow_uuid: flow.uuid,
        uuid_map: %{},
        organization_id: organization_id,
        is_await_result: true,
        wakeup_at: DateTime.add(DateTime.utc_now(), 60),
        node_uuid: wait_for_result_node_uuid()
      })

    with_mock Appsignal, [:passthrough], increment_counter: fn _, _, _ -> :ok end do
      Webhook.resume(
        organization_id,
        %{"success" => true},
        callback_without_log_id(contact, flow)
      )

      assert_called_exactly(
        Appsignal.increment_counter("flow_webhook_callback_without_log_id", 1, %{
          organization_id: organization_id,
          webhook_name: "unknown"
        }),
        1
      )
    end

    context = Repo.get!(FlowContext, context.id)
    refute context.is_await_result
    assert context.results["answer"]["message"] == "external answer"
  end

  test "a callback without a webhook log id does not resume a flow waiting on an async call", %{
    organization_id: organization_id
  } do
    {contact, webhook_log, flow} = build_await_context(organization_id)

    Webhook.resume(organization_id, %{"success" => true}, callback_without_log_id(contact, flow))

    assert Repo.get!(FlowContext, webhook_log.flow_context_id).is_await_result
    assert Repo.get!(WebhookLog, webhook_log.id).response_json == webhook_log.response_json
    assert Repo.aggregate(LlmCall, :count) == 0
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

  defp callback_without_log_id(contact, flow) do
    %{
      "contact_id" => contact.id,
      "flow_id" => flow.id,
      "result_name" => "answer",
      "success" => true,
      "message" => "external answer"
    }
  end
end
