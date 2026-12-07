defmodule Glific.Flows.Webhooks.ParseViaChatGptTest do
  use Glific.DataCase, async: false
  use Oban.Pro.Testing, repo: Glific.Repo

  import Glific.WebhookTestHelpers

  alias Glific.{
    Fixtures,
    Flows.Action,
    Flows.Flow,
    Flows.FlowContext,
    Flows.Webhook,
    Flows.WebhookLog,
    Flows.Webhooks.Dispatcher,
    OpenAI,
    Repo,
    Seeds.SeedsDev
  }

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    FunWithFlags.enable(:open_ai_responses_api_enabled, for_actor: %{organization_id: 1})
    :ok
  end

  # Build a FlowContext linked to the real call_and_wait flow so that
  # FlowContext.wakeup_one/2 can load the flow and advance it after the
  # webhook job completes.
  defp build_context(attrs) do
    contact = Fixtures.contact_fixture(attrs)
    flow = Flow.get_loaded_flow(attrs.organization_id, "published", %{keyword: "call_and_wait"})
    [node | _] = flow.nodes

    flow_attrs = %{
      flow_id: flow.id,
      contact_id: contact.id,
      organization_id: attrs.organization_id
    }

    {:ok, context} =
      FlowContext.create_flow_context(%{
        contact_id: contact.id,
        flow_id: flow.id,
        flow_uuid: flow.uuid,
        organization_id: attrs.organization_id,
        node_uuid: node.uuid,
        is_await_result: true
      })

    {Repo.preload(context, [:contact, :flow]), flow_attrs}
  end

  describe "parse_via_chat_gpt" do
    test "happy path returns success and parsed_msg in webhook log and resumes flow", attrs do
      Tesla.Mock.mock(fn
        %{method: :post, url: "https://api.openai.com/v1/responses"} ->
          %Tesla.Env{
            status: 200,
            body: %{
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{"type" => "output_text", "text" => "This is the parsed message"}
                  ]
                }
              ]
            }
          }
      end)

      {context, flow_attrs} = build_context(attrs)

      action = %Action{
        method: "FUNCTION",
        url: "parse_via_chat_gpt",
        headers: %{"Content-Type" => "application/json"},
        body:
          Jason.encode!(%{
            question_text: "Summarize this",
            gpt_model: "gpt-4",
            prompt: "Be concise"
          }),
        result_name: "filesearch"
      }

      assert Webhook.execute(action, context) == nil

      [%{priority: 0, queue: "gpt_webhook_queue"} | _] =
        all_enqueued(worker: Webhook, prefix: "global")

      Oban.drain_queue(queue: :gpt_webhook_queue)

      # WebhookLog assertions — verify the webhook itself succeeded
      log = List.first(WebhookLog.list_webhook_logs(%{filter: flow_attrs}))
      assert log.status == "Success"
      assert log.response_json["success"] == true
      assert log.response_json["parsed_msg"] != nil

      # Flow execution assertion — verify the flow resumed on the success branch.
      # The call_and_wait success node sends "@results.filesearch.message"; since
      # the parse_via_chat_gpt result has no "message" key, the template expression
      # is rendered as-is, proving the flow engine advanced past the webhook node.
      message = await_flow_message(context.contact_id, "@results.filesearch.message")
      assert message.body == "@results.filesearch.message"
    end

    test "failure - OpenAI returns 500, webhook log records error and flow takes failure branch",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post, url: "https://api.openai.com/v1/responses"} ->
          %Tesla.Env{
            status: 500,
            body: Jason.encode!(%{"error" => %{"message" => "Internal Server Error"}})
          }
      end)

      {context, flow_attrs} = build_context(attrs)

      action = %Action{
        method: "FUNCTION",
        url: "parse_via_chat_gpt",
        headers: %{"Content-Type" => "application/json"},
        body:
          Jason.encode!(%{
            question_text: "Summarize this",
            gpt_model: "gpt-4",
            prompt: "Be concise"
          }),
        result_name: "filesearch"
      }

      assert Webhook.execute(action, context) == nil
      Oban.drain_queue(queue: :gpt_webhook_queue)

      # WebhookLog assertions — verify the webhook recorded the failure
      log = List.first(WebhookLog.list_webhook_logs(%{filter: flow_attrs}))
      assert log != nil
      assert log.status_code == 500 or log.error != nil

      # Flow execution assertion — webhook failure routes to the Failure branch
      message = await_flow_message(context.contact_id, "failure")
      assert message.body == "failure"
    end
  end

  # Dispatch-level tests: exercise call/2 (parsing/validation/response_format handling) directly
  # via the Dispatcher, independent of the Oban/flow-resume path above.
  describe "parse_via_chat_gpt dispatch" do
    test "failed due to empty question_text" do
      assert {:error, _type, "question_text is empty"} =
               Dispatcher.dispatch("parse_via_chat_gpt", %{})
    end

    test "failed due to empty question_text: 2" do
      assert {:error, _type, "question_text is empty"} =
               Dispatcher.dispatch("parse_via_chat_gpt", %{"question_text" => ""})
    end

    test "success with only question_text as params, rest will be defaults" do
      fields = %{
        "question_text" => "get first 10 numbers and their squares, only return min and max"
      }

      Tesla.Mock.mock(fn
        %{url: "https://api.openai.com/v1/responses"} ->
          %Tesla.Env{
            status: 200,
            body: %{
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" =>
                        "1^2 = 1\n2^2 = 4\n3^2 = 9\n4^2 = 16\n5^2 = 25\n6^2 = 36\n7^2 = 49\n8^2 = 64\n9^2 = 81\n10^2 = 100\n\nMin: 1\nMax: 100"
                    }
                  ]
                }
              ]
            }
          }
      end)

      assert {:ok,
              %{
                success: true,
                parsed_msg:
                  "1^2 = 1\n2^2 = 4\n3^2 = 9\n4^2 = 16\n5^2 = 25\n6^2 = 36\n7^2 = 49\n8^2 = 64\n9^2 = 81\n10^2 = 100\n\nMin: 1\nMax: 100"
              }} = Dispatcher.dispatch("parse_via_chat_gpt", fields)
    end

    test "success with response_format as json_object" do
      fields = %{
        "question_text" =>
          "get first 10 numbers and their squares, only return min and max in json",
        "response_format" => %{"type" => "json_object"}
      }

      Tesla.Mock.mock(fn
        %{url: "https://api.openai.com/v1/responses"} ->
          %Tesla.Env{
            status: 200,
            body: %{
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" =>
                        "{\n  \"min\": {\n    \"number\": 1,\n    \"square\": 1\n  },\n  \"max\": {\n    \"number\": 10,\n    \"square\": 100\n  }\n}"
                    }
                  ]
                }
              ]
            }
          }
      end)

      assert {:ok,
              %{
                success: true,
                parsed_msg: %{
                  "min" => %{"square" => 1, "number" => 1},
                  "max" => %{"square" => 100, "number" => 10}
                }
              }} = Dispatcher.dispatch("parse_via_chat_gpt", fields)
    end

    test "success with response_format as json_schema" do
      fields = %{
        "question_text" =>
          "get first 10 numbers and their squares, only return min and max in json",
        "response_format" => %{
          "type" => "json_schema",
          "json_schema" => %{
            "name" => "square_schema",
            "strict" => true,
            "schema" => %{
              "type" => "object",
              "properties" => %{
                "minimum value" => %{"type" => "string"},
                "maximum_value" => %{"type" => "string"}
              },
              "required" => ["minimum value", "maximum_value"],
              "additionalProperties" => false
            }
          }
        }
      }

      Tesla.Mock.mock(fn
        %{url: "https://api.openai.com/v1/responses"} ->
          %Tesla.Env{
            status: 200,
            body: %{
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" => "{\"maximum_value\":\"10\",\"minimum_value\":\"1\"}"
                    }
                  ]
                }
              ]
            }
          }
      end)

      assert {:ok,
              %{success: true, parsed_msg: %{"minimum_value" => "1", "maximum_value" => "10"}}} =
               Dispatcher.dispatch("parse_via_chat_gpt", fields)
    end

    test "sends the question to the Responses API on the configured model, ignoring temperature" do
      test_pid = self()

      Tesla.Mock.mock(fn %{url: "https://api.openai.com/v1/responses", body: body} ->
        send(test_pid, {:request_body, Jason.decode!(body)})

        %Tesla.Env{
          status: 200,
          body: %{
            "output" => [
              %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "ok"}]}
            ]
          }
        }
      end)

      fields = %{"question_text" => "hello", "prompt" => "Be terse.", "temperature" => 0.2}

      assert {:ok, %{success: true, parsed_msg: "ok"}} =
               Dispatcher.dispatch("parse_via_chat_gpt", fields)

      assert_received {:request_body, body}
      configured_model = Application.fetch_env!(:glific, OpenAI)[:gpt_model]
      assert body["model"] == OpenAI.resolve_model(configured_model)
      assert body["instructions"] == "Be terse."

      assert body["reasoning"] ==
               if(OpenAI.low_reasoning_effort?(body["model"]), do: %{"effort" => "low"})

      assert body["input"] == [
               %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "hello"}]}
             ]

      refute Map.has_key?(body, "temperature")
    end
  end

  describe "parse_via_chat_gpt flag lookup" do
    test "reads the flag for the job's organization, not the body's, and keeps the tenant" do
      Tesla.Mock.mock(fn %{url: "https://api.openai.com/v1/responses"} ->
        %Tesla.Env{
          status: 200,
          body: %{
            "output" => [
              %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "ok"}]}
            ]
          }
        }
      end)

      fields = %{"question_text" => "hello", "organization_id" => "999999"}

      assert {:ok, %{success: true, parsed_msg: "ok"}} =
               Dispatcher.dispatch("parse_via_chat_gpt", fields)

      assert Repo.get_organization_id() == 1
    end
  end

  describe "parse_via_chat_gpt without open_ai_responses_api_enabled" do
    setup do
      FunWithFlags.disable(:open_ai_responses_api_enabled, for_actor: %{organization_id: 1})
      :ok
    end

    defp mock_chat_completions(content) do
      test_pid = self()

      Tesla.Mock.mock(fn %{url: "https://api.openai.com/v1/chat/completions", body: body} ->
        send(test_pid, {:request_body, Jason.decode!(body)})
        %Tesla.Env{status: 200, body: %{"choices" => [%{"message" => %{"content" => content}}]}}
      end)
    end

    test "sends the question and prompt to Chat Completions on gpt-4o with temperature 0" do
      mock_chat_completions("ok")
      fields = %{"question_text" => "hello", "prompt" => "Be terse."}

      assert {:ok, %{success: true, parsed_msg: "ok"}} =
               Dispatcher.dispatch("parse_via_chat_gpt", fields)

      assert_received {:request_body, body}
      assert body["model"] == "gpt-4o"
      assert body["temperature"] == 0

      assert body["messages"] == [
               %{"role" => "system", "content" => "Be terse."},
               %{"role" => "user", "content" => "hello"}
             ]
    end

    test "pins gpt-4o-2024-08-06 for a json_schema response_format" do
      mock_chat_completions("{\"answer\": 1}")

      fields = %{
        "question_text" => "hello",
        "model" => "gpt-4o-mini",
        "response_format" => %{"type" => "json_schema", "json_schema" => %{"name" => "answer"}}
      }

      assert {:ok, %{success: true, parsed_msg: %{"answer" => 1}}} =
               Dispatcher.dispatch("parse_via_chat_gpt", fields)

      assert_received {:request_body, body}
      assert body["model"] == "gpt-4o-2024-08-06"
      assert body["messages"] == [%{"role" => "user", "content" => "hello"}]
    end
  end
end
