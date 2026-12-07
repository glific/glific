defmodule Glific.Flows.Webhooks.ParseViaChatGpt do
  @moduledoc """
  Parse a message via OpenAI (`parse_via_chat_gpt` node): the Responses API with
  `open_ai_responses_api_enabled`, Chat Completions without it.
  """

  use Glific.Flows.Webhooks.Sync, name: "parse_via_chat_gpt"

  alias Glific.{Flags, Partners, Repo}
  alias Glific.Flows.Webhooks.ErrorType
  alias Glific.OpenAI
  alias Glific.OpenAI.ChatCompletions

  @impl true
  @spec call(map(), Glific.Flows.Webhooks.Behaviour.ctx()) ::
          {:ok, map()} | {:error, ErrorType.t(), String.t()}
  def call(fields, ctx) do
    with :ok <- validate_question(fields),
         {:ok, text} <- request(fields, responses_api_enabled?(ctx)) do
      {:ok, %{success: true, parsed_msg: OpenAI.parse_gpt_response(text)}}
    else
      {:error, error_type, message} -> {:error, error_type, message}
      {:error, message} -> {:error, :unknown, message}
    end
  end

  @spec validate_question(map()) :: :ok | {:error, ErrorType.t(), String.t()}
  defp validate_question(fields) do
    if fields["question_text"] in [nil, ""],
      do: {:error, :empty_input, "question_text is empty"},
      else: :ok
  end

  @spec request(map(), boolean()) :: {:ok, String.t()} | {:error, String.t()}
  defp request(fields, true = _responses_api_enabled?) do
    params = %{
      "input" => [%{"type" => "input_text", "text" => fields["question_text"]}],
      "instructions" => fields["prompt"],
      "model" => fields["model"],
      "response_format" => fields["response_format"]
    }

    with {:ok, params} <- OpenAI.parse_response_format(params) do
      OpenAI.responses(params)
    end
  end

  defp request(fields, false = _responses_api_enabled?) do
    params = %{
      "question_text" => fields["question_text"],
      "prompt" => Map.get(fields, "prompt"),
      "model" => Map.get(fields, "model", "gpt-4o"),
      "temperature" => Map.get(fields, "temperature", 0),
      "response_format" => Map.get(fields, "response_format")
    }

    with {:ok, params} <- ChatCompletions.parse_response_format(params) do
      ChatCompletions.parse(Glific.get_open_ai_key(), params)
    end
  end

  @spec responses_api_enabled?(map()) :: boolean()
  defp responses_api_enabled?(ctx) do
    organization_id = ctx[:organization_id] || Repo.get_organization_id()

    Flags.get_flag_enabled(
      :open_ai_responses_api_enabled,
      Partners.organization(organization_id)
    )
  end
end
