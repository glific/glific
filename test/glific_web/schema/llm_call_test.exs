defmodule GlificWeb.Schema.LlmCallTest do
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  alias Glific.Fixtures

  load_gql(:stats, GlificWeb.Schema, "assets/gql/llm_calls/llm_call_stats.gql")
  load_gql(:threads, GlificWeb.Schema, "assets/gql/llm_calls/llm_call_threads.gql")
  load_gql(:list, GlificWeb.Schema, "assets/gql/llm_calls/llm_calls.gql")

  setup %{organization_id: organization_id} do
    assistant = Fixtures.assistant_fixture(%{organization_id: organization_id})

    version =
      Fixtures.assistant_config_version_fixture(%{
        organization_id: organization_id,
        assistant_id: assistant.id
      })

    contact = Fixtures.contact_fixture(%{organization_id: organization_id, name: "Asha Rao"})

    attrs = %{
      organization_id: organization_id,
      assistant_id: assistant.id,
      assistant_config_version_id: version.id,
      contact_id: contact.id,
      conversation_id: "conv_a"
    }

    ok = Fixtures.llm_call_fixture(attrs)

    failed =
      attrs
      |> Map.merge(%{
        flow_id: ok.flow_id,
        success: false,
        error: "boom",
        output_to_user: nil,
        input_guardrail_triggered: true,
        latency: 3_000
      })
      |> Fixtures.llm_call_fixture()

    %{assistant: assistant, version: version, contact: contact, ok: ok, failed: failed}
  end

  test "llmCallStats returns the stat cards", %{manager: user, assistant: assistant} do
    {:ok, query_data} =
      auth_query_gql_by(:stats, user, variables: %{"assistantId" => assistant.id})

    assert %{
             "incomingCount" => 2,
             "outgoingCount" => 1,
             "inputGuardrailTriggeredCount" => 1,
             "outputGuardrailTriggeredCount" => 0,
             "uniqueContactsCount" => 1,
             "latencyP90" => latency_p90
           } = get_in(query_data, [:data, "llmCallStats"])

    assert latency_p90 > 1_000
  end

  test "llmCallThreads groups calls by conversation",
       %{manager: user, assistant: assistant, version: version, contact: contact} = attrs do
    {:ok, query_data} =
      auth_query_gql_by(:threads, user, variables: %{"assistantId" => assistant.id})

    assert [thread] = get_in(query_data, [:data, "llmCallThreads"])
    assert thread["conversationId"] == "conv_a"
    assert thread["messagesCount"] == 2
    assert thread["guardrailTriggeredCount"] == 1
    assert thread["latencyAvg"] == 2_000
    assert thread["contact"]["name"] == contact.name
    assert thread["assistantConfigVersion"]["id"] == "#{version.id}"

    assert Enum.map(thread["messages"], & &1["id"]) == ["#{attrs.ok.id}", "#{attrs.failed.id}"]
    assert Enum.map(thread["messages"], & &1["status"]) == ["SUCCESS", "ERROR"]
  end

  test "llmCalls lists calls with filters", %{manager: user, assistant: assistant} = attrs do
    {:ok, query_data} =
      auth_query_gql_by(:list, user,
        variables: %{"assistantId" => assistant.id, "filter" => %{"hasError" => true}}
      )

    assert [call] = get_in(query_data, [:data, "llmCalls"])
    assert call["id"] == "#{attrs.failed.id}"
    assert call["error"] == "boom"
    assert call["inputGuardrailTriggered"]
    assert call["contact"]["name"] == "Asha Rao"

    {:ok, query_data} =
      auth_query_gql_by(:list, user,
        variables: %{
          "assistantId" => assistant.id,
          "filter" => %{"term" => "asha"},
          "opts" => %{"limit" => 1}
        }
      )

    assert [_call] = get_in(query_data, [:data, "llmCalls"])

    {:ok, query_data} =
      auth_query_gql_by(:list, user,
        variables: %{"assistantId" => assistant.id, "filter" => %{"dateRange" => nil}}
      )

    assert query_data[:errors] == nil
    assert length(get_in(query_data, [:data, "llmCalls"])) == 2
  end

  test "staff cannot read the monitor", %{staff: user, assistant: assistant} do
    for op <- [:stats, :threads, :list] do
      {:ok, query_data} = auth_query_gql_by(op, user, variables: %{"assistantId" => assistant.id})
      assert [%{message: "Unauthorized"}] = query_data.errors
    end
  end
end
