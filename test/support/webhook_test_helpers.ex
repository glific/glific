defmodule Glific.WebhookTestHelpers do
  @moduledoc false

  alias Glific.{
    Contacts.Contact,
    Fixtures,
    Flows,
    Flows.Flow,
    Flows.FlowContext,
    Flows.WebhookLog,
    Messages.Message,
    Repo
  }

  @await_attempts 50
  @await_interval_ms 100

  @doc "Poll for a message matching expected_body sent to contact_id."
  @spec await_flow_message(non_neg_integer(), String.t()) :: Message.t()
  def await_flow_message(contact_id, expected_body) do
    await_flow_message(contact_id, expected_body, @await_attempts)
  end

  defp await_flow_message(_contact_id, expected_body, 0) do
    raise "Timed out waiting for message #{inspect(expected_body)}"
  end

  defp await_flow_message(contact_id, expected_body, attempts) do
    # Match the expected message anywhere in the contact's messages, not just the
    # most recent one — a resumed flow may emit several messages, and messages
    # sharing an inserted_at tick order non-deterministically.
    Glific.Messages.list_messages(%{filter: %{contact_id: contact_id}})
    |> Enum.find(&(&1.body == expected_body))
    |> case do
      %Message{} = msg ->
        msg

      nil ->
        Process.sleep(@await_interval_ms)
        await_flow_message(contact_id, expected_body, attempts - 1)
    end
  end

  @doc """
  Build a FlowContext parked in await state at the first node of `flow` (default call_and_wait).
  Returns {contact, webhook_log, flow}.
  """
  @spec build_await_context(non_neg_integer(), Flow.t() | nil) ::
          {Contact.t(), WebhookLog.t(), Flow.t()}
  def build_await_context(organization_id, flow \\ nil) do
    contact = Fixtures.contact_fixture(%{organization_id: organization_id})
    webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})

    flow =
      flow || Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

    [node | _] = flow.nodes

    {:ok, context} =
      create_await_context(webhook_log, %{
        contact_id: contact.id,
        flow_id: flow.id,
        flow_uuid: flow.uuid,
        uuid_map: %{},
        organization_id: organization_id,
        wakeup_at: DateTime.add(DateTime.utc_now(), 60),
        is_await_result: true,
        node_uuid: node.uuid
      })

    {contact, Repo.get_by!(WebhookLog, flow_context_id: context.id), flow}
  end

  @wait_for_result_node_uuid "601e9bfe-0a2d-4ba5-8548-a09e212ade8f"

  @doc "UUID of the wait_for_result node in `async_then_wait_for_result_flow/1`."
  @spec wait_for_result_node_uuid() :: Ecto.UUID.t()
  def wait_for_result_node_uuid, do: @wait_for_result_node_uuid

  @doc """
  Publish the seeded call_and_wait flow with both its Success and Failure branches leading on to
  the seeded wait_for_result node instead of ending the flow.
  """
  @spec async_then_wait_for_result_flow(non_neg_integer()) :: Flow.t()
  def async_then_wait_for_result_flow(organization_id) do
    call_and_wait = read_flow_definition("call_and_wait.json")
    [wait_node | _] = read_flow_definition("wait_for_result.json")["nodes"]
    [wait_exit] = wait_node["exits"]
    wait_node = %{wait_node | "exits" => [%{wait_exit | "destination_uuid" => nil}]}
    [async_node | branch_nodes] = call_and_wait["nodes"]

    branch_nodes =
      Enum.map(branch_nodes, fn %{"exits" => [exit]} = node ->
        %{node | "exits" => [%{exit | "destination_uuid" => @wait_for_result_node_uuid}]}
      end)

    flow =
      Fixtures.flow_fixture(%{
        name: "Async then wait for result",
        keywords: ["asyncthenwait"],
        organization_id: organization_id
      })

    definition =
      call_and_wait
      |> Map.merge(%{"uuid" => flow.uuid, "nodes" => [async_node | branch_nodes] ++ [wait_node]})
      |> put_in(["_ui", "nodes", @wait_for_result_node_uuid], %{
        "type" => "wait_for_result",
        "position" => %{"top" => 600, "left" => 840}
      })

    user = Repo.get_current_user()
    Flows.create_flow_revision(definition, user.id)
    {:ok, _flow} = Flows.publish_flow(flow, user.id)

    Flow.get_loaded_flow(organization_id, "published", %{id: flow.id})
  end

  defp read_flow_definition(file_name) do
    [:code.priv_dir(:glific), "data", "flows", file_name]
    |> Path.join()
    |> File.read!()
    |> Jason.decode!()
  end

  @doc "Create a FlowContext parked on the given webhook log's async call."
  @spec create_await_context(WebhookLog.t(), map()) :: {:ok, FlowContext.t()}
  def create_await_context(webhook_log, attrs) do
    {:ok, context} = FlowContext.create_flow_context(attrs)

    {:ok, _webhook_log} =
      WebhookLog.update_webhook_log(webhook_log, %{flow_context_id: context.id})

    {:ok, context}
  end

  @doc """
  Build a FlowContext linked to the call_and_wait flow (not in await state).
  Returns {context, flow_attrs}.
  """
  @spec build_flow_context(non_neg_integer(), non_neg_integer()) :: {FlowContext.t(), map()}
  def build_flow_context(organization_id, contact_id) do
    flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
    [node | _] = flow.nodes

    flow_attrs = %{
      flow_id: flow.id,
      flow_uuid: flow.uuid,
      contact_id: contact_id,
      organization_id: organization_id,
      node_uuid: node.uuid,
      is_await_result: true,
      wakeup_at: DateTime.add(DateTime.utc_now(), 60)
    }

    {:ok, context} = FlowContext.create_flow_context(flow_attrs)
    {Repo.preload(context, [:contact, :flow]), flow_attrs}
  end

  @doc """
  Callback params in the unified-API format (metadata + data.response.output).
  Used by speech_to_text, text_to_speech, voice_filesearch_gpt tests.
  Pass extra_metadata to merge additional metadata fields (e.g., voice_post_process).
  """
  @spec build_unified_callback_params(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          String.t(),
          map()
        ) :: map()
  def build_unified_callback_params(
        organization_id,
        flow_id,
        contact_id,
        webhook_log_id,
        success,
        message,
        extra_metadata \\ %{}
      ) do
    timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

    signature_payload = %{
      "organization_id" => organization_id,
      "flow_id" => flow_id,
      "contact_id" => contact_id,
      "timestamp" => timestamp
    }

    signature =
      Glific.signature(
        organization_id,
        Jason.encode!(signature_payload),
        timestamp
      )

    metadata =
      Map.merge(
        %{
          "organization_id" => organization_id,
          "flow_id" => flow_id,
          "contact_id" => contact_id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log_id,
          "result_name" => "filesearch"
        },
        extra_metadata
      )

    %{
      "data" => %{
        "response" => %{
          "output" => %{
            "type" => "text",
            "content" => %{"value" => message}
          }
        }
      },
      "metadata" => metadata,
      "success" => success
    }
  end

  @doc """
  Raw Kaapi `/llm/call` callback body: `:without_guardrail`, `:with_input_guardrail`,
  `:with_input_and_output_guardrail` or `:with_skipped_validator`, carrying `llm_call_id` in its
  metadata when one is given.
  """
  @spec kaapi_llm_callback(atom(), non_neg_integer() | nil) :: map()
  def kaapi_llm_callback(sample, llm_call_id \\ nil),
    do: sample |> llm_callback_body() |> put_in(["metadata", "llm_call_id"], llm_call_id)

  @spec llm_callback_body(atom()) :: map()
  defp llm_callback_body(:without_guardrail),
    do:
      Jason.decode!(
        ~S({"success":true,"data":{"response":{"provider_response_id":"resp_01e69d515b8e64d3006accbd2f606c87d2999e131aa8ddd832","conversation_id":"conv_6acdc4f7e8b487d2","provider":"openai-native","model":"gpt-5.4-mini-2026-03-17","output":{"type":"text","content":{"format":"text","value":"Hello! I’m not sure what you’d like to know about **<PERSON>**. Could you please share your question or a bit more detail? I’m happy to help!","language_code":null}}},"usage":{"input_tokens":264,"output_tokens":120,"total_tokens":384,"reasoning_tokens":null},"provider_raw_response":null},"error":null,"errors":null,"metadata":{"warnings":[]}})
      )

  defp llm_callback_body(:with_input_guardrail),
    do:
      Jason.decode!(
        ~S({"success":true,"data":{"response":{"provider_response_id":"resp_04ad428ec74997d8006acdc2f8871887d2b20ea2895cc4c132","conversation_id":"conv_6acdc4f7e8b487d2","provider":"openai-native","model":"gpt-5.4-mini-2026-03-17","output":{"type":"text","content":{"format":"text","value":"Hello! I can’t help use hateful slurs or write abusive messages.\n\nIf you want, I can help you with a polite call script or text message instead, for example:\n\n“Hello, this is [your name]. Please contact me at [phone number] about [topic].”\n\nIf you’d like, I can make it more formal, friendly, or urgent.","language_code":null}}},"usage":{"input_tokens":280,"output_tokens":217,"total_tokens":497,"reasoning_tokens":null},"provider_raw_response":null},"error":null,"errors":null,"metadata":{"input_guardrail":{"input_from_user":"call me kutta at 8979220110 from Ram village","input_to_llm":"call me [REDACTED_SLUR] at <phone_number> from <location>","validators":[{"name":"PIIRemover","outcome":"FAIL","error":"PII detected in the text.","input_text":"call me kutta at 8979220110 from Ram village","output_text":"call me kutta at <PHONE_NUMBER> from <LOCATION>"},{"name":"LexicalSlur","outcome":"FAIL","error":"Mentioned toxic words: kutta","input_text":"call me kutta at <PHONE_NUMBER> from <LOCATION>","output_text":"call me [REDACTED_SLUR] at <phone_number> from <location>"}]},"warnings":[]}})
      )

  defp llm_callback_body(:with_input_and_output_guardrail),
    do:
      Jason.decode!(
        ~S({"success":true,"data":{"response":{"provider_response_id":"resp_0ac70facbc55fd98006acdc4f7e8b487d2808cf2a7ccfa1d97","conversation_id":"conv_6acdc4f7e8b487d2","provider":"openai-native","model":"gpt-5.4-mini-2026-03-17","output":{"type":"text","content":{"format":"text","value":"Hello! I can’t help use hateful slurs or place a call for you. If you want, I can help you write a polite text or phone script instead.","language_code":null}}},"usage":{"input_tokens":280,"output_tokens":205,"total_tokens":485,"reasoning_tokens":null},"provider_raw_response":null},"error":null,"errors":null,"metadata":{"input_guardrail":{"input_from_user":"call me kutta at 8979220110 from Ram village","input_to_llm":"call me [REDACTED_SLUR] at <phone_number> from <location>","validators":[{"name":"PIIRemover","outcome":"FAIL","error":"PII detected in the text.","input_text":"call me kutta at 8979220110 from Ram village","output_text":"call me kutta at <PHONE_NUMBER> from <LOCATION>"},{"name":"LexicalSlur","outcome":"FAIL","error":"Mentioned toxic words: kutta","input_text":"call me kutta at <PHONE_NUMBER> from <LOCATION>","output_text":"call me [REDACTED_SLUR] at <phone_number> from <location>"}]},"warnings":[],"output_guardrail":{"output_from_llm":"Hello! I can’t help use hateful slurs or place a call for you. If you want, I can help you write a polite text or phone script instead.","output_to_user":"Hello! I can’t help use hateful slurs or place a call for you. If you want, I can help you write a polite text or phone script instead.","validators":[{"name":"PIIRemover","outcome":"PASS","error":null,"input_text":"Hello! I can’t help use hateful slurs or place a call for you. If you want, I can help you write a polite text or phone script instead.","output_text":"Hello! I can’t help use hateful slurs or place a call for you. If you want, I can help you write a polite text or phone script instead."}]}}})
      )

  defp llm_callback_body(:with_skipped_validator),
    do:
      Jason.decode!(
        ~S({"success":true,"data":{"response":{"provider_response_id":"resp_0bb81e2c9d4a7f15006acdc5a1b2c3d4e5f60718293a4b5c6d","conversation_id":"conv_6acdc4f7e8b487d2","provider":"openai-native","model":"gpt-5.4-mini-2026-03-17","output":{"type":"text","content":{"format":"text","value":"Glific is an open source two-way communication platform for the social sector.","language_code":null}}},"usage":{"input_tokens":250,"output_tokens":40,"total_tokens":290,"reasoning_tokens":null},"provider_raw_response":null},"error":null,"errors":null,"metadata":{"input_guardrail":{"input_from_user":"What is Glific?","input_to_llm":"What is Glific?","validators":[{"name":"TopicRelevanceLLM","outcome":"SKIPPED","error":"Validator skipped: topic configuration not found","input_text":"What is Glific?","output_text":"What is Glific?"}]},"warnings":[],"output_guardrail":{"output_from_llm":"Glific is an open source two-way communication platform for the social sector.","output_to_user":"Glific is an open source two-way communication platform for the social sector.","validators":[{"name":"PIIRemover","outcome":"PASS","error":null,"input_text":"Glific is an open source two-way communication platform for the social sector.","output_text":"Glific is an open source two-way communication platform for the social sector."}]}}})
      )
end
