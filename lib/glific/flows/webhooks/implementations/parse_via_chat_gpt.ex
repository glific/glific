defmodule Glific.Flows.Webhooks.ParseViaChatGpt do
  @moduledoc """
  Parse a message via the OpenAI Responses API (`parse_via_chat_gpt` node).
  """

  use Glific.Flows.Webhooks.Sync, name: "parse_via_chat_gpt"

  alias Glific.Flows.Webhooks.ErrorType
  alias Glific.OpenAI

  @default_model "gpt-6-luna"

  @impl true
  @spec call(map(), Glific.Flows.Webhooks.Behaviour.ctx()) ::
          {:ok, map()} | {:error, ErrorType.t(), String.t()}
  def call(fields, _ctx) do
    with {:ok, params} <- build_params(fields),
         {:ok, params} <- OpenAI.parse_response_format(params),
         {:ok, text} <- OpenAI.responses(params) do
      {:ok,
       %{
         success: true,
         parsed_msg: OpenAI.parse_gpt_response(text)
       }}
    else
      {:error, error_type, message} -> {:error, error_type, message}
      {:error, message} -> {:error, :unknown, message}
    end
  end

  @spec build_params(map()) :: {:ok, map()} | {:error, ErrorType.t(), String.t()}
  defp build_params(fields) do
    if fields["question_text"] in [nil, ""] do
      {:error, :empty_input, "question_text is empty"}
    else
      {:ok,
       %{
         "input" => [%{"type" => "input_text", "text" => fields["question_text"]}],
         "instructions" => fields["prompt"],
         "model" => Map.get(fields, "model", @default_model),
         "response_format" => fields["response_format"]
       }}
    end
  end
end
