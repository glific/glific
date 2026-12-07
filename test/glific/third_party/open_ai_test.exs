defmodule Glific.OpenAITest do
  use Glific.DataCase

  alias Glific.OpenAI

  @responses_url "https://api.openai.com/v1/responses"
  @text_input [%{"type" => "input_text", "text" => "hello"}]

  defp output(parts), do: %{"output" => [%{"type" => "message", "content" => parts}]}

  defp mock_and_capture(response) do
    test_pid = self()

    Tesla.Mock.mock(fn %{method: :post, url: @responses_url, body: body} ->
      send(test_pid, {:request_body, Jason.decode!(body)})
      response
    end)
  end

  defp request_body(params) do
    mock_and_capture(%Tesla.Env{
      status: 200,
      body: output([%{"type" => "output_text", "text" => "ok"}])
    })

    assert {:ok, "ok"} = OpenAI.responses(params)
    assert_received {:request_body, body}
    body
  end

  describe "resolve_model/1" do
    test "replaces deprecated models" do
      assert OpenAI.resolve_model("gpt-5") == "gpt-6.2-sol"
      assert OpenAI.resolve_model("gpt-4o") == "gpt-6-luna"
      assert OpenAI.resolve_model("gpt-4o-mini") == "gpt-6-luna"
      assert OpenAI.resolve_model("gpt-4.1") == "gpt-6-luna"
      assert OpenAI.resolve_model("gpt-4.1-mini") == "gpt-6-luna"
      assert OpenAI.resolve_model("gpt-4.1-nano") == "gpt-6-luna"
    end

    test "replaces dated snapshots of deprecated models" do
      assert OpenAI.resolve_model("gpt-4o-2024-08-06") == "gpt-6-luna"
      assert OpenAI.resolve_model("gpt-4o-mini-2024-07-18") == "gpt-6-luna"
      assert OpenAI.resolve_model("gpt-5-2025-08-07") == "gpt-6.2-sol"
    end

    test "keeps other models and falls back to the configured model" do
      assert OpenAI.resolve_model("gpt-6-luna-2026-10-01") == "gpt-6-luna-2026-10-01"
      assert OpenAI.resolve_model("gpt-6.1-sol") == "gpt-6.1-sol"
      configured_model = Application.fetch_env!(:glific, OpenAI)[:gpt_model]
      assert OpenAI.resolve_model(nil) == OpenAI.resolve_model(configured_model)
    end
  end

  describe "reasoning_model?/1" do
    test "true for gpt-5+ and o-series models" do
      for model <- [
            "gpt-5",
            "gpt-5.1",
            "gpt-5-mini",
            "gpt-6-luna",
            "gpt-6.2-sol",
            "o3",
            "o4-mini"
          ] do
        assert OpenAI.reasoning_model?(model), model
      end
    end

    test "false for chat variants, older models and fine-tunes" do
      for model <- [
            "gpt-5-chat-latest",
            "gpt-4o-2024-05-13",
            "gpt-4-turbo",
            "gpt-3.5-turbo",
            "ft:gpt-4o-mini-2024-07-18:org::abc123"
          ] do
        refute OpenAI.reasoning_model?(model), model
      end
    end
  end

  describe "low_reasoning_effort?/1" do
    test "true for reasoning models except pro ones" do
      assert OpenAI.low_reasoning_effort?("gpt-6-luna")
      assert OpenAI.low_reasoning_effort?("gpt-5.2")
      refute OpenAI.low_reasoning_effort?("gpt-5-pro")
      refute OpenAI.low_reasoning_effort?("gpt-5.2-pro")
      refute OpenAI.low_reasoning_effort?("gpt-4o-2024-05-13")
    end
  end

  describe "parse_response_format/1" do
    test "accepts json_schema with an object, json_object and none" do
      json_schema = %{"type" => "json_schema", "json_schema" => %{"name" => "answer"}}
      assert {:ok, _} = OpenAI.parse_response_format(%{"response_format" => json_schema})

      assert {:ok, _} =
               OpenAI.parse_response_format(%{"response_format" => %{"type" => "json_object"}})

      assert {:ok, %{"response_format" => nil}} = OpenAI.parse_response_format(%{})
    end

    test "rejects json_schema that is not an object" do
      for json_schema <- [nil, "answer"] do
        response_format = %{"type" => "json_schema", "json_schema" => json_schema}

        assert {:error, "json_schema should be an object"} =
                 OpenAI.parse_response_format(%{"response_format" => response_format})
      end

      assert {:error, "json_schema should be an object"} =
               OpenAI.parse_response_format(%{"response_format" => %{"type" => "json_schema"}})
    end

    test "rejects other format types" do
      assert {:error, "response_format type should be" <> _} =
               OpenAI.parse_response_format(%{"response_format" => %{"type" => "text"}})
    end
  end

  describe "responses/1 request" do
    test "sends input, mapped model and low reasoning effort, without sampling params" do
      body =
        request_body(%{
          "input" => @text_input,
          "model" => "gpt-4o",
          "temperature" => 0.7
        })

      assert body["model"] == "gpt-6-luna"
      assert body["input"] == [%{"role" => "user", "content" => @text_input}]
      assert body["reasoning"] == %{"effort" => "low"}
      refute Map.has_key?(body, "temperature")
      refute Map.has_key?(body, "instructions")
      refute Map.has_key?(body, "text")
    end

    test "omits reasoning for models that don't support it" do
      fine_tuned_model = "ft:gpt-4o-mini-2024-07-18:org::abc123"
      body = request_body(%{"input" => @text_input, "model" => fine_tuned_model})
      assert body["model"] == fine_tuned_model
      refute Map.has_key?(body, "reasoning")
    end

    test "omits reasoning for pro models, which reject a low effort" do
      for model <- ["gpt-5-pro", "gpt-5.2-pro"] do
        body = request_body(%{"input" => @text_input, "model" => model})
        refute Map.has_key?(body, "reasoning"), model
      end

      body = request_body(%{"input" => @text_input, "model" => "gpt-5.2"})
      assert body["reasoning"] == %{"effort" => "low"}
    end

    test "returns an error for an invalid response_format without calling OpenAI" do
      Tesla.Mock.mock(fn _env -> flunk("OpenAI should not be called") end)

      assert {:error, "json_schema should be an object"} =
               OpenAI.responses(%{
                 "input" => @text_input,
                 "response_format" => %{"type" => "json_schema", "json_schema" => nil}
               })

      assert {:error, "response_format type should be" <> _} =
               OpenAI.responses(%{"input" => @text_input, "response_format" => %{"type" => "x"}})
    end

    test "sends instructions when given" do
      body = request_body(%{"input" => @text_input, "instructions" => "Be terse."})
      assert body["instructions"] == "Be terse."
    end

    test "converts a json_schema response_format to text.format" do
      schema = %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

      body =
        request_body(%{
          "input" => @text_input,
          "response_format" => %{
            "type" => "json_schema",
            "json_schema" => %{"name" => "answer", "strict" => true, "schema" => schema}
          }
        })

      assert body["text"] == %{
               "format" => %{
                 "type" => "json_schema",
                 "name" => "answer",
                 "strict" => true,
                 "schema" => schema
               }
             }
    end

    test "converts a json_object response_format to text.format" do
      body =
        request_body(%{"input" => @text_input, "response_format" => %{"type" => "json_object"}})

      assert body["text"] == %{"format" => %{"type" => "json_object"}}
    end
  end

  describe "responses/1 response" do
    test "joins output text across message parts" do
      mock_and_capture(%Tesla.Env{
        status: 200,
        body: %{
          "output" => [
            %{"type" => "reasoning", "summary" => []},
            %{
              "type" => "message",
              "content" => [
                %{"type" => "output_text", "text" => "Hello "},
                %{"type" => "output_text", "text" => "world"}
              ]
            }
          ]
        }
      })

      assert {:ok, "Hello world"} = OpenAI.responses(%{"input" => @text_input})
    end

    test "returns a refusal as an error" do
      mock_and_capture(%Tesla.Env{
        status: 200,
        body: output([%{"type" => "refusal", "refusal" => "I can't help with that."}])
      })

      assert {:error, "I can't help with that."} = OpenAI.responses(%{"input" => @text_input})
    end

    test "returns an error when there is no output text" do
      mock_and_capture(%Tesla.Env{status: 200, body: %{"output" => []}})
      assert {:error, "Got empty response" <> _} = OpenAI.responses(%{"input" => @text_input})
    end

    test "returns an error for an unexpected body" do
      mock_and_capture(%Tesla.Env{status: 200, body: %{"choices" => []}})

      assert {:error, "Got different response" <> _} =
               OpenAI.responses(%{"input" => @text_input})
    end

    test "returns the provider message on a 4xx" do
      mock_and_capture(%Tesla.Env{
        status: 400,
        body: %{"error" => %{"message" => "Unsupported parameter: 'temperature'"}}
      })

      assert {:error, "Unsupported parameter: 'temperature'"} =
               OpenAI.responses(%{"input" => @text_input})
    end

    test "returns an error on a 5xx" do
      mock_and_capture(%Tesla.Env{status: 500, body: "oops"})
      assert {:error, "Invalid response" <> _} = OpenAI.responses(%{"input" => @text_input})
    end
  end
end
