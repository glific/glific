defmodule Glific.OpenAI.ChatCompletions do
  @moduledoc """
  OpenAI Chat Completions API calls for the GPT webhooks when the organization does not have
  `open_ai_responses_api_enabled`; `Glific.OpenAI.responses/1` replaces them when it does.
  """

  alias Glific.OpenAI

  @endpoint "https://api.openai.com/v1/chat/completions"

  @default_params %{
    "temperature" => 0.7,
    "top_p" => 1,
    "frequency_penalty" => 0,
    "presence_penalty" => 0
  }

  @spec gpt_model() :: String.t()
  defp gpt_model, do: Application.fetch_env!(:glific, OpenAI)[:gpt_model]

  @doc """
  Send a question, with an optional system prompt, to Chat Completions and return the reply text.
  """
  @spec parse(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def parse(api_key, params) do
    data =
      Map.merge(@default_params, %{
        "messages" => add_prompt(params),
        "model" => params["model"] || gpt_model(),
        "temperature" => params["temperature"],
        "response_format" => params["response_format"]
      })

    post(api_key, data)
  end

  @spec add_prompt(map()) :: list()
  defp add_prompt(params) do
    %{"role" => "user", "content" => params["question_text"]}
    |> add_system_prompt(params)
  end

  @spec add_system_prompt(map(), map()) :: list()
  defp add_system_prompt(message, %{"prompt" => nil} = _params), do: [message]

  defp add_system_prompt(message, params),
    do: [%{"role" => "system", "content" => params["prompt"]}, message]

  @doc """
  Send an image URL and a prompt to Chat Completions and return the reply text.
  """
  @spec gpt_vision(map()) :: {:ok, String.t()} | {:error, String.t()}
  def gpt_vision(params) do
    data = %{
      "model" => Map.get(params, "model", gpt_model()),
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => params["prompt"]},
            %{"type" => "image_url", "image_url" => %{"url" => params["url"], "detail" => "high"}}
          ]
        }
      ],
      "response_format" => params["response_format"]
    }

    post(Glific.get_open_ai_key(), data)
  end

  @spec post(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  defp post(api_key, data) do
    ([Tesla.Middleware.JSON] ++ OpenAI.get_tesla_middlewares(api_key))
    |> Tesla.client()
    |> Tesla.post(@endpoint, data, opts: [adapter: [recv_timeout: 120_000]])
    |> handle_response()
  end

  @spec handle_response(tuple()) :: {:ok, String.t()} | {:error, String.t()}
  defp handle_response(response) do
    case response do
      {:ok, %Tesla.Env{status: 200, body: %{"choices" => []} = body}} ->
        {:error, "Got empty response #{Glific.SafeLog.safe_inspect(body)}"}

      {:ok, %Tesla.Env{status: 200, body: %{"choices" => [choice | _]}}} ->
        case choice["message"]["content"] do
          nil -> {:error, choice["message"]["refusal"]}
          message -> {:ok, message}
        end

      {:ok, %Tesla.Env{status: 200, body: body}} ->
        {:error, "Got different response #{Glific.SafeLog.safe_inspect(body)}"}

      {_status, %Tesla.Env{status: status, body: error}} when status in 400..499 ->
        {:error, get_in(error, ["error", "message"])}

      {_status, response} ->
        {:error, "Invalid response #{Glific.SafeLog.safe_inspect(response)}"}
    end
  end

  @doc """
  Validate the `response_format` option, pinning the model for `json_schema`, which Chat
  Completions supports only from `gpt-4o-2024-08-06`.
  """
  @spec parse_response_format(map()) :: {:ok, map()} | {:error, String.t()}
  def parse_response_format(%{"response_format" => response_format} = fields) do
    case response_format do
      %{"type" => "json_schema"} -> {:ok, Map.put(fields, "model", "gpt-4o-2024-08-06")}
      %{"type" => "json_object"} -> {:ok, fields}
      nil -> {:ok, fields}
      _ -> {:error, "response_format type should be json_schema or json_object"}
    end
  end

  def parse_response_format(fields), do: {:ok, Map.put(fields, "response_format", nil)}
end
