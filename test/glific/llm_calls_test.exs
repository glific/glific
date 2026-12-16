defmodule Glific.LlmCallsTest do
  use Glific.DataCase

  require Logger

  import ExUnit.CaptureLog
  import Glific.WebhookTestHelpers

  alias Glific.{
    Fixtures,
    Flows.Webhook,
    LlmCalls,
    LlmCalls.LlmCall,
    Repo
  }

  @input_guardrail %{
    "input_from_user" => "call me kutta at 8979220110 from Ram village",
    "input_to_llm" => "call me [REDACTED_SLUR] at <phone_number> from <location>",
    "validators" => [
      %{
        "name" => "LexicalSlur",
        "outcome" => "FAIL",
        "error" => "Mentioned toxic words: kutta"
      }
    ]
  }

  @output_guardrail %{
    "output_from_llm" => "Call me at 8979220110",
    "output_to_user" => "Call me at <PHONE_NUMBER>",
    "validators" => [%{"name" => "PIIRemover", "outcome" => "FAIL"}]
  }

  setup %{organization_id: organization_id} do
    contact = Fixtures.contact_fixture(%{organization_id: organization_id})
    flow = Fixtures.flow_fixture(%{organization_id: organization_id})
    %{response: %{"contact_id" => contact.id, "flow_id" => flow.id}}
  end

  defp callback(attrs) do
    Map.merge(
      %{
        "success" => true,
        "error" => nil,
        "data" => %{
          "response" => %{
            "provider_response_id" => "resp_123",
            "conversation_id" => "conv_123",
            "provider" => "openai-native",
            "model" => "gpt-5.4-mini",
            "output" => %{"type" => "text", "content" => %{"value" => "Hello!"}}
          },
          "usage" => %{
            "input_tokens" => 280,
            "output_tokens" => 217,
            "total_tokens" => 497,
            "reasoning_tokens" => nil
          }
        },
        "metadata" => %{"warnings" => []}
      },
      attrs
    )
  end

  describe "update_llm_call_from_callback/3" do
    setup %{organization_id: organization_id, response: response} do
      llm_call =
        Fixtures.llm_call_fixture(%{
          organization_id: organization_id,
          contact_id: response["contact_id"],
          flow_id: response["flow_id"],
          success: nil,
          conversation_id: nil,
          output_to_user: nil,
          latency: nil,
          input_from_user: "What is Glific?",
          inserted_at: DateTime.add(DateTime.utc_now(), -2, :second)
        })

      %{llm_call: llm_call, response: Map.put(response, "llm_call_id", llm_call.id)}
    end

    test "completes the row inserted at send",
         %{organization_id: organization_id, response: response, llm_call: llm_call} do
      result =
        callback(%{
          "metadata" => %{
            "input_guardrail" => @input_guardrail,
            "output_guardrail" => @output_guardrail
          }
        })

      assert {:ok, updated} =
               LlmCalls.update_llm_call_from_callback(organization_id, result, response)

      assert updated.id == llm_call.id
      assert Repo.aggregate(LlmCall, :count) == 1
      assert updated.success
      assert updated.conversation_id == "conv_123"
      assert updated.input_from_user == "What is Glific?"
      assert updated.input_to_llm == @input_guardrail["input_to_llm"]
      assert updated.input_guardrail == @input_guardrail["validators"]
      assert updated.output_from_llm == @output_guardrail["output_from_llm"]
      assert updated.output_to_user == @output_guardrail["output_to_user"]
      assert updated.output_guardrail == @output_guardrail["validators"]
      assert updated.input_guardrail_triggered
      assert updated.output_guardrail_triggered
      assert updated.provider_response_id == "resp_123"
      assert updated.model == "gpt-5.4-mini"
      assert updated.tokens["total_tokens"] == 497
      assert updated.latency >= 2_000
    end

    test "records a failed call and keeps the conversation id sent",
         %{organization_id: organization_id, response: response, llm_call: llm_call} do
      {:ok, _llm_call} = LlmCalls.update_llm_call(llm_call, %{conversation_id: "conv_sent"})
      result = %{"success" => false, "data" => nil, "error" => "Kaapi failed", "metadata" => %{}}

      assert {:ok, updated} =
               LlmCalls.update_llm_call_from_callback(organization_id, result, response)

      refute updated.success
      assert updated.error == "Kaapi failed"
      assert updated.conversation_id == "conv_sent"
      assert updated.output_to_user == nil
    end

    test "SKIPPED and PASS validators do not trigger",
         %{organization_id: organization_id, response: response} do
      assert {:ok, updated} =
               LlmCalls.update_llm_call_from_callback(
                 organization_id,
                 kaapi_llm_callback(:with_skipped_validator),
                 response
               )

      assert [%{"outcome" => "SKIPPED"}] = updated.input_guardrail
      refute updated.input_guardrail_triggered
      refute updated.output_guardrail_triggered
    end

    test "ignores a duplicate callback for a completed row",
         %{organization_id: organization_id, response: response} do
      {:ok, first} =
        LlmCalls.update_llm_call_from_callback(organization_id, callback(%{}), response)

      assert {:ok, nil} =
               LlmCalls.update_llm_call_from_callback(
                 organization_id,
                 callback(%{"success" => false, "error" => "late"}),
                 response
               )

      assert Repo.get!(LlmCall, first.id).success
      assert Repo.aggregate(LlmCall, :count) == 1
    end

    test "logs a callback that matches no row",
         %{organization_id: organization_id, response: response} do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          assert {:ok, nil} =
                   LlmCalls.update_llm_call_from_callback(
                     organization_id,
                     callback(%{}),
                     Map.put(response, "contact_id", 0)
                   )
        end)

      assert log =~ "LLM call callback matched no row"
    end

    test "a dispatch failure marks a pending row failed but never a completed one",
         %{organization_id: organization_id, response: response, llm_call: llm_call} do
      assert {:ok, failed} = LlmCalls.fail_pending_llm_call(llm_call, "timeout")
      refute failed.success
      assert failed.error == "timeout"

      {:ok, pending} = LlmCalls.update_llm_call(failed, %{success: nil, error: nil})

      {:ok, completed} =
        LlmCalls.update_llm_call_from_callback(organization_id, callback(%{}), response)

      assert {:ok, nil} = LlmCalls.fail_pending_llm_call(pending, "timeout")
      assert Repo.get!(LlmCall, completed.id).success
      assert Repo.get!(LlmCall, completed.id).error == nil
    end

    test "a callback without llm_call_id is ignored",
         %{organization_id: organization_id, response: response, llm_call: llm_call} do
      assert {:ok, nil} =
               LlmCalls.update_llm_call_from_callback(
                 organization_id,
                 callback(%{}),
                 Map.delete(response, "llm_call_id")
               )

      assert Repo.aggregate(LlmCall, :count) == 1
      assert Repo.get!(LlmCall, llm_call.id).success == nil
    end
  end

  test "create_llm_call/1 requires a flow and a contact", %{organization_id: organization_id} do
    assert {:error, changeset} = LlmCalls.create_llm_call(%{organization_id: organization_id})
    assert %{flow_id: ["can't be blank"], contact_id: ["can't be blank"]} = errors_on(changeset)
  end

  describe "Webhook.resume/3" do
    setup %{organization_id: organization_id} do
      {contact, webhook_log, flow} = build_await_context(organization_id)

      llm_call =
        Fixtures.llm_call_fixture(%{
          organization_id: organization_id,
          contact_id: contact.id,
          flow_id: flow.id,
          success: nil
        })

      response = %{
        "contact_id" => contact.id,
        "flow_id" => flow.id,
        "webhook_log_id" => webhook_log.id,
        "llm_call_id" => llm_call.id
      }

      %{llm_call: llm_call, response: response}
    end

    test "leaves the row pending for non-LLM callbacks",
         %{organization_id: organization_id, llm_call: llm_call, response: response} do
      for call_type <- ["stt", "voice_llm"] do
        Webhook.resume(organization_id, callback(%{}), Map.put(response, "call_type", call_type))
        assert Repo.get!(LlmCall, llm_call.id).success == nil
      end
    end

    test "a dropped callback still completes its row",
         %{organization_id: organization_id, llm_call: llm_call, response: response} do
      response = Map.merge(response, %{"webhook_log_id" => -1, "call_type" => "llm"})

      Webhook.resume(
        organization_id,
        kaapi_llm_callback(:with_input_guardrail, llm_call.id),
        response
      )

      llm_call = Repo.get!(LlmCall, llm_call.id)
      assert llm_call.success
      assert llm_call.input_guardrail_triggered
      assert Repo.aggregate(LlmCall, :count) == 1
    end
  end

  describe "monitor queries" do
    setup %{organization_id: organization_id, response: response} do
      assistant = Fixtures.assistant_fixture(%{organization_id: organization_id})

      version =
        Fixtures.assistant_config_version_fixture(%{
          organization_id: organization_id,
          assistant_id: assistant.id
        })

      contact = Fixtures.contact_fixture(%{organization_id: organization_id, name: "Asha Rao"})

      call = fn attrs ->
        Fixtures.llm_call_fixture(
          Map.merge(
            %{
              organization_id: organization_id,
              assistant_id: assistant.id,
              assistant_config_version_id: version.id,
              contact_id: contact.id,
              flow_id: response["flow_id"]
            },
            attrs
          )
        )
      end

      %{assistant: assistant, version: version, contact: contact, call: call}
    end

    test "pending calls are hidden; calls past the wait time show as no_response",
         %{assistant: assistant, call: call} do
      pending = call.(%{success: nil})
      stale = call.(%{success: nil, inserted_at: minutes_ago(2)})
      ok = call.(%{})
      failed = call.(%{success: false, error: "boom"})

      args = %{organization_id: assistant.organization_id, assistant_id: assistant.id}
      ids = args |> LlmCalls.list_llm_calls() |> Enum.map(& &1.id)

      refute pending.id in ids
      assert Enum.sort(ids) == Enum.sort([stale.id, ok.id, failed.id])

      assert LlmCalls.status(pending) == nil
      assert LlmCalls.status(stale) == :no_response
      assert LlmCalls.status(ok) == :success
      assert LlmCalls.status(failed) == :error

      error_ids =
        args
        |> Map.put(:filter, %{has_error: true})
        |> LlmCalls.list_llm_calls()
        |> Enum.map(& &1.id)

      assert Enum.sort(error_ids) == Enum.sort([stale.id, failed.id])
    end

    test "page size is capped at 25", %{assistant: assistant, call: call} do
      for _ <- 1..26, do: call.(%{inserted_at: minutes_ago(2)})

      assert length(
               LlmCalls.list_llm_calls(%{
                 organization_id: assistant.organization_id,
                 assistant_id: assistant.id
               })
             ) == 25

      assert length(
               LlmCalls.list_llm_calls(%{
                 organization_id: assistant.organization_id,
                 assistant_id: assistant.id,
                 opts: %{limit: 100}
               })
             ) ==
               25

      assert length(
               LlmCalls.list_llm_calls(%{
                 organization_id: assistant.organization_id,
                 assistant_id: assistant.id,
                 opts: %{limit: 5}
               })
             ) ==
               5
    end

    test "a thread carries its latest 25 calls; ties between threads sort by key",
         %{assistant: assistant, call: call} do
      calls =
        for minute <- 30..5//-1,
            do: call.(%{conversation_id: "conv_long", inserted_at: minutes_ago(minute)})

      sent_at = minutes_ago(2)
      call.(%{conversation_id: "conv_x", inserted_at: sent_at})
      call.(%{conversation_id: "conv_y", inserted_at: sent_at})

      assert [tie_first, tie_second, long] =
               LlmCalls.list_llm_call_threads(%{
                 organization_id: assistant.organization_id,
                 assistant_id: assistant.id
               })

      assert {tie_first.conversation_id, tie_second.conversation_id} == {"conv_y", "conv_x"}
      assert long.messages_count == 26
      assert Enum.map(long.messages, & &1.id) == calls |> Enum.drop(1) |> Enum.map(& &1.id)
    end

    test "threads group calls by conversation, newest thread first",
         %{assistant: assistant, version: version, contact: contact, call: call} do
      first = call.(%{conversation_id: "conv_a", latency: 1_000, inserted_at: minutes_ago(10)})

      second =
        call.(%{
          conversation_id: "conv_a",
          latency: 3_000,
          input_guardrail_triggered: true,
          inserted_at: minutes_ago(5)
        })

      other = call.(%{conversation_id: "conv_b", inserted_at: minutes_ago(1)})

      assert [thread_b, thread_a] =
               LlmCalls.list_llm_call_threads(%{
                 organization_id: assistant.organization_id,
                 assistant_id: assistant.id
               })

      assert thread_b.conversation_id == "conv_b"
      assert Enum.map(thread_b.messages, & &1.id) == [other.id]

      assert thread_a.conversation_id == "conv_a"
      assert thread_a.messages_count == 2
      assert thread_a.guardrail_triggered_count == 1
      assert thread_a.latency_avg == 2_000
      assert thread_a.contact.id == contact.id
      assert thread_a.assistant_config_version.id == version.id
      assert Enum.map(thread_a.messages, & &1.id) == [first.id, second.id]

      assert [%{conversation_id: "conv_a"}] =
               LlmCalls.list_llm_call_threads(%{
                 organization_id: assistant.organization_id,
                 assistant_id: assistant.id,
                 opts: %{limit: 1, offset: 1}
               })
    end

    test "calls without a conversation id are threads of their own",
         %{organization_id: organization_id, assistant: assistant, call: call} do
      other_contact = Fixtures.contact_fixture(%{organization_id: organization_id})
      a = call.(%{conversation_id: nil, success: false})
      b = call.(%{conversation_id: nil, success: false, contact_id: other_contact.id})

      threads =
        LlmCalls.list_llm_call_threads(%{
          organization_id: assistant.organization_id,
          assistant_id: assistant.id,
          filter: %{has_error: true}
        })

      assert length(threads) == 2

      assert threads |> Enum.map(fn t -> Enum.map(t.messages, & &1.id) end) |> Enum.sort() ==
               Enum.sort([[a.id], [b.id]])
    end

    test "filters by guardrail, date range and contact search",
         %{organization_id: organization_id, assistant: assistant, contact: contact, call: call} do
      other_contact =
        Fixtures.contact_fixture(%{
          organization_id: organization_id,
          name: "Meera Rao",
          phone: "919988776655"
        })

      guarded = call.(%{output_guardrail_triggered: true})
      old = call.(%{inserted_at: DateTime.add(DateTime.utc_now(), -10, :day)})
      by_other = call.(%{contact_id: other_contact.id})

      list = fn filter ->
        %{organization_id: assistant.organization_id, assistant_id: assistant.id, filter: filter}
        |> LlmCalls.list_llm_calls()
        |> Enum.map(& &1.id)
        |> Enum.sort()
      end

      assert list.(%{guardrail_triggered: true}) == [guarded.id]

      from = DateTime.add(DateTime.utc_now(), -1, :day)
      refute old.id in list.(%{date_range: %{from: from}})
      assert old.id in list.(%{})
      assert old.id in list.(%{date_range: nil})

      assert list.(%{term: "asha"}) == Enum.sort([guarded.id, old.id])
      assert list.(%{term: "Asha"}) == list.(%{term: contact.phone})
      assert list.(%{term: "919988776655"}) == [by_other.id]
      assert list.(%{term: "9988776655"}) == [by_other.id]
      assert list.(%{term: "99887 76655"}) == [by_other.id]
    end

    test "stats count the calls the list shows, including p90 latency",
         %{organization_id: organization_id, assistant: assistant, call: call} do
      other_contact = Fixtures.contact_fixture(%{organization_id: organization_id})

      for latency <- 1..10, do: call.(%{latency: latency * 100})

      call.(%{contact_id: other_contact.id, input_guardrail_triggered: true, output_to_user: nil})
      call.(%{success: false, output_to_user: nil, output_guardrail_triggered: true})
      call.(%{success: nil, inserted_at: minutes_ago(5), output_to_user: nil, latency: nil})
      call.(%{success: nil})

      stats = fn filter ->
        LlmCalls.llm_call_stats(%{
          organization_id: assistant.organization_id,
          assistant_id: assistant.id,
          filter: filter
        })
      end

      errors = stats.(%{has_error: true})
      assert errors.input_count == 2
      assert errors.unique_contacts_count == 1

      stats = stats.(%{})
      assert stats.input_count == 13
      assert stats.output_count == 10
      assert stats.input_guardrail_triggered_count == 1
      assert stats.output_guardrail_triggered_count == 1
      assert stats.unique_contacts_count == 2
      assert stats.latency_p90 == 1_000
    end

    test "stats with no calls are zero",
         %{assistant: assistant} do
      assert LlmCalls.llm_call_stats(%{
               organization_id: assistant.organization_id,
               assistant_id: assistant.id
             }) == %{
               input_count: 0,
               output_count: 0,
               input_guardrail_triggered_count: 0,
               output_guardrail_triggered_count: 0,
               unique_contacts_count: 0,
               latency_p90: nil
             }
    end

    test "calls of another organization are not visible", %{assistant: assistant, call: call} do
      call.(%{})
      other_organization = %{organization_id: 2, assistant_id: assistant.id}

      assert LlmCalls.list_llm_calls(other_organization) == []
      assert LlmCalls.list_llm_call_threads(other_organization) == []
      assert LlmCalls.llm_call_stats(other_organization).input_count == 0

      Repo.put_organization_id(2)
      own_organization = %{organization_id: assistant.organization_id, assistant_id: assistant.id}

      assert LlmCalls.list_llm_calls(own_organization) == []
    end
  end

  defp minutes_ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes * 60, :second)
end
