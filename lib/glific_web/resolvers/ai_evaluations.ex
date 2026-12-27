defmodule GlificWeb.Resolvers.AIEvaluations do
  @moduledoc """
  Resolvers for AI Evaluations
  """
  import Glific.SafeLog

  require Logger

  alias Glific.{
    AIEvaluations,
    AIEvaluations.AIEvaluation,
    AIEvaluations.GoldenQA,
    Assistants.AssistantConfigVersion,
    CSV.Encoding,
    Metrics,
    Partners,
    PostHog,
    Repo,
    ThirdParty.Kaapi
  }

  @doc """
  List active Kaapi models available to the organization.
  """
  @spec list_kaapi_models(map(), map(), map()) :: {:ok, list(map())} | {:error, any()}
  def list_kaapi_models(_, _args, %{context: %{current_user: user}}) do
    Kaapi.list_models_with_metadata(user.organization_id)
  end

  # 1MB
  @max_golden_qa_file_size 1 * 1024 * 1024
  @max_golden_qa_unique_items 100
  @create_golden_qa_success_metric "Golden QA Create Success"
  @create_golden_qa_failure_metric "Golden QA Create Failure"
  @ai_evaluation_create_success_metric "AI Evaluation Created"
  @ai_evaluation_create_failure_metric "AI Evaluation Create Failure"
  @improve_prompt_request_metric "AI Evaluation Improve Prompt Requested"
  @improve_prompt_failure_metric "AI Evaluation Improve Prompt Request Failure"

  @doc """
  List AI evaluations from the database.
  """
  @spec list_ai_evaluations(map(), map(), map()) :: {:ok, [AIEvaluation.t()]}
  def list_ai_evaluations(_, args, %{context: %{current_user: user}}) do
    args = Map.put(args, :organization_id, user.organization_id)
    {:ok, AIEvaluations.list_ai_evaluations(args)}
  end

  @doc """
  Count AI evaluations from the database.
  """
  @spec count_ai_evaluations(map(), map(), map()) :: {:ok, non_neg_integer()}
  def count_ai_evaluations(_, args, %{context: %{current_user: user}}) do
    args = Map.put(args, :organization_id, user.organization_id)
    {:ok, AIEvaluations.count_ai_evaluations(args)}
  end

  @doc """
  List golden QAs from the database.
  """
  @spec list_golden_qas(map(), map(), map()) :: {:ok, [GoldenQA.t()]}
  def list_golden_qas(_, args, %{context: %{current_user: user}}) do
    args = Map.put(args, :organization_id, user.organization_id)
    {:ok, AIEvaluations.list_golden_qas(args)}
  end

  @doc """
  Count golden QAs from the database.
  """
  @spec count_golden_qas(map(), map(), map()) :: {:ok, non_neg_integer()}
  def count_golden_qas(_, args, %{context: %{current_user: user}}) do
    args = Map.put(args, :organization_id, user.organization_id)
    {:ok, AIEvaluations.count_golden_qas(args)}
  end

  @doc """
  Create a Golden QA configuration after validating the input.
  """
  @spec create_golden_qa(map(), map(), map()) ::
          {:ok, %{golden_qa: GoldenQA.t()} | %{errors: [%{message: String.t()}]}}
  def create_golden_qa(_, %{input: %{name: name, file: file, duplication_factor: factor}}, %{
        context: %{current_user: user}
      }) do
    dataset = %{
      dataset_name: name,
      file: file,
      duplication_factor: factor
    }

    with :ok <- validate_golden_qa_name(name),
         :ok <- validate_duplication_factor(factor),
         :ok <- validate_golden_qa_file_size(file, user),
         :ok <- normalize_csv_encoding(file),
         {:ok, row_count} <- validate_csv_structure(file),
         :ok <- validate_golden_qa_question_limit(row_count),
         {:upload, {:ok, kaapi_dataset}} <-
           {:upload, upload_dataset(dataset, user.organization_id)} do
      case create_golden_qa_record(kaapi_dataset, name, file, factor, row_count, user) do
        {:ok, %{errors: _} = data} -> {data, "changeset_error"}
        {:ok, data} -> {data, nil}
      end
    else
      {:upload, err} -> golden_qa_error_result(err, "kaapi_error")
      err -> golden_qa_error_result(err, "validation_error")
    end
    |> case do
      {%{errors: _} = data, reason_code} ->
        Metrics.increment(@create_golden_qa_failure_metric, user.organization_id)

        PostHog.capture("golden_qa_upload_failed", %{
          organization_id: user.organization_id,
          reason: reason_code
        })

        {:ok, data}

      {data, nil} ->
        Metrics.increment(@create_golden_qa_success_metric, user.organization_id)
        PostHog.capture("golden_qa_uploaded", %{organization_id: user.organization_id})
        {:ok, data}
    end
  end

  @spec golden_qa_error_result(any(), String.t()) :: {map(), String.t()}
  defp golden_qa_error_result({:error, :timeout}, _default_reason),
    do: {%{errors: [%{message: "Timeout occurred, please try again."}]}, "timeout"}

  defp golden_qa_error_result({:error, %{status: _, body: %{:error => error}}}, _default_reason),
    do: {%{errors: [%{message: error}]}, "kaapi_error"}

  defp golden_qa_error_result({:error, %Ecto.Changeset{} = changeset}, _default_reason),
    do: {%{errors: format_changeset_errors(changeset)}, "changeset_error"}

  defp golden_qa_error_result({:error, msg}, default_reason) when is_binary(msg),
    do: {%{errors: [%{message: msg}]}, default_reason}

  defp golden_qa_error_result(_err, _default_reason) do
    {%{errors: [%{message: "An unknown error occurred, please contact Glific support."}]},
     "unknown"}
  end

  @spec upload_dataset(map(), non_neg_integer()) :: {:ok, map()} | {:error, any()}
  defp upload_dataset(dataset, organization_id),
    do: Kaapi.upload_evaluation_dataset_v2(dataset, organization_id)

  @spec create_golden_qa_record(
          map(),
          String.t(),
          Plug.Upload.t(),
          integer(),
          non_neg_integer(),
          map()
        ) ::
          {:ok, %{golden_qa: GoldenQA.t()}} | {:ok, %{errors: [%{message: String.t()}]}}
  defp create_golden_qa_record(kaapi_dataset, name, file, factor, row_count, user) do
    case AIEvaluations.create_golden_qa(%{
           name: name,
           dataset_id: kaapi_dataset.dataset_id,
           duplication_factor: factor,
           file_name: file.filename,
           organization_id: user.organization_id,
           total_items: Map.get(kaapi_dataset, :original_items, row_count)
         }) do
      {:ok, golden_qa} ->
        {:ok, %{golden_qa: golden_qa}}

      {:error, %Ecto.Changeset{} = changeset} ->
        cleanup_orphaned_kaapi_dataset(kaapi_dataset.dataset_id, user.organization_id)
        errors = format_changeset_errors(changeset)
        {:ok, %{errors: errors}}
    end
  end

  @spec cleanup_orphaned_kaapi_dataset(non_neg_integer() | String.t(), non_neg_integer()) :: :ok
  defp cleanup_orphaned_kaapi_dataset(dataset_id, organization_id) do
    case Kaapi.delete_evaluation_dataset(dataset_id, organization_id) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Glific.log_exception(%Kaapi.Error{
          message: "Failed to delete orphaned Kaapi dataset",
          organization_id: organization_id,
          reason: safe_inspect(reason)
        })

        # Returning ok as we don't want to block the main flow
        :ok
    end
  end

  @spec format_changeset_errors(Ecto.Changeset.t()) :: [%{message: String.t()}]
  defp format_changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.map(fn {field, messages} ->
      %{message: "#{field}: #{Enum.join(messages, "; ")}"}
    end)
  end

  @golden_qa_csv_escape_max_lines 1000

  # Kaapi is handed these bytes straight off disk, so the BOM has to go from the
  # file itself and not just from the stream we validate.
  @spec normalize_csv_encoding(struct()) :: :ok | {:error, String.t()}
  defp normalize_csv_encoding(%{path: path}) do
    with {:ok, contents} <- File.read(path),
         :ok <- Encoding.validate(contents),
         :ok <- File.write(path, String.replace_prefix(contents, "\uFEFF", "")) do
      :ok
    else
      {:error, posix} when is_atom(posix) -> {:error, "Unable to parse the uploaded CSV file"}
      error -> error
    end
  end

  @spec validate_csv_structure(struct()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  defp validate_csv_structure(%{path: path}) do
    path
    |> File.stream!()
    |> CSV.decode!(headers: false, escape_max_lines: @golden_qa_csv_escape_max_lines)
    |> Enum.reduce_while({:await_header, 0}, fn
      row, {:await_header, _} ->
        if row == ["question", "answer"] do
          {:cont, {:count, 0}}
        else
          {:halt, {:error, "CSV must have exactly two columns: 'question' and 'answer'"}}
        end

      _row, {:count, n} ->
        {:cont, {:count, n + 1}}
    end)
    |> case do
      {:count, n} -> {:ok, n}
      {:await_header, _} -> {:error, "The uploaded CSV file is empty"}
      {:error, _} = err -> err
    end
  rescue
    e in CSV.StrayEscapeCharacterError ->
      {:error,
       "Row #{e.line} of the CSV has an unescaped \" character inside a field, for example: " <>
         "He said \"hi\" to me. Wrap the whole field in quotes and double up the inner quotes " <>
         "to fix it, for example: \"He said \"\"hi\"\" to me\"."}

    e in CSV.EscapeSequenceError ->
      {:error,
       "Row #{escape_sequence_error_row(e)} of the CSV has a malformed quoted field (a value " <>
         "wrapped in double quotes, for example: \"This is an answer\") — check for a missing " <>
         "closing quote, for example: \"This answer never closes. If the field is legitimately " <>
         "longer than #{@golden_qa_csv_escape_max_lines} lines, please reduce it to under " <>
         "#{@golden_qa_csv_escape_max_lines} lines."}

    _ ->
      {:error, "Unable to parse the uploaded CSV file"}
  end

  @spec escape_sequence_error_row(Exception.t()) :: String.t()
  defp escape_sequence_error_row(%CSV.EscapeSequenceError{message: message}) do
    case Regex.run(~r/on line (\d+)/, message) do
      [_match, row] -> row
      _ -> "unknown"
    end
  end

  @spec validate_golden_qa_question_limit(non_neg_integer()) :: :ok | {:error, String.t()}
  defp validate_golden_qa_question_limit(count) do
    if count <= @max_golden_qa_unique_items do
      :ok
    else
      {:error,
       "The CSV contains #{count} questions, which exceeds the maximum allowed limit of " <>
         "#{@max_golden_qa_unique_items} unique questions. Please reduce the number of " <>
         "questions in the CSV."}
    end
  end

  @spec validate_golden_qa_name(String.t()) :: :ok | {:error, String.t()}
  defp validate_golden_qa_name(name) do
    if Regex.match?(~r/^[a-z0-9_]+$/, name),
      do: :ok,
      else: {:error, "Name can only contain lowercase alphanumeric characters and underscores"}
  end

  @spec validate_duplication_factor(integer()) :: :ok | {:error, String.t()}
  defp validate_duplication_factor(factor) when factor in 1..5, do: :ok

  defp validate_duplication_factor(_factor),
    do: {:error, "Duplication factor must be between 1 and 5"}

  @spec validate_golden_qa_file_size(struct(), map()) :: :ok | {:error, String.t()}
  defp validate_golden_qa_file_size(%{path: path}, %{id: id, organization_id: organization_id}) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= @max_golden_qa_file_size ->
        :ok

      {:ok, %{size: _size}} ->
        {:error, "File size must not exceed 1MB"}

      {:error, reason} ->
        Logger.error(
          "Create Golden QA: User ID: #{id}: Org ID: #{organization_id}: Unable to read uploaded file for size validation due to #{safe_inspect(reason)}"
        )

        {:error, "Unable to read uploaded file for size validation"}
    end
  end

  @doc """
  Get Golden QA dataset details with optional signed URL.
  Only fetches from Kaapi if include_signed_url is true to minimize network hops.
  """
  @spec get_golden_qa(map(), map(), map()) ::
          {:ok, %{golden_qa: map()} | %{errors: [%{message: String.t()}]}}
  def get_golden_qa(_, %{id: golden_qa_id, include_signed_url: include_signed_url}, %{
        context: %{current_user: user}
      }) do
    with {:ok, golden_qa} <-
           Repo.fetch_by(GoldenQA, %{id: golden_qa_id, organization_id: user.organization_id}),
         {:ok, kaapi_data} <- fetch_kaapi_dataset(golden_qa, user, include_signed_url) do
      golden_qa_map =
        golden_qa
        |> Map.from_struct()
        |> maybe_put_signed_url(kaapi_data)

      if include_signed_url do
        Metrics.increment("Golden QA Downloaded", user.organization_id)

        PostHog.capture("golden_qa_downloaded", %{
          organization_id: user.organization_id,
          golden_qa_id: golden_qa_id
        })
      end
      {:ok, %{golden_qa: golden_qa_map}}
    else
      {:error, [_, "Resource not found"]} ->
        {:ok, %{errors: [%{message: "Golden QA not found."}]}}

      {:error, error} when is_binary(error) ->
        {:ok, %{errors: [%{message: error}]}}

      {:error, _} ->
        {:ok,
         %{errors: [%{message: "An unknown error occurred, please contact Glific support."}]}}
    end
  end

  @spec maybe_put_signed_url(map(), map()) :: map()
  defp maybe_put_signed_url(golden_qa_map, %{} = kaapi_data) do
    case Map.get(kaapi_data, :signed_url) do
      nil -> golden_qa_map
      signed_url -> Map.put(golden_qa_map, :signed_url, signed_url)
    end
  end

  @spec fetch_kaapi_dataset(map(), map(), boolean()) ::
          {:ok, map()} | {:error, String.t()}
  defp fetch_kaapi_dataset(_golden_qa, _user, false), do: {:ok, %{}}

  defp fetch_kaapi_dataset(golden_qa, user, true) do
    case Kaapi.get_dataset(golden_qa.dataset_id, user.organization_id, true) do
      {:ok, %{signed_url: signed_url}} ->
        {:ok, %{signed_url: signed_url}}

      {:error, :timeout} ->
        {:error, "Timeout occurred, please try again."}

      {:error, %{status: _, body: %{error: error}}} ->
        {:error, error}

      {:error, msg} when is_binary(msg) ->
        {:error, msg}

      {:error, _} ->
        {:error, "An unknown error occurred, please contact Glific support."}
    end
  end

  @doc """
  Fetch evaluation scores for a given AI evaluation from Kaapi.
  """
  @spec get_evaluation_scores(map(), map(), map()) ::
          {:ok, %{scores: map()} | %{errors: [%{message: String.t()}]}}
  def get_evaluation_scores(_, %{id: evaluation_id} = args, %{context: %{current_user: user}}) do
    case AIEvaluations.get_evaluation_scores(
           evaluation_id,
           user.organization_id,
           args[:export_format] || "row"
         ) do
      {:ok, %{data: data}} ->
        PostHog.capture("eval_scores_downloaded", %{
          organization_id: user.organization_id,
          evaluation_id: evaluation_id
        })

        {:ok, %{scores: data}}

      {:error, :timeout} ->
        {:ok, %{errors: [%{message: "Timeout occurred, please try again."}]}}

      {:error, [_, "Resource not found"]} ->
        {:ok, %{errors: [%{message: "Evaluation not found."}]}}

      {:error, msg} when is_binary(msg) ->
        {:ok, %{errors: [%{message: msg}]}}

      {:error, _} ->
        {:ok,
         %{errors: [%{message: "An unknown error occurred, please contact Glific support."}]}}
    end
  end

  @known_ai_evaluation_statuses ~w(processing failed completed)

  @doc """
  Create an AI Evaluation by sending the input to Kaapi, storing the result in the DB,
  and returning the evaluation.
  """
  @spec create_evaluation(map(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def create_evaluation(_, %{input: input}, %{context: %{current_user: user}}) do
    duplication_factor = Map.get(input, :duplication_factor) || 1

    with {:duplication_factor, :ok} <-
           {:duplication_factor, validate_duplication_factor(duplication_factor)},
         {:name, {:error, _}} <-
           {:name,
            Repo.fetch_by(AIEvaluation, %{
              name: input.evaluation_name,
              organization_id: user.organization_id
            })},
         {:assistant_config_version, {:ok, config_version}} <-
           {:assistant_config_version,
            Repo.fetch_by(AssistantConfigVersion, %{
              id: input.config_id,
              organization_id: user.organization_id
            })},
         {:config_ready, true} <- {:config_ready, evaluable_config_version?(config_version)},
         {:config_current, true} <- {:config_current, is_nil(config_version.deprecated_at)},
         config_version = Repo.preload(config_version, :assistant),
         {:golden_qa, {:ok, golden_qa}} <-
           {:golden_qa,
            Repo.fetch_by(GoldenQA, %{
              id: input.golden_qa_id,
              organization_id: user.organization_id
            })},
         kaapi_input = %{
           experiment_name: input.evaluation_name,
           config_id: config_version.assistant.kaapi_uuid,
           config_version: config_version.kaapi_version_number,
           dataset_id: golden_qa.dataset_id
         },
         {:ok, kaapi_response} <-
           run_kaapi_evaluation(kaapi_input, duplication_factor, user.organization_id),
         {:kaapi_response, {:ok, data}} <-
           {:kaapi_response, validate_kaapi_evaluation_response(kaapi_response)},
         {:status, {:ok, status}} <- {:status, parse_ai_evaluation_status(data.status)},
         {:ok, evaluation} <-
           AIEvaluations.create_ai_evaluation(%{
             name: input.evaluation_name,
             status: status,
             failure_reason: (data.status == "failed" && Map.get(data, :error_message)) || nil,
             kaapi_evaluation_id: data.id,
             duplication_factor: duplication_factor,
             golden_qa_id: input.golden_qa_id,
             assistant_config_version_id: input.config_id,
             organization_id: user.organization_id
           }) do
      Metrics.increment(@ai_evaluation_create_success_metric, user.organization_id)

      PostHog.capture("eval_created", %{
        organization_id: user.organization_id,
        assistant_config_version_id: input.config_id,
        golden_qa_id: input.golden_qa_id
      })

      {:ok, %{evaluation: evaluation}}
    else
      {:duplication_factor, {:error, msg}} ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "validation_error"
        })

        {:error, msg}

      {:name, {:ok, _}} ->
        {:error, "An evaluation with this name already exists. Please choose a different name."}

      {:assistant_config_version, {:error, _}} ->
        {:error, "The specified config version does not exist."}

      {:config_ready, false} ->
        {:error, "The specified config version is not ready to be evaluated."}

      {:config_current, false} ->
        {:error, "A deprecated version cannot be evaluated"}

      {:golden_qa, {:error, _}} ->
        {:error,
         "The specified Golden QA dataset does not exist or does not belong to your organization."}

      {:kaapi_response, {:error, msg}} ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "invalid_kaapi_response"
        })

        {:error, msg}

      {:status, {:error, msg}} ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "invalid_evaluation_status"
        })

        {:error, msg}

      {:error, :timeout} ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "timeout"
        })

        {:error, "Timeout occurred, please try again."}

      {:error, %{body: %{:error => error}}} ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "kaapi_error"
        })

        {:error, error}

      {:error, msg} when is_binary(msg) ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "kaapi_error"
        })

        {:error, msg}

      {:error, _} ->
        Metrics.increment(@ai_evaluation_create_failure_metric, user.organization_id)

        PostHog.capture("eval_create_failed", %{
          organization_id: user.organization_id,
          reason: "unknown"
        })

        {:error, "An unknown error occurred, please contact Glific support."}
    end
  end

  @spec run_kaapi_evaluation(map(), integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, any()}
  defp run_kaapi_evaluation(kaapi_input, duplication_factor, organization_id) do
    organization = Partners.organization(organization_id)
    callback_url = Glific.api_callback_base(organization.shortcode) <> "/kaapi/evaluation_run"

    kaapi_input
    |> Map.put(:callback_url, callback_url)
    |> Map.put(:duplication_factor, duplication_factor)
    |> Kaapi.create_evaluation_v2(organization_id)
  end

  @spec evaluable_config_version?(AssistantConfigVersion.t()) :: boolean()
  defp evaluable_config_version?(config_version),
    do: config_version.status == :ready and not is_nil(config_version.kaapi_version_number)

  @spec parse_ai_evaluation_status(String.t()) :: {:ok, atom()} | {:error, String.t()}
  defp parse_ai_evaluation_status(status) when status in @known_ai_evaluation_statuses,
    do: {:ok, String.to_existing_atom(status)}

  defp parse_ai_evaluation_status(status),
    do: {:error, "Unexpected evaluation status received from Kaapi: #{status}"}

  @spec validate_kaapi_evaluation_response(map()) :: {:ok, map()} | {:error, String.t()}
  defp validate_kaapi_evaluation_response(%{data: %{status: _status, id: _id} = data}),
    do: {:ok, data}

  defp validate_kaapi_evaluation_response(response) do
    Glific.log_exception(%Kaapi.Error{
      message: "Kaapi evaluation creation returned an unexpected response shape",
      reason: safe_inspect(response)
    })

    {:error, "Invalid evaluation response received from Kaapi."}
  end

  @doc """
  Requests a v2 (native-judge) prompt improvement from Kaapi for a completed
  evaluation. Returns `status: "pending"`; Kaapi's callback creates the new
  config version asynchronously.
  """
  @spec improve_evaluation_prompt(map(), map(), map()) :: {:ok, map()}
  def improve_evaluation_prompt(_, %{evaluation_id: evaluation_id}, %{
        context: %{current_user: user}
      }) do
    case AIEvaluations.request_improve_prompt(evaluation_id, user.organization_id) do
      {:ok, status} ->
        Metrics.increment(@improve_prompt_request_metric, user.organization_id)
        {:ok, %{improve_prompt: status}}

      {:error, [_, "Resource not found"]} ->
        {:ok, %{errors: [%{message: "Evaluation not found."}]}}

      {:error, :timeout} ->
        Metrics.increment(@improve_prompt_failure_metric, user.organization_id)
        {:ok, %{errors: [%{message: "Timeout occurred, please try again."}]}}

      {:error, %{body: %{:error => error}}} ->
        Metrics.increment(@improve_prompt_failure_metric, user.organization_id)
        {:ok, %{errors: [%{message: error}]}}

      {:error, msg} when is_binary(msg) ->
        Metrics.increment(@improve_prompt_failure_metric, user.organization_id)
        {:ok, %{errors: [%{message: msg}]}}

      {:error, _} ->
        Metrics.increment(@improve_prompt_failure_metric, user.organization_id)

        {:ok,
         %{errors: [%{message: "An unknown error occurred, please contact Glific support."}]}}
    end
  end
end
