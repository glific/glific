defmodule Glific.OpenAI.ChatCompletionsTest do
  use Glific.DataCase

  alias Glific.OpenAI
  alias Glific.OpenAI.ChatCompletions

  @url "https://api.openai.com/v1/chat/completions"

  defp mock_response(response) do
    test_pid = self()

    Tesla.Mock.mock(fn %{method: :post, url: @url, body: body} ->
      send(test_pid, {:request_body, Jason.decode!(body)})
      response
    end)
  end

  defp parse(params \\ %{}),
    do: ChatCompletions.parse("api_key", Map.merge(%{"question_text" => "hi"}, params))

  describe "parse/2" do
    test "sends the default sampling params, the configured model and no system prompt" do
      mock_response(%Tesla.Env{
        status: 200,
        body: %{"choices" => [%{"message" => %{"content" => "ok"}}]}
      })

      assert {:ok, "ok"} = parse(%{"prompt" => nil, "temperature" => 0.2})
      assert_received {:request_body, body}
      assert body["model"] == Application.fetch_env!(:glific, OpenAI)[:gpt_model]
      assert body["temperature"] == 0.2
      assert body["top_p"] == 1
      assert body["messages"] == [%{"role" => "user", "content" => "hi"}]
    end

    test "returns the refusal when there is no content" do
      mock_response(%Tesla.Env{
        status: 200,
        body: %{"choices" => [%{"message" => %{"content" => nil, "refusal" => "No."}}]}
      })

      assert {:error, "No."} = parse()
    end

    test "returns an error for empty choices" do
      mock_response(%Tesla.Env{status: 200, body: %{"choices" => []}})
      assert {:error, "Got empty response" <> _} = parse()
    end

    test "returns an error for an unexpected body" do
      mock_response(%Tesla.Env{status: 200, body: %{"output" => []}})
      assert {:error, "Got different response" <> _} = parse()
    end

    test "returns the provider message on a 4xx" do
      mock_response(%Tesla.Env{status: 400, body: %{"error" => %{"message" => "Bad model"}}})
      assert {:error, "Bad model"} = parse()
    end

    test "returns an error on a 5xx" do
      mock_response(%Tesla.Env{status: 500, body: "oops"})
      assert {:error, "Invalid response" <> _} = parse()
    end
  end

  describe "gpt_vision/1" do
    test "sends the prompt and image url on the configured model" do
      mock_response(%Tesla.Env{
        status: 200,
        body: %{"choices" => [%{"message" => %{"content" => "a sunset"}}]}
      })

      assert {:ok, "a sunset"} =
               ChatCompletions.gpt_vision(%{"prompt" => "what is it", "url" => "https://x/y.jpg"})

      assert_received {:request_body, body}
      assert body["model"] == Application.fetch_env!(:glific, OpenAI)[:gpt_model]

      assert [%{"content" => [%{"text" => "what is it"}, %{"image_url" => image_url}]}] =
               body["messages"]

      assert image_url == %{"url" => "https://x/y.jpg", "detail" => "high"}
    end
  end

  describe "parse_response_format/1" do
    test "pins the model for json_schema and passes json_object and none through" do
      assert {:ok, %{"model" => "gpt-4o-2024-08-06"}} =
               ChatCompletions.parse_response_format(%{
                 "response_format" => %{"type" => "json_schema"}
               })

      json_object = %{"response_format" => %{"type" => "json_object"}}
      assert {:ok, ^json_object} = ChatCompletions.parse_response_format(json_object)

      assert {:ok, %{"response_format" => nil}} =
               ChatCompletions.parse_response_format(%{"response_format" => nil})

      assert {:ok, %{"response_format" => nil}} = ChatCompletions.parse_response_format(%{})
    end

    test "rejects other format types" do
      assert {:error, "response_format type should be" <> _} =
               ChatCompletions.parse_response_format(%{"response_format" => %{"type" => "text"}})
    end
  end
end
