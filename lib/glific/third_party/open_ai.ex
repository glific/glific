defmodule Glific.OpenAI do
  @moduledoc """
  OpenAI API calls: Responses API text and vision requests, and text to speech.
  """

  alias Glific.GCS.GcsWorker
  alias Glific.Partners

  @endpoint "https://api.openai.com/v1"

  @reasoning_effort "low"

  @model_replacements %{
    "gpt-5" => "gpt-6.2-sol",
    "gpt-4o" => "gpt-6-luna",
    "gpt-4o-mini" => "gpt-6-luna",
    "gpt-4.1" => "gpt-6-luna",
    "gpt-4.1-mini" => "gpt-6-luna",
    "gpt-4.1-nano" => "gpt-6-luna"
  }

  @spec gpt_model() :: String.t()
  defp gpt_model, do: Application.fetch_env!(:glific, __MODULE__)[:gpt_model]

  @doc """
  Model a request is sent to: the given model (or the configured default), with a
  deprecated model, or a dated snapshot of one (e.g. `gpt-4o-2024-08-06`), swapped for its
  replacement.
  """
  @spec resolve_model(String.t() | nil) :: String.t()
  def resolve_model(model) do
    model = model || gpt_model()
    base_model = String.replace(model, ~r/-\d{4}-\d{2}-\d{2}$/, "")
    Map.get(@model_replacements, base_model, model)
  end

  @doc """
  Send a request to the OpenAI Responses API and return the output text.

  `params`: `"input"` (list of content parts, e.g. `input_text`, `input_image`), and optional
  `"model"`, `"instructions"` and `"response_format"` (`json_schema` / `json_object`).

  ## Examples

      iex> Glific.OpenAI.responses(%{"input" => [%{"type" => "input_text", "text" => "hi"}]})
      {:ok, "Hello!"}
  """
  @spec responses(map()) :: {:ok, String.t()} | {:error, String.t()}
  def responses(params) do
    with {:ok, params} <- parse_response_format(params) do
      params
      |> build_request()
      |> post_response(Glific.get_open_ai_key())
    end
  end

  # Reasoning models reject temperature and other sampling params, so none are sent even if the
  # flow sets them.
  @spec build_request(map()) :: map()
  defp build_request(params) do
    model = resolve_model(params["model"])

    %{"model" => model, "input" => [%{"role" => "user", "content" => params["input"]}]}
    |> put_reasoning(model)
    |> put_instructions(params["instructions"])
    |> put_text_format(params["response_format"])
  end

  @doc """
  Whether a model accepts `reasoning.effort`: the gpt-5+ and o-series families, except their
  `-chat` variants. Other models (e.g. gpt-4o snapshots, fine-tunes) reject the parameter.
  """
  @spec reasoning_model?(String.t()) :: boolean()
  def reasoning_model?(model) do
    Regex.match?(~r/^(gpt-[5-9]|o\d)/, model) and not String.contains?(model, "-chat")
  end

  @doc """
  Whether a request to this model gets `reasoning.effort: "low"`: reasoning models except the
  `-pro` ones, which reject a low effort (gpt-5-pro takes only high) and keep their default.
  """
  @spec low_reasoning_effort?(String.t()) :: boolean()
  def low_reasoning_effort?(model),
    do: reasoning_model?(model) and not String.contains?(model, "-pro")

  @spec put_reasoning(map(), String.t()) :: map()
  defp put_reasoning(request, model) do
    if low_reasoning_effort?(model),
      do: Map.put(request, "reasoning", %{"effort" => @reasoning_effort}),
      else: request
  end

  @spec put_instructions(map(), String.t() | nil) :: map()
  defp put_instructions(request, instructions) when instructions in [nil, ""], do: request
  defp put_instructions(request, instructions), do: Map.put(request, "instructions", instructions)

  @spec put_text_format(map(), map() | nil) :: map()
  defp put_text_format(request, %{"type" => "json_schema", "json_schema" => json_schema}),
    do: Map.put(request, "text", %{"format" => Map.put(json_schema, "type", "json_schema")})

  defp put_text_format(request, %{"type" => "json_object"}),
    do: Map.put(request, "text", %{"format" => %{"type" => "json_object"}})

  defp put_text_format(request, _response_format), do: request

  @spec post_response(map(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp post_response(request, api_key) do
    ([Tesla.Middleware.JSON] ++ get_tesla_middlewares(api_key))
    |> Tesla.client()
    |> Tesla.post(@endpoint <> "/responses", request, opts: [adapter: [recv_timeout: 120_000]])
    |> handle_response()
  end

  @spec handle_response(tuple()) :: {:ok, String.t()} | {:error, String.t()}
  defp handle_response(response) do
    case response do
      {:ok, %Tesla.Env{status: 200, body: %{"output" => output} = body}} when is_list(output) ->
        output_text(output, body)

      {:ok, %Tesla.Env{status: 200, body: body}} ->
        {:error, "Got different response #{Glific.SafeLog.safe_inspect(body)}"}

      {_status, %Tesla.Env{status: status, body: error}} when status in 400..499 ->
        {:error, get_in(error, ["error", "message"])}

      {_status, response} ->
        {:error, "Invalid response #{Glific.SafeLog.safe_inspect(response)}"}
    end
  end

  @spec output_text(list(map()), map()) :: {:ok, String.t()} | {:error, String.t()}
  defp output_text(output, body) do
    parts =
      output
      |> Enum.filter(&(&1["type"] == "message"))
      |> Enum.flat_map(&(&1["content"] || []))

    case {for(%{"type" => "output_text", "text" => text} <- parts, do: text),
          for(%{"type" => "refusal", "refusal" => refusal} <- parts, do: refusal)} do
      {[_ | _] = texts, _refusals} -> {:ok, Enum.join(texts)}
      {[], [refusal | _]} -> {:error, refusal}
      {[], []} -> {:error, "Got empty response #{Glific.SafeLog.safe_inspect(body)}"}
    end
  end

  @doc """
  Validate the OpenAI `response_format` option for a webhook request: `json_schema`,
  `json_object` or none. Returns `{:error, reason}` for an unrecognised format type.
  """
  @spec parse_response_format(map()) :: {:ok, map()} | {:error, String.t()}
  def parse_response_format(%{"response_format" => response_format} = fields) do
    case response_format do
      %{"type" => "json_schema", "json_schema" => json_schema} when is_map(json_schema) ->
        {:ok, fields}

      %{"type" => "json_schema"} ->
        {:error, "json_schema should be an object"}

      %{"type" => "json_object"} ->
        {:ok, fields}

      nil ->
        {:ok, fields}

      _ ->
        {:error, "response_format type should be json_schema or json_object"}
    end
  end

  def parse_response_format(fields), do: {:ok, Map.put(fields, "response_format", nil)}

  @doc """
  Decode a GPT response body as JSON, returning the raw string when it is not valid JSON.
  """
  @spec parse_gpt_response(String.t()) :: any()
  def parse_gpt_response(response) do
    case Jason.decode(response) do
      {:ok, decoded_response} ->
        decoded_response

      {:error, _err} ->
        response
    end
  end

  @doc """
  This function makes an API call to the OpenAI and returns the public media URL of the file.
  """
  @spec text_to_speech(non_neg_integer(), String.t(), String.t(), String.t()) :: map()
  def text_to_speech(org_id, text, voice \\ "nova", model \\ "tts-1") do
    url = @endpoint <> "/audio/speech"
    api_key = Glific.get_open_ai_key()

    data = %{
      "model" => model,
      "input" => text,
      "voice" => voice
    }

    middleware = [Tesla.Middleware.JSON] ++ get_tesla_middlewares(api_key)

    middleware
    |> Tesla.client()
    |> Tesla.post(url, data, opts: [adapter: [recv_timeout: 120_000]])
    |> case do
      {:ok, %Tesla.Env{status: 200, body: body}} ->
        uuid = Ecto.UUID.generate()
        path = write_audio_file_locally(body, uuid)

        remote_name = "Gemini/outbound/#{uuid}.mp3"

        {:ok, media_meta} =
          GcsWorker.upload_media(
            path,
            remote_name,
            org_id
          )

        %{media_url: media_meta.url}

      _ ->
        %{success: false, reason: "Could not generate Audio note"}
    end
  end

  # locally downloading the file before uploading it to GCS to get public URL of file to be used at flow level
  @spec write_audio_file_locally(String.t(), String.t()) :: String.t()
  defp write_audio_file_locally(encoded_audio, uuid) do
    path = System.tmp_dir!() <> "#{uuid}.mp3"
    :ok = File.write!(path, encoded_audio)
    path
  end

  @doc """
    Get the API key with existing configurations.
  """
  @spec get_api_key(non_neg_integer()) :: String.t()
  def get_api_key(org_id) do
    {:ok, %{api_key: api_key}} = credentials(org_id)
    api_key
  end

  @spec credentials(non_neg_integer()) :: tuple()
  defp credentials(org_id) do
    organization = Partners.organization(org_id)

    organization.services["open_ai"]
    |> case do
      nil ->
        {:error, "Secret not found."}

      credentials ->
        {:ok, %{api_key: credentials.secrets["api_key"]}}
    end
  end

  @doc """
  This function check if GCS credentials are valid and then proceed to convert text to speech using OpenAI
  """
  @spec text_to_speech_with_open_ai(non_neg_integer(), String.t()) ::
          map()
  def text_to_speech_with_open_ai(org_id, text) do
    organization = Glific.Partners.organization(org_id)
    services = organization.services["google_cloud_storage"]

    with false <- is_nil(services),
         %{media_url: media_url} <- text_to_speech(org_id, text) do
      %{success: true}
      |> Map.put(:media_url, media_url)
      |> Map.put(:translated_text, text)
    else
      true ->
        %{success: false, reason: "GCS is disabled"}

      error ->
        error
    end
  end

  @doc """
  Tesla middlewares for an OpenAI request: bearer auth, telemetry and retries.
  """
  @spec get_tesla_middlewares(String.t()) :: list()
  def get_tesla_middlewares(api_key) do
    [{Tesla.Middleware.Headers, [{"authorization", "Bearer " <> api_key}]}] ++
      get_tesla_telemetry_middlewares()
  end

  @spec get_tesla_telemetry_middlewares :: list()
  defp get_tesla_telemetry_middlewares do
    [
      Tesla.Middleware.KeepRequest,
      Tesla.Middleware.PathParams,
      {Tesla.Middleware.Telemetry, metadata: %{provider: "openai", sampling_scale: 8}}
    ] ++ Glific.get_tesla_retry_middleware()
  end
end
