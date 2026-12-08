defmodule Glific.Assistants do
  @moduledoc """
  Context module for Assistant and related schemas.
  """
  use Publicist

  import Ecto.Query

  require Logger

  alias Ecto.Multi
  alias Glific.AIEvaluations.AIEvaluation
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.KnowledgeBase
  alias Glific.Assistants.KnowledgeBaseVersion
  alias Glific.Flags
  alias Glific.LlmCalls
  alias Glific.Metrics
  alias Glific.Notifications
  alias Glific.Partners
  alias Glific.Repo
  alias Glific.ThirdParty.Kaapi
  alias Glific.ThirdParty.Kaapi.AssistantCloneWorker

  defmodule Error do
    @moduledoc """
    Custom error module for Assistant failures.
    Reporting these failures to AppSignal lets us detect and fix problems.
    """
    defexception [:message, :reason, :organization_id]
  end

  @timeout_hours 1
  @default_input_guardrails [%{"type" => "pii_remover"}]

  # https://platform.openai.com/docs/assistants/tools/file-search#supported-files
  @assistant_supported_file_extensions [
    "doc",
    "docx",
    "htm",
    "html",
    "md",
    "markdown",
    "pdf",
    "txt"
  ]

  @knowledge_base_version_status_mapping %{
    "SUCCESSFUL" => :completed,
    "FAILED" => :failed,
    "PROCESSING" => :in_progress
  }

  @doc """
  Lists all assistant config versions.
  """
  @spec list_assistant_config_versions() :: list(map())
  def list_assistant_config_versions do
    AssistantConfigVersion
    |> where([v], is_nil(v.deleted_at))
    |> where([v], v.status == :ready)
    |> Repo.all()
    |> Repo.preload(:assistant)
    |> Enum.map(fn version ->
      version
      |> Map.put(:kaapi_uuid, version.assistant.kaapi_uuid)
      |> Map.put(:assistant_name, version.assistant.name)
    end)
    |> Enum.sort_by(& &1.assistant_name)
  end

  @doc """
  Lists all config versions for a given assistant, ordered by major/minor version descending.
  Each version includes an `is_live` boolean indicating whether it is the active version.

  ## Examples

      iex> Glific.Assistants.list_assistant_config_versions(1)
      [%{id: 2, version_label: "1.1", is_live: true, ...}, %{id: 1, version_label: "1.0", is_live: false, ...}]
  """
  @spec list_assistant_config_versions(non_neg_integer()) :: {:ok, list(map())} | {:error, any()}
  def list_assistant_config_versions(assistant_id) do
    with {:ok, assistant} <- Repo.fetch_by(Assistant, %{id: assistant_id}) do
      versions =
        from(v in AssistantConfigVersion,
          where: v.assistant_id == ^assistant_id,
          order_by: [desc: v.major_version, desc: v.minor_version]
        )
        |> Repo.all()
        |> Repo.preload(knowledge_base_versions: :knowledge_base)

      {:ok,
       Enum.map(versions, fn version ->
         %{
           id: version.id,
           major_version: version.major_version,
           minor_version: version.minor_version,
           model: version.model,
           prompt: version.prompt,
           settings: version.settings,
           input_guardrails: version.input_guardrails,
           output_guardrails: version.output_guardrails,
           status: version.status,
           is_live: version.id == assistant.active_config_version_id,
           description: version.description,
           deprecated_at: version.deprecated_at,
           deprecation_reason: version.deprecation_reason,
           vector_store_data: build_vector_store_data(version),
           inserted_at: version.inserted_at,
           updated_at: version.updated_at
         }
       end)}
    end
  end

  @doc """
  Sets a specific config version as the live (active) version for an assistant.
  Only versions with status `:ready` can be set as live.

  A minor (draft) version is promoted to a new major version on publish, leaving the
  draft row untouched in history. A major version (already published) is simply
  re-activated, with no new row created.

  Returns the updated assistant or an error if the version is not found, does not
  belong to the assistant, is deprecated, or is not in `:ready` status.

  ## Examples

      iex> Glific.Assistants.set_live_version(1, 2)
      {:ok, %{id: 1, active_config_version_id: 2, live_version_label: "2.0"}}

      iex> Glific.Assistants.set_live_version(1, 99)
      {:error, ["Glific.Assistants.AssistantConfigVersion", "Resource not found"]}
  """
  @spec set_live_version(non_neg_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, any()}
  def set_live_version(assistant_id, version_id) do
    Repo.transaction(fn ->
      with :ok <- lock_assistant(assistant_id),
           {:ok, assistant} <- Repo.fetch_by(Assistant, %{id: assistant_id}),
           {:ok, version} <-
             Repo.fetch_by(AssistantConfigVersion, %{id: version_id, assistant_id: assistant_id}),
           :ok <- validate_version_ready(version),
           {:ok, result} <- activate_version(assistant, version) do
        result
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Takes the transaction-scoped lock that serialises every write moving an assistant's live
  pointer or stamping its versions as deprecated. Call it inside a transaction.
  """
  @spec lock_assistant(non_neg_integer() | String.t()) :: :ok | {:error, String.t()}
  def lock_assistant(assistant_id) do
    case Integer.parse(to_string(assistant_id)) do
      {id, ""} ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [id])
        :ok

      _ ->
        {:error, "Resource not found"}
    end
  end

  @spec activate_version(Assistant.t(), AssistantConfigVersion.t()) ::
          {:ok, map()} | {:error, any()}
  defp activate_version(assistant, %AssistantConfigVersion{minor_version: 0} = version),
    do: reactivate_version(assistant, version)

  defp activate_version(assistant, version), do: promote_draft_to_major(assistant, version)

  @spec validate_version_ready(AssistantConfigVersion.t()) :: :ok | {:error, String.t()}
  defp validate_version_ready(%AssistantConfigVersion{deprecated_at: %DateTime{}}),
    do: {:error, "A deprecated version cannot be set as live"}

  defp validate_version_ready(%AssistantConfigVersion{status: :ready}), do: :ok

  defp validate_version_ready(_version),
    do: {:error, "Version must be in ready status to be set as live"}

  @spec reactivate_version(Assistant.t(), AssistantConfigVersion.t()) ::
          {:ok, map()} | {:error, any()}
  defp reactivate_version(assistant, version) do
    with {:ok, updated_assistant} <-
           assistant
           |> Assistant.set_active_config_version_changeset(%{
             active_config_version_id: version.id,
             last_evaluation_run_id: latest_evaluation_run_id(version.id)
           })
           |> Repo.update() do
      {:ok,
       %{
         id: updated_assistant.id,
         active_config_version_id: updated_assistant.active_config_version_id,
         live_version_label: AssistantConfigVersion.version_label(version)
       }}
    end
  end

  @spec promote_draft_to_major(Assistant.t(), AssistantConfigVersion.t()) ::
          {:ok, map()} | {:error, any()}
  defp promote_draft_to_major(assistant, version) do
    version = Repo.preload(version, :knowledge_base_versions)
    knowledge_base_version = List.first(version.knowledge_base_versions)

    Multi.new()
    |> Multi.insert(:config_version, build_promoted_config_version_changeset(version))
    |> maybe_link_knowledge_base(knowledge_base_version, version.organization_id)
    |> Multi.update(:updated_assistant, fn %{config_version: config_version} ->
      Assistant.set_active_config_version_changeset(assistant, %{
        active_config_version_id: config_version.id,
        last_evaluation_run_id: latest_evaluation_run_id(version.id)
      })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{updated_assistant: updated_assistant, config_version: config_version}} ->
        {:ok,
         %{
           id: updated_assistant.id,
           active_config_version_id: updated_assistant.active_config_version_id,
           live_version_label: AssistantConfigVersion.version_label(config_version)
         }}

      {:error, _failed, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @spec build_promoted_config_version_changeset(AssistantConfigVersion.t()) :: Ecto.Changeset.t()
  defp build_promoted_config_version_changeset(version) do
    AssistantConfigVersion.changeset(%AssistantConfigVersion{}, %{
      assistant_id: version.assistant_id,
      organization_id: version.organization_id,
      description: version.description,
      prompt: version.prompt,
      model: version.model,
      provider: version.provider,
      settings: version.settings,
      input_guardrails: version.input_guardrails,
      output_guardrails: version.output_guardrails,
      status: version.status,
      kaapi_version_number: version.kaapi_version_number,
      bump_type: :major
    })
  end

  @spec latest_evaluation_run_id(non_neg_integer()) :: non_neg_integer() | nil
  defp latest_evaluation_run_id(assistant_config_version_id) do
    AIEvaluation
    |> where(
      [e],
      e.assistant_config_version_id == ^assistant_config_version_id and e.status == :completed
    )
    |> order_by([e], desc: e.inserted_at, desc: e.id)
    |> select([e], e.id)
    |> limit(1)
    |> Repo.one()
  end

  @doc "Sets the last evaluation run on the assistant whose active config version matches the given config version id"
  @spec set_last_evaluation_run(non_neg_integer(), non_neg_integer()) :: :ok
  def set_last_evaluation_run(assistant_config_version_id, evaluation_id) do
    Assistant
    |> where([a], a.active_config_version_id == ^assistant_config_version_id)
    |> Repo.update_all(
      set: [last_evaluation_run_id: evaluation_id, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  Says whether the live version of a preloaded assistant (`:config_versions` and
  `active_config_version: :knowledge_base_versions`) can be copied to `model`, or why not.
  """
  @spec copy_eligibility(Assistant.t(), String.t() | nil) :: :copy | {:skip, atom()}
  def copy_eligibility(%Assistant{active_config_version: nil}, _model),
    do: {:skip, :no_live_version}

  def copy_eligibility(%Assistant{active_config_version: live} = assistant, model) do
    cond do
      live.model == model and pii_guardrail?(live) ->
        {:skip, :already_current}

      Enum.any?(assistant.config_versions, &(&1.status == :in_progress)) ->
        {:skip, :version_in_progress}

      legacy_knowledge_base?(live) ->
        {:skip, :legacy_knowledge_base}

      is_nil(assistant.kaapi_uuid) ->
        {:skip, :kaapi_uuid_missing}

      knowledge_base_pending?(live) ->
        {:skip, :knowledge_base_not_ready}

      true ->
        :copy
    end
  end

  @doc """
  Copies the live version of an assistant into a new major version on `model` with the PII
  guardrail ensured, registers it with Kaapi and makes it live only once Kaapi accepts it.

  `params` carries `:model` and `:expected_live_version_id`; the copy is refused with
  `{:skip, :live_version_changed}` when the assistant is live on another version. A failed
  Kaapi call leaves the new version `:failed` and the live version untouched.
  """
  @spec copy_live_version(non_neg_integer(), map()) ::
          {:ok, map()}
          | {:skip, atom()}
          | {:skip, :live_version_changed, non_neg_integer()}
          | {:error, %{reason: String.t(), failed_version_id: non_neg_integer() | nil}}
  def copy_live_version(
        assistant_id,
        %{model: model, expected_live_version_id: expected} = params
      ) do
    with {:ok, assistant} <- Repo.fetch_by(Assistant, %{id: assistant_id}),
         assistant = preload_for_copy(assistant),
         :ok <- ensure_live_version(assistant, expected),
         :copy <- copy_eligibility(assistant, model),
         {:ok, kaapi_config, dropped_settings} <- build_copy_config(assistant, model, params) do
      insert_and_activate_copy(assistant, kaapi_config, dropped_settings)
    else
      {:skip, reason} -> {:skip, reason}
      {:error, reason} -> {:error, %{reason: copy_error_reason(reason), failed_version_id: nil}}
    end
  end

  @spec ensure_live_version(Assistant.t(), non_neg_integer()) :: :ok | {:skip, atom()}
  defp ensure_live_version(%Assistant{active_config_version_id: expected}, expected), do: :ok
  defp ensure_live_version(_assistant, _expected), do: {:skip, :live_version_changed}

  @doc "Previews what copying the live version to `model` would change, without writing anything."
  @spec preview_copy(Assistant.t(), String.t()) ::
          {:ok, %{pii_added: boolean(), dropped_settings: [String.t()]}} | {:error, String.t()}
  def preview_copy(%Assistant{active_config_version: live} = assistant, model) do
    with {:ok, _settings, dropped_settings} <-
           copy_settings(live, model, assistant.organization_id) do
      {:ok, %{pii_added: not pii_guardrail?(live), dropped_settings: dropped_settings}}
    end
  end

  @spec preload_for_copy(Assistant.t()) :: Assistant.t()
  defp preload_for_copy(assistant),
    do:
      Repo.preload(assistant, [
        :config_versions,
        active_config_version: :knowledge_base_versions
      ])

  @spec pii_guardrail?(AssistantConfigVersion.t()) :: boolean()
  defp pii_guardrail?(config_version),
    do: Enum.any?(config_version.input_guardrails, &(&1["type"] == "pii_remover"))

  @spec legacy_knowledge_base?(AssistantConfigVersion.t()) :: boolean()
  defp legacy_knowledge_base?(config_version),
    do: Enum.any?(config_version.knowledge_base_versions, &is_nil(&1.kaapi_job_id))

  @spec knowledge_base_pending?(AssistantConfigVersion.t()) :: boolean()
  defp knowledge_base_pending?(config_version),
    do: Enum.any?(config_version.knowledge_base_versions, &(&1.status != :completed))

  @spec build_copy_config(Assistant.t(), String.t(), map()) ::
          {:ok, map(), [String.t()]} | {:error, any()}
  defp build_copy_config(assistant, model, params) do
    live = assistant.active_config_version

    with {:ok, settings, dropped_settings} <-
           copy_settings(live, model, assistant.organization_id) do
      kaapi_config = %{
        settings: settings,
        input_guardrails: ensure_pii_guardrail(live.input_guardrails),
        output_guardrails: live.output_guardrails,
        model: model,
        organization_id: assistant.organization_id,
        name: assistant.name,
        description: params[:description] || "Model change: #{live.model} -> #{model}",
        knowledge_base_ids: knowledge_base_ids(live),
        prompt: live.prompt
      }

      {:ok, kaapi_config, dropped_settings}
    end
  end

  @spec knowledge_base_ids(AssistantConfigVersion.t()) :: [String.t()]
  defp knowledge_base_ids(config_version) do
    case List.first(config_version.knowledge_base_versions) do
      nil -> []
      knowledge_base_version -> [knowledge_base_version.llm_service_id]
    end
  end

  @spec ensure_pii_guardrail([map()]) :: [map()]
  defp ensure_pii_guardrail(guardrails) do
    if Enum.any?(guardrails, &(&1["type"] == "pii_remover")),
      do: guardrails,
      else: guardrails ++ @default_input_guardrails
  end

  # A model's Kaapi config lists the settings it accepts; reasoning models run at low effort.
  @spec copy_settings(AssistantConfigVersion.t(), String.t(), non_neg_integer()) ::
          {:ok, map(), [String.t()]} | {:error, String.t()}
  defp copy_settings(%{model: model, settings: settings}, model, _organization_id),
    do: {:ok, settings, []}

  defp copy_settings(%{settings: settings}, model, organization_id) do
    with {:ok, accepted_keys} <- accepted_setting_keys(model, organization_id) do
      {kept, dropped} = Map.split_with(settings, fn {key, _value} -> key in accepted_keys end)
      kept = if "effort" in accepted_keys, do: Map.put(kept, "effort", "low"), else: kept

      {:ok, kept, dropped |> Map.keys() |> Enum.sort()}
    end
  end

  @spec accepted_setting_keys(String.t(), non_neg_integer()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  defp accepted_setting_keys(model, organization_id) do
    with {:ok, models} <- Kaapi.list_models(organization_id) do
      case Enum.find(models, &(&1.model_name == model)) do
        %{config: config} -> {:ok, config |> Map.keys() |> Enum.map(&to_string/1)}
        _ -> {:error, "Kaapi has no config for model #{model}"}
      end
    end
  end

  @spec insert_and_activate_copy(Assistant.t(), map(), [String.t()]) ::
          {:ok, map()}
          | {:skip, :live_version_changed, non_neg_integer()}
          | {:error, map()}
  defp insert_and_activate_copy(assistant, kaapi_config, dropped_settings) do
    knowledge_base_version = List.first(assistant.active_config_version.knowledge_base_versions)

    Multi.new()
    |> Multi.run(:lock, fn repo, _changes ->
      repo.query("SELECT pg_advisory_xact_lock($1)", [assistant.id])
    end)
    |> Multi.insert(
      :config_version,
      assistant
      |> build_config_version_changeset(kaapi_config, knowledge_base_version)
      |> Ecto.Changeset.put_change(:bump_type, :major)
      |> Ecto.Changeset.put_change(:status, :in_progress)
    )
    |> maybe_link_knowledge_base(knowledge_base_version, assistant.organization_id)
    |> Repo.transaction()
    |> case do
      {:ok, %{config_version: config_version}} ->
        register_and_activate_copy(assistant, config_version, kaapi_config, dropped_settings)

      {:error, _failed, reason, _changes} ->
        {:error, %{reason: copy_error_reason(reason), failed_version_id: nil}}
    end
  end

  @spec register_and_activate_copy(
          Assistant.t(),
          AssistantConfigVersion.t(),
          map(),
          [String.t()]
        ) ::
          {:ok, map()}
          | {:skip, :live_version_changed, non_neg_integer()}
          | {:error, map()}
  defp register_and_activate_copy(assistant, config_version, kaapi_config, dropped_settings) do
    # Warms the organization cache so the Kaapi call needs no second connection under the lock.
    _ = Kaapi.fetch_kaapi_creds(kaapi_config.organization_id)

    outcome =
      with_copy_registration_lock(config_version.id, fn ->
        register_copy(assistant, config_version, kaapi_config, dropped_settings)
      end)

    case outcome do
      {:ok, _copy} = ok ->
        ok

      {:live_version_changed, copy_id} ->
        {:skip, :live_version_changed, copy_id}

      {:failed, reason} ->
        settle_failed_registration(assistant, config_version, dropped_settings, reason)
    end
  end

  # The pointer move may have committed before the connection failed, so look before failing.
  @spec settle_failed_registration(Assistant.t(), AssistantConfigVersion.t(), [String.t()], any()) ::
          {:ok, map()} | {:error, map()}
  defp settle_failed_registration(assistant, config_version, dropped_settings, reason) do
    with true <- live_on_version?(assistant.id, config_version.id),
         {:ok, copy} <- fetch_ready_copy(config_version.id) do
      {:ok, copy_result(assistant.active_config_version, copy, dropped_settings)}
    else
      _ ->
        fail_unfinished_copy(config_version.id, reason)
        {:error, %{reason: copy_error_reason(reason), failed_version_id: config_version.id}}
    end
  end

  @spec live_on_version?(non_neg_integer(), non_neg_integer()) :: boolean()
  defp live_on_version?(assistant_id, version_id) do
    Repo.exists?(
      from(a in Assistant,
        where: a.id == ^assistant_id and a.active_config_version_id == ^version_id
      )
    )
  end

  @spec copy_result(AssistantConfigVersion.t(), AssistantConfigVersion.t(), [String.t()]) ::
          map()
  defp copy_result(live, copy, dropped_settings) do
    %{
      from: live,
      to: copy,
      pii_added: not pii_guardrail?(live),
      dropped_settings: dropped_settings
    }
  end

  @spec register_copy(Assistant.t(), AssistantConfigVersion.t(), map(), [String.t()]) ::
          {:ok, map()} | {:live_version_changed, non_neg_integer()} | {:failed, any()}
  defp register_copy(assistant, config_version, kaapi_config, dropped_settings) do
    live = assistant.active_config_version

    with :ok <- ensure_copy_in_progress(config_version.id),
         {:ok, _kaapi_config_id} <-
           create_kaapi_config_version(assistant, config_version, kaapi_config),
         {:ok, copy} <- fetch_ready_copy(config_version.id),
         {:ok, _assistant} <- repoint_live_version(assistant.id, live.id, copy.id) do
      {:ok, copy_result(live, copy, dropped_settings)}
    else
      {:error, :live_version_changed} -> {:live_version_changed, config_version.id}
      {:error, reason} -> {:failed, reason}
    end
  rescue
    exception ->
      Glific.log_exception(exception)
      {:failed, exception}
  end

  @registration_lock_class 41_001
  # Covers the bounded Kaapi retry budget (3 attempts with delays) and the writes around it.
  @registration_checkout_timeout :timer.minutes(5)

  @doc """
  Advisory lock key `{class, version_id}` held for the whole registration of a copied version.
  """
  @spec copy_registration_lock_key(non_neg_integer()) :: {integer(), non_neg_integer()}
  def copy_registration_lock_key(version_id), do: {@registration_lock_class, version_id}

  # A session lock on one checked-out connection: Postgres drops it if the process dies, because
  # DBConnection disconnects a connection whose owner exits. A checkout that expires or loses its
  # connection is reported as a failure, so the caller cleans up on a fresh connection.
  @spec with_copy_registration_lock(non_neg_integer(), (-> tuple())) :: tuple()
  defp with_copy_registration_lock(version_id, fun) do
    {class, id} = copy_registration_lock_key(version_id)

    Repo.checkout(
      fn ->
        Repo.query!("SELECT pg_advisory_lock($1, $2)", [class, id])

        try do
          fun.()
        after
          Repo.query!("SELECT pg_advisory_unlock($1, $2)", [class, id])
        end
      end,
      timeout: @registration_checkout_timeout
    )
  rescue
    exception in [DBConnection.ConnectionError, Postgrex.Error] ->
      Glific.log_exception(exception)
      {:failed, exception}
  end

  @doc """
  Marks a copy `:failed` unless its registration is still running (`:active_registration`) or it
  is no longer in progress (`:not_in_progress`).
  """
  @spec fail_copy_unless_registering(non_neg_integer(), String.t()) ::
          :failed | :active_registration | :not_in_progress
  def fail_copy_unless_registering(version_id, reason) do
    {class, id} = copy_registration_lock_key(version_id)

    Repo.checkout(
      fn ->
        %{rows: [[locked?]]} = Repo.query!("SELECT pg_try_advisory_lock($1, $2)", [class, id])

        if locked? do
          try do
            fail_in_progress_copy(version_id, reason)
          after
            Repo.query!("SELECT pg_advisory_unlock($1, $2)", [class, id])
          end
        else
          :active_registration
        end
      end,
      timeout: @registration_checkout_timeout
    )
  end

  @spec fail_in_progress_copy(non_neg_integer(), String.t()) :: :failed | :not_in_progress
  defp fail_in_progress_copy(version_id, reason) do
    {count, _} =
      AssistantConfigVersion
      |> where([v], v.id == ^version_id and v.status == :in_progress)
      |> Repo.update_all(set: [status: :failed, failure_reason: reason])

    if count == 1, do: :failed, else: :not_in_progress
  end

  @spec ensure_copy_in_progress(non_neg_integer()) :: :ok | {:error, String.t()}
  defp ensure_copy_in_progress(config_version_id) do
    if Repo.exists?(
         from(v in AssistantConfigVersion,
           where: v.id == ^config_version_id and v.status == :in_progress
         )
       ),
       do: :ok,
       else: {:error, "The copied version is no longer in progress"}
  end

  @spec fetch_ready_copy(non_neg_integer()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, String.t()}
  defp fetch_ready_copy(config_version_id) do
    case Repo.get(AssistantConfigVersion, config_version_id) do
      %AssistantConfigVersion{status: :ready, kaapi_version_number: number} = copy
      when not is_nil(number) ->
        {:ok, copy}

      _ ->
        {:error, "The copied version is not ready in Kaapi"}
    end
  end

  @spec fail_unfinished_copy(non_neg_integer(), any()) :: :ok
  defp fail_unfinished_copy(config_version_id, reason) do
    AssistantConfigVersion
    |> where([v], v.id == ^config_version_id and v.status == :in_progress)
    |> Repo.update_all(
      set: [status: :failed, failure_reason: String.slice(copy_error_reason(reason), 0, 500)]
    )

    :ok
  end

  @spec copy_error_reason(any()) :: String.t()
  defp copy_error_reason(reason) when is_binary(reason), do: reason
  defp copy_error_reason(%{__exception__: true} = exception), do: Exception.message(exception)

  defp copy_error_reason(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp copy_error_reason(%{body: %{error: message}}) when is_binary(message), do: message
  defp copy_error_reason(reason), do: Glific.SafeLog.safe_inspect(reason)

  @doc """
  Moves the live pointer from `expected_live_id` to `new_live_id` under the assistant lock, in one
  conditional update that also picks the latest completed evaluation of the new version. Only
  while the assistant is still live on `expected_live_id` and the target is a `:ready`, not
  deprecated version of the assistant with a Kaapi version number. Returns the updated row.
  """
  @spec repoint_live_version(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Assistant.t()} | {:error, :live_version_changed | any()}
  def repoint_live_version(assistant_id, expected_live_id, new_live_id) do
    Repo.transaction(fn ->
      with :ok <- lock_assistant(assistant_id),
           {:ok, assistant} <-
             repoint_live_version_locked(assistant_id, expected_live_id, new_live_id) do
        assistant
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  The body of `repoint_live_version/3` for a caller that already holds `lock_assistant/1` inside
  its own transaction, so a refusal does not roll that transaction back by itself.
  """
  @spec repoint_live_version_locked(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Assistant.t()} | {:error, :live_version_changed | any()}
  def repoint_live_version_locked(assistant_id, expected_live_id, new_live_id) do
    with {:ok, _version} <- fetch_repoint_target(assistant_id, new_live_id) do
      update_live_pointer(assistant_id, expected_live_id, new_live_id)
    end
  end

  @spec update_live_pointer(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Assistant.t()} | {:error, :live_version_changed}
  defp update_live_pointer(assistant_id, expected_live_id, new_live_id) do
    Assistant
    |> where([a], a.id == ^assistant_id and a.active_config_version_id == ^expected_live_id)
    |> select([a], a)
    |> update([a],
      set: [
        active_config_version_id: ^new_live_id,
        last_evaluation_run_id:
          fragment(
            "(SELECT e.id FROM ai_evaluations e WHERE e.assistant_config_version_id = ? AND e.status = 'completed' ORDER BY e.inserted_at DESC, e.id DESC LIMIT 1)",
            ^new_live_id
          ),
        updated_at: ^DateTime.truncate(DateTime.utc_now(), :second)
      ]
    )
    |> Repo.update_all([])
    |> case do
      {1, [assistant]} -> {:ok, assistant}
      _ -> {:error, :live_version_changed}
    end
  end

  @spec fetch_repoint_target(non_neg_integer(), non_neg_integer()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, any()}
  defp fetch_repoint_target(assistant_id, version_id) do
    with {:ok, version} <-
           Repo.fetch_by(AssistantConfigVersion, %{id: version_id, assistant_id: assistant_id}) do
      case version do
        %{deprecated_at: %DateTime{}} -> {:error, "A deprecated version cannot be set as live"}
        %{status: :ready, kaapi_version_number: number} when not is_nil(number) -> {:ok, version}
        _ -> {:error, "Target version is not ready in Kaapi"}
      end
    end
  end

  @doc """
  Lists assistants from the unified API tables, transformed to legacy shape.
  """

  @spec list_assistants(map()) :: list(map())
  def list_assistants(args) do
    assistants =
      args
      |> Repo.list_filter_query(Assistant, &Repo.opts_with_inserted_at/2, &filter_with/2)
      |> Repo.all()
      |> preload_assistant_associations()

    Enum.map(assistants, &transform_to_legacy_shape/1)
  end

  @doc """
  Counts assistants filtered by the given args.
  """
  @spec count_assistants(map()) :: integer()
  def count_assistants(args) do
    args
    |> Repo.list_filter_query(Assistant, nil, &filter_with/2)
    |> Repo.aggregate(:count)
  end

  @spec filter_with(Ecto.Queryable.t(), map()) :: Ecto.Queryable.t()
  defp filter_with(query, filter) do
    query = Repo.filter_with(query, filter)

    Enum.reduce(filter, query, fn
      {:name_or_assistant_id, term}, query ->
        from(a in query,
          where: ilike(a.name, ^"%#{term}%") or ilike(a.assistant_display_id, ^"%#{term}%")
        )

      _, query ->
        query
    end)
  end

  @doc """
  Gets a single assistant from the unified API tables, transformed to legacy shape.
  """
  @spec get_assistant(integer()) :: {:ok, map()} | {:error, any()}
  def get_assistant(id) do
    with {:ok, assistant} <- Repo.fetch_by(Assistant, %{id: id}) do
      assistant =
        assistant
        |> preload_assistant_associations()
        |> transform_to_legacy_shape()

      {:ok, assistant}
    end
  end

  @spec preload_assistant_associations(Assistant.t() | list(Assistant.t())) ::
          Assistant.t() | list(Assistant.t())
  defp preload_assistant_associations(assistant_or_assistants) do
    Repo.preload(assistant_or_assistants, [
      {:active_config_version, [knowledge_base_versions: :knowledge_base]},
      :last_evaluation_run,
      config_versions:
        from(config_version in AssistantConfigVersion,
          where: config_version.status == :in_progress
        )
    ])
  end

  @spec transform_to_legacy_shape(Assistant.t()) :: map()
  defp transform_to_legacy_shape(%Assistant{} = assistant) do
    # new_version_in_progress - tracks whether a newer config version
    # (different from the active one) is being drafted, used by the frontend
    # for a "draft in progress" indicator.
    # legacy - identifies knowledge base versions created before the Kaapi
    # migration, which lack a kaapi_job_id since they were synced directly
    # via the OpenAI API.

    active_config_version =
      assistant.active_config_version ||
        %AssistantConfigVersion{status: nil, knowledge_base_versions: []}

    new_version_in_progress = assistant.config_versions != []

    vector_store_data = build_vector_store_data(active_config_version)

    %{
      id: assistant.id,
      assistant_display_id: assistant.assistant_display_id,
      name: assistant.name,
      assistant_id: assistant.kaapi_uuid,
      temperature: get_in(active_config_version.settings || %{}, ["temperature"]),
      effort: get_in(active_config_version.settings || %{}, ["effort"]),
      settings: active_config_version.settings,
      input_guardrails: active_config_version.input_guardrails,
      output_guardrails: active_config_version.output_guardrails,
      model: active_config_version.model,
      instructions: active_config_version.prompt,
      status: active_config_version.status && to_string(active_config_version.status),
      new_version_in_progress: new_version_in_progress,
      live_version_label: AssistantConfigVersion.version_label(active_config_version),
      legacy: if(vector_store_data, do: vector_store_data.legacy, else: false),
      clone_status: assistant.clone_status,
      vector_store_data: vector_store_data,
      inserted_at: assistant.inserted_at,
      updated_at: assistant.updated_at,
      active_config_version_id: assistant.active_config_version_id,
      last_evaluation_summary:
        assistant.last_evaluation_run && assistant.last_evaluation_run.results
    }
  end

  defp build_vector_store_data(active_config_version) do
    case active_config_version.knowledge_base_versions do
      [] ->
        nil

      [knowledge_base_version | _] ->
        knowledge_base = knowledge_base_version.knowledge_base

        %{
          id: knowledge_base.id,
          knowledge_base_version_id: knowledge_base_version.id,
          vector_store_id: knowledge_base_version.llm_service_id,
          name: knowledge_base.name,
          files: knowledge_base_version.files || %{},
          size: knowledge_base_version.size || 0,
          status: to_string(knowledge_base_version.status),
          legacy: is_nil(knowledge_base_version.kaapi_job_id),
          inserted_at: knowledge_base_version.inserted_at,
          updated_at: knowledge_base_version.updated_at
        }
    end
  end

  @doc """
  Create a Knowledge Base.

  ## Examples

  iex> Glific.Assistants.create_knowledge_base(%{name: "Test KB", organization_id: 1})
  {:ok, %KnowledgeBase{name: "Test KB", organization_id: 1}}

  iex> Glific.Assistants.create_knowledge_base(%{name: "", organization_id: 1})
  {:error, %Ecto.Changeset{}}
  """
  @spec create_knowledge_base(map()) :: {:ok, KnowledgeBase.t()} | {:error, Ecto.Changeset.t()}
  def create_knowledge_base(attrs) do
    %KnowledgeBase{}
    |> KnowledgeBase.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Create a Knowledge Base Version.

  ## Examples

  iex> Glific.Assistants.create_knowledge_base_version(%{llm_service_id: "KB_VS_ID1", organization_id: 1, knowledge_base_id: 1, files: [%{"name" => "file1", "size" => 100}], status: :ready, size: 100})
  {:ok, %KnowledgeBaseVersion{name: "Test KB", organization_id: 1}}

  iex> Glific.Assistants.create_knowledge_base_version(%{llm_service_id: nil, organization_id: 1})
  {:error, %Ecto.Changeset{}}
  """
  @spec create_knowledge_base_version(map()) ::
          {:ok, KnowledgeBaseVersion.t()} | {:error, Ecto.Changeset.t()}
  def create_knowledge_base_version(attrs) do
    %KnowledgeBaseVersion{}
    |> KnowledgeBaseVersion.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a Knowledge Base Version.

  ## Examples

  iex> Glific.Assistants.update_knowledge_base_version(%KnowledgeBaseVersion{id: 1}, %{status: :completed})
  {:ok, %KnowledgeBaseVersion{name: "Test KB", organization_id: 1}}

  iex> Glific.Assistants.update_knowledge_base_version(%KnowledgeBaseVersion{id: 1}, %{status: :invalid})
  {:error, %Ecto.Changeset{}}
  """
  @spec update_knowledge_base_version(KnowledgeBaseVersion.t(), map()) ::
          {:ok, KnowledgeBaseVersion.t()} | {:error, Ecto.Changeset.t()}
  def update_knowledge_base_version(knowledge_base_version, params) do
    with {:ok, updated_knowledge_base_version} <-
           knowledge_base_version
           |> KnowledgeBaseVersion.changeset(params)
           |> Repo.update() do
      publish_knowledge_base_version_update(updated_knowledge_base_version)
      {:ok, updated_knowledge_base_version}
    end
  end

  @spec publish_knowledge_base_version_update(KnowledgeBaseVersion.t()) :: :ok
  defp publish_knowledge_base_version_update(%{status: status} = knowledge_base_version)
       when status in [:completed, :failed] do
    Absinthe.Subscription.publish(
      GlificWeb.Endpoint,
      knowledge_base_version,
      [{:knowledge_base_version_updated, "#{knowledge_base_version.organization_id}"}]
    )

    :ok
  end

  defp publish_knowledge_base_version_update(_knowledge_base_version), do: :ok

  @spec update_config_version_status(AssistantConfigVersion.t(), map()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, Ecto.Changeset.t()}
  defp update_config_version_status(config_version, attrs) do
    with {:ok, updated_config_version} <-
           config_version
           |> AssistantConfigVersion.changeset(attrs)
           |> Repo.update() do
      publish_config_version_update(updated_config_version)
      {:ok, updated_config_version}
    end
  end

  @spec publish_config_version_update(AssistantConfigVersion.t()) :: :ok
  defp publish_config_version_update(%{status: status} = config_version)
       when status in [:ready, :failed] do
    config_version = Repo.preload(config_version, knowledge_base_versions: :knowledge_base)

    payload =
      config_version
      |> Map.from_struct()
      |> Map.put(:vector_store_data, build_vector_store_data(config_version))

    Absinthe.Subscription.publish(
      GlificWeb.Endpoint,
      payload,
      [{:assistant_config_version_updated, "#{config_version.organization_id}"}]
    )

    :ok
  end

  defp publish_config_version_update(_config_version), do: :ok

  @doc """
  Creates an Assistant
  """
  @spec create_assistant(map()) :: {:ok, map()} | {:error, any()}
  def create_assistant(user_params) do
    user_params = put_default_input_guardrails(user_params)

    with {:ok, knowledge_base_version} <-
           resolve_optional_knowledge_base(user_params),
         {:ok, kaapi_config} <- build_kaapi_config(user_params, knowledge_base_version),
         {:ok, result} <- create_assistant_transaction(kaapi_config, knowledge_base_version),
         {:ok, _config_version} <- maybe_register_with_kaapi(result, knowledge_base_version) do
      Metrics.increment("Assistant Created", user_params[:organization_id])

      if is_nil(knowledge_base_version) do
        create_config_without_knowledge_base(
          result.assistant,
          result.config_version,
          kaapi_config
        )
      else
        {:ok, result}
      end
    end
  end

  @spec put_default_input_guardrails(map()) :: map()
  defp put_default_input_guardrails(%{input_guardrails: guardrails} = user_params)
       when is_list(guardrails),
       do: user_params

  defp put_default_input_guardrails(user_params),
    do: Map.put(user_params, :input_guardrails, @default_input_guardrails)

  @spec create_config_without_knowledge_base(Assistant.t(), AssistantConfigVersion.t(), map()) ::
          {:ok, map()} | {:error, String.t()}
  defp create_config_without_knowledge_base(assistant, config_version, kaapi_config) do
    case Kaapi.create_assistant_config(kaapi_config, kaapi_config.organization_id) do
      {:ok, kaapi_response} ->
        kaapi_version_number = kaapi_response.data.version.version

        {:ok, updated_config_version} =
          update_config_version_status(config_version, %{
            status: :ready,
            kaapi_version_number: kaapi_version_number
          })

        {:ok, updated_assistant} =
          assistant
          |> Assistant.changeset(%{kaapi_uuid: kaapi_response.data.id})
          |> Repo.update()

        {:ok, %{assistant: updated_assistant, config_version: updated_config_version}}

      {:error, error} ->
        update_config_version_status(config_version, %{status: :failed})

        Glific.log_exception(%Error{
          message:
            "Kaapi config creation failed for assistant. Reason: #{Glific.SafeLog.safe_inspect(error)}",
          reason: Glific.SafeLog.safe_inspect(error)
        })

        {:error,
         "Kaapi config creation failed for assistant, Reason: #{Glific.SafeLog.safe_inspect(error)}"}
    end
  end

  @doc """
  Clones an existing assistant by copying its config (prompt, model, temperature)
  into a new assistant record.
  """
  @spec clone_assistant(non_neg_integer()) :: {:ok, map()} | {:error, any()}
  @spec clone_assistant(non_neg_integer(), non_neg_integer() | nil) ::
          {:ok, map()} | {:error, any()}
  def clone_assistant(id, version_id \\ nil) do
    with {:ok, assistant} <- Repo.fetch_by(Assistant, %{id: id}),
         assistant <-
           Repo.preload(assistant, active_config_version: :knowledge_base_versions) do
      if legacy_assistant?(assistant) do
        enqueue_legacy_clone(assistant)
      else
        enqueue_non_legacy_clone(assistant, version_id)
      end
    end
  end

  @spec legacy_assistant?(Assistant.t()) :: boolean()
  defp legacy_assistant?(assistant) do
    case assistant.active_config_version.knowledge_base_versions do
      [%KnowledgeBaseVersion{kaapi_job_id: nil} | _] -> true
      _ -> false
    end
  end

  @spec enqueue_legacy_clone(Assistant.t()) :: {:ok, map()} | {:error, any()}
  defp enqueue_legacy_clone(assistant) do
    job_args = %{
      assistant_id: assistant.id,
      version_id: assistant.active_config_version_id,
      organization_id: assistant.organization_id,
      is_legacy: true
    }

    with {:ok, job} <- AssistantCloneWorker.new(job_args) |> Oban.insert(),
         :ok <- check_job_conflict(job),
         {:ok, _assistant} <- mark_clone_in_progress(assistant) do
      {:ok, %{message: "Assistant clone initiated"}}
    end
  end

  @spec enqueue_non_legacy_clone(Assistant.t(), non_neg_integer() | nil) ::
          {:ok, map()} | {:error, any()}
  defp enqueue_non_legacy_clone(_assistant, nil),
    do: {:error, "version_id is required to clone a non-legacy assistant"}

  defp enqueue_non_legacy_clone(assistant, version_id) do
    job_args = %{
      assistant_id: assistant.id,
      version_id: version_id,
      organization_id: assistant.organization_id,
      is_legacy: false
    }

    with {:ok, job} <- AssistantCloneWorker.new(job_args) |> Oban.insert(),
         :ok <- check_job_conflict(job),
         {:ok, _assistant} <- mark_clone_in_progress(assistant) do
      {:ok, %{message: "Assistant clone initiated"}}
    end
  end

  @spec check_job_conflict(Oban.Job.t()) :: :ok | {:error, String.t()}
  defp check_job_conflict(%{conflict?: true}),
    do:
      {:error,
       "A clone is already in progress for this assistant. Please try again in a few minutes"}

  defp check_job_conflict(_job), do: :ok

  @spec mark_clone_in_progress(Assistant.t()) :: {:ok, Assistant.t()} | {:error, any()}
  defp mark_clone_in_progress(assistant) do
    {1, _} =
      from(a in Assistant, where: a.id == ^assistant.id)
      |> Repo.update_all(set: [clone_status: "in_progress"])

    {:ok, %{assistant | clone_status: "in_progress"}}
  end

  @doc """
  Updates an Assistant by creating a new config version and setting it as active.
  """
  @spec update_assistant(non_neg_integer(), map()) :: {:ok, map()} | {:error, any()}
  def update_assistant(id, user_params) do
    with {:ok, assistant} <-
           Repo.fetch_by(Assistant, %{id: id}),
         assistant <-
           Repo.preload(assistant, [
             :config_versions,
             active_config_version: :knowledge_base_versions
           ]),
         {:ok, knowledge_base_version} <- resolve_knowledge_base_version(assistant, user_params) do
      user_params = Map.put(user_params, :organization_id, assistant.organization_id)

      has_in_progress =
        Enum.any?(assistant.config_versions, fn cv -> cv.status == :in_progress end)

      cond do
        has_in_progress ->
          {:error, "Assistant setup is still in progress"}

        no_changes?(user_params, assistant, knowledge_base_version) ->
          get_assistant(assistant.id)

        name_only_change?(user_params) ->
          assistant
          |> Assistant.changeset(%{name: user_params[:name]})
          |> Repo.update()
          |> case do
            {:ok, _} -> get_assistant(assistant.id)
            error -> error
          end

        true ->
          do_update_assistant_config(assistant, user_params, knowledge_base_version)
      end
    end
  end

  @spec do_update_assistant_config(Assistant.t(), map(), KnowledgeBaseVersion.t() | nil) ::
          {:ok, map()} | {:error, any()}
  defp do_update_assistant_config(assistant, user_params, knowledge_base_version) do
    {:ok, config_params} = build_kaapi_config(user_params, knowledge_base_version)

    kb_in_progress =
      not is_nil(knowledge_base_version) and knowledge_base_version.status != :completed

    with true <- kb_in_progress,
         {:ok, updated_assistant, _config_version} <-
           update_assistant_transaction(assistant, config_params, knowledge_base_version) do
      format_assistant_result(updated_assistant)
    else
      false ->
        with {:ok, updated_assistant, config_version} <-
               update_assistant_transaction(
                 assistant,
                 config_params,
                 knowledge_base_version
               ),
             {:ok, _} <-
               create_kaapi_config_version(updated_assistant, config_version, config_params) do
          format_assistant_result(updated_assistant)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec resolve_knowledge_base_version(Assistant.t(), map()) ::
          {:ok, KnowledgeBaseVersion.t() | nil} | {:error, String.t() | [String.t()]}
  defp resolve_knowledge_base_version(_assistant, %{
         knowledge_base_version_id: knowledge_base_version_id
       })
       when not is_nil(knowledge_base_version_id),
       do: KnowledgeBaseVersion.get_by_version_id(knowledge_base_version_id)

  # `knowledge_base_version_id` present but nil means the caller explicitly
  # cleared the knowledge base (e.g. removed all files) rather than leaving
  # it untouched, so unlink instead of falling back to the current version.
  defp resolve_knowledge_base_version(_assistant, %{knowledge_base_version_id: nil}),
    do: {:ok, nil}

  defp resolve_knowledge_base_version(assistant, _user_params) do
    case assistant.active_config_version.knowledge_base_versions do
      [knowledge_base_version | _] -> {:ok, knowledge_base_version}
      [] -> {:ok, nil}
    end
  end

  @spec format_assistant_result(Assistant.t()) :: {:ok, map()}
  defp format_assistant_result(assistant) do
    assistant_result =
      assistant
      |> preload_assistant_associations()
      |> transform_to_legacy_shape()

    Metrics.increment("Assistant Updated", assistant.organization_id)
    {:ok, assistant_result}
  end

  @spec no_changes?(map(), Assistant.t(), KnowledgeBaseVersion.t() | nil) :: boolean()
  defp no_changes?(user_params, assistant, knowledge_base_version) do
    active_config = assistant.active_config_version
    current_kb_version = List.first(active_config.knowledge_base_versions)

    current_kb_id = kb_id(current_kb_version)
    new_kb_id = kb_id(knowledge_base_version)
    kb_unchanged = current_kb_id == new_kb_id

    user_params[:name] == assistant.name and
      user_params[:instructions] == active_config.prompt and
      user_params[:model] == active_config.model and
      build_settings(user_params) == (active_config.settings || %{}) and
      guardrails_unchanged?(user_params, active_config) and
      kb_unchanged
  end

  @spec guardrails_unchanged?(map(), AssistantConfigVersion.t()) :: boolean()
  defp guardrails_unchanged?(user_params, active_config),
    do:
      {user_params[:input_guardrails] || [], user_params[:output_guardrails] || []} ==
        {active_config.input_guardrails, active_config.output_guardrails}

  @spec name_only_change?(map()) :: boolean()
  defp name_only_change?(user_params) do
    not is_nil(user_params[:name]) and
      not Enum.any?(
        [
          :instructions,
          :model,
          :temperature,
          :effort,
          :settings,
          :input_guardrails,
          :output_guardrails,
          :knowledge_base_version_id
        ],
        &Map.has_key?(user_params, &1)
      )
  end

  @spec kb_id(KnowledgeBaseVersion.t() | nil) :: non_neg_integer() | nil
  defp kb_id(nil), do: nil
  defp kb_id(kb_version), do: kb_version.id

  @spec update_assistant_transaction(
          Assistant.t(),
          map(),
          KnowledgeBaseVersion.t() | nil
        ) ::
          {:ok, Assistant.t(), AssistantConfigVersion.t()} | {:error, any()}
  defp update_assistant_transaction(assistant, kaapi_config, knowledge_base_version) do
    Multi.new()
    |> Multi.insert(
      :config_version,
      build_config_version_changeset(assistant, kaapi_config, knowledge_base_version)
    )
    |> maybe_link_knowledge_base(knowledge_base_version, kaapi_config.organization_id)
    |> Multi.update(:updated_assistant, fn _changes ->
      Assistant.changeset(assistant, %{name: kaapi_config.name})
    end)
    |> Repo.transaction()
    |> handle_update_transaction_result()
  end

  @spec create_kaapi_config_version(Assistant.t(), AssistantConfigVersion.t(), map()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, any()}
  defp create_kaapi_config_version(%{kaapi_uuid: nil}, _config_version, _kaapi_config),
    do: {:error, "Assistant setup is still in progress"}

  defp create_kaapi_config_version(assistant, config_version, kaapi_config) do
    case Kaapi.create_config_version(
           assistant.kaapi_uuid,
           kaapi_config,
           kaapi_config.organization_id
         ) do
      {:ok, %{data: %{version: kaapi_version_number}} = kaapi_response}
      when is_integer(kaapi_version_number) ->
        case mark_ready_if_in_progress(config_version, kaapi_version_number) do
          :ok ->
            {:ok, kaapi_response.data.id}

          :not_in_progress ->
            message =
              "Config version #{config_version.id} was not in progress when Kaapi confirmed"

            Logger.error(message)

            AssistantConfigVersion
            |> where([v], v.id == ^config_version.id)
            |> Repo.update_all(set: [kaapi_version_number: kaapi_version_number])

            {:error, "The copy was failed by abandoned-copy recovery before it became ready"}
        end

      {:ok, _response} ->
        reason = "Kaapi returned no version number"
        Logger.error("Kaapi config version creation for assistant #{assistant.id}: #{reason}")

        update_config_version_status(config_version, %{status: :failed, failure_reason: reason})

        {:error, reason}

      {:error, reason} ->
        Logger.error(
          "Kaapi config version creation failed for assistant #{assistant.id}: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        update_config_version_status(config_version, %{
          status: :failed,
          failure_reason:
            "Kaapi config version creation failed: #{Glific.SafeLog.safe_inspect(reason)}"
        })

        {:error, reason}
    end
  end

  # Compare-and-set: abandoned-copy recovery may have failed the version while Kaapi was called.
  @spec mark_ready_if_in_progress(AssistantConfigVersion.t(), non_neg_integer()) ::
          :ok | :not_in_progress
  defp mark_ready_if_in_progress(config_version, kaapi_version_number) do
    {count, _} =
      AssistantConfigVersion
      |> where([v], v.id == ^config_version.id and v.status == :in_progress)
      |> Repo.update_all(
        set: [
          status: :ready,
          kaapi_version_number: kaapi_version_number,
          updated_at: DateTime.truncate(DateTime.utc_now(), :second)
        ]
      )

    if count == 1 do
      config_version.id
      |> then(&Repo.get!(AssistantConfigVersion, &1))
      |> publish_config_version_update()

      :ok
    else
      :not_in_progress
    end
  end

  @spec handle_update_transaction_result({:ok, map()} | {:error, atom(), any(), map()}) ::
          {:ok, Assistant.t(), AssistantConfigVersion.t()} | {:error, any()}
  defp handle_update_transaction_result(result) do
    case result do
      {:ok, %{updated_assistant: assistant, config_version: config_version}} ->
        {:ok, assistant, config_version}

      {:error, _failed, %Ecto.Changeset{} = changeset, _} ->
        {:error, changeset}

      {:error, failed_operation, failed_value, _changes_so_far} ->
        Logger.error(
          "Failed at #{failed_operation}: #{Glific.SafeLog.safe_inspect(failed_value)}"
        )

        {:error, kaapi_error_message(failed_value)}
    end
  end

  @spec resolve_optional_knowledge_base(map()) :: {:ok, KnowledgeBaseVersion.t() | nil}
  defp resolve_optional_knowledge_base(%{knowledge_base_version_id: kb_id})
       when not is_nil(kb_id),
       do: KnowledgeBaseVersion.get_by_version_id(kb_id)

  defp resolve_optional_knowledge_base(_user_params), do: {:ok, nil}

  @spec build_kaapi_config(map(), KnowledgeBaseVersion.t() | nil) :: {:ok, map()}
  defp build_kaapi_config(user_params, knowledge_base_version) do
    prompt = user_params[:instructions] || "You are a helpful assistant"
    description = user_params[:description] || "Assistant configuration"

    knowledge_base_ids =
      if knowledge_base_version,
        do: [knowledge_base_version.llm_service_id],
        else: []

    config = %{
      settings: build_settings(user_params),
      input_guardrails: user_params[:input_guardrails] || [],
      output_guardrails: user_params[:output_guardrails] || [],
      model: user_params[:model] || Kaapi.default_model(),
      organization_id: user_params[:organization_id],
      name: generate_assistant_name(user_params[:name]),
      description: description,
      knowledge_base_ids: knowledge_base_ids,
      prompt: prompt
    }

    {:ok, config}
  end

  # A model's tunable params vary (temperature/top_p for classic models,
  # effort/summary for reasoning models) and don't overlap
  @spec build_settings(map()) :: map()
  defp build_settings(%{settings: settings}) when map_size(settings) > 0 do
    Map.new(settings, fn {key, value} -> {to_string(key), value} end)
  end

  defp build_settings(%{effort: effort}) when not is_nil(effort), do: %{"effort" => effort}
  defp build_settings(user_params), do: %{"temperature" => user_params[:temperature] || 1}

  # If the KB is already completed (callback arrived before assistant creation),
  # register the config with Kaapi immediately since the deferred flow won't trigger.
  @spec maybe_register_with_kaapi(map(), KnowledgeBaseVersion.t() | nil) ::
          {:ok, AssistantConfigVersion.t()} | {:error, any()}
  defp maybe_register_with_kaapi(result, %{status: :completed} = knowledge_base_version) do
    config_version = Repo.preload(result.config_version, :assistant)
    create_deferred_kaapi_config(config_version, knowledge_base_version)
  end

  defp maybe_register_with_kaapi(result, _knowledge_base_version),
    do: {:ok, result.config_version}

  @spec create_assistant_transaction(map(), KnowledgeBaseVersion.t() | nil) ::
          {:ok, map()} | {:error, any()}
  defp create_assistant_transaction(kaapi_config, knowledge_base_version) do
    Multi.new()
    |> Multi.insert(:assistant, build_assistant_changeset(kaapi_config))
    |> Multi.insert(
      :config_version,
      &build_config_version_changeset(&1.assistant, kaapi_config, knowledge_base_version)
    )
    |> Multi.update(:assistant_with_active_config, fn %{
                                                        assistant: assistant,
                                                        config_version: config_version
                                                      } ->
      Assistant.set_active_config_version_changeset(assistant, %{
        active_config_version_id: config_version.id
      })
    end)
    |> maybe_link_knowledge_base(knowledge_base_version, kaapi_config.organization_id)
    |> Repo.transaction()
    |> case do
      {:ok, %{assistant_with_active_config: assistant, config_version: config_version}} ->
        {:ok, %{assistant: assistant, config_version: config_version}}

      {:error, _failed, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @spec maybe_link_knowledge_base(Multi.t(), KnowledgeBaseVersion.t() | nil, non_neg_integer()) ::
          Multi.t()
  defp maybe_link_knowledge_base(multi, nil, _organization_id), do: multi

  defp maybe_link_knowledge_base(multi, knowledge_base_version, organization_id) do
    Multi.insert_all(
      multi,
      :link_knowledge_base,
      "assistant_config_version_knowledge_base_versions",
      &build_knowledge_base_link(
        &1.config_version,
        knowledge_base_version,
        organization_id
      )
    )
  end

  @spec build_knowledge_base_link(
          AssistantConfigVersion.t(),
          KnowledgeBaseVersion.t(),
          non_neg_integer()
        ) :: [map()]
  defp build_knowledge_base_link(config_version, knowledge_base_version, organization_id) do
    [
      %{
        assistant_config_version_id: config_version.id,
        knowledge_base_version_id: knowledge_base_version.id,
        organization_id: organization_id,
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }
    ]
  end

  # Links the KB to the existing active config version within the same Multi transaction.
  @spec build_assistant_changeset(map()) :: Ecto.Changeset.t()
  defp build_assistant_changeset(kaapi_config) do
    Assistant.changeset(%Assistant{}, %{
      name: kaapi_config.name,
      organization_id: kaapi_config.organization_id
    })
  end

  @spec build_config_version_changeset(Assistant.t(), map(), KnowledgeBaseVersion.t() | nil) ::
          Ecto.Changeset.t()
  defp build_config_version_changeset(assistant, kaapi_config, nil) do
    AssistantConfigVersion.changeset(%AssistantConfigVersion{}, %{
      assistant_id: assistant.id,
      description: kaapi_config.description,
      prompt: kaapi_config.prompt,
      model: kaapi_config.model,
      provider: "openai",
      settings: kaapi_config.settings,
      input_guardrails: kaapi_config.input_guardrails,
      output_guardrails: kaapi_config.output_guardrails,
      status: :in_progress,
      organization_id: kaapi_config.organization_id
    })
  end

  defp build_config_version_changeset(assistant, kaapi_config, knowledge_base_version) do
    # Config version starts as :in_progress when KB is completed because Kaapi
    # registration hasn't happened yet. The Kaapi call (create_deferred_kaapi_config
    # or create_kaapi_config_version) sets :ready on success, :failed on failure.
    status =
      if knowledge_base_version.status == :completed,
        do: :in_progress,
        else: knowledge_base_version.status

    AssistantConfigVersion.changeset(%AssistantConfigVersion{}, %{
      assistant_id: assistant.id,
      description: kaapi_config.description,
      prompt: kaapi_config.prompt,
      model: kaapi_config.model,
      provider: "openai",
      settings: kaapi_config.settings,
      input_guardrails: kaapi_config.input_guardrails,
      output_guardrails: kaapi_config.output_guardrails,
      status: status,
      organization_id: kaapi_config.organization_id
    })
  end

  @spec kaapi_error_message(map() | any()) :: String.t()
  defp kaapi_error_message(%{body: %{error: message}}) when is_binary(message), do: message
  defp kaapi_error_message(_value), do: "Unknown error occurred, please retry again."

  @spec generate_assistant_name(String.t() | nil) :: String.t()
  defp generate_assistant_name(name) when name in [nil, ""] do
    uid = Ecto.UUID.generate() |> String.split("-") |> List.first()
    "Assistant-#{uid}"
  end

  defp generate_assistant_name(name), do: name

  @doc """
  Upload file to Kaapi documents API

  ## Parameters
    - params: Map containing:
      - media: Required. Map with:
        - path: Required. File path of the document to upload
        - filename: Required. Name of the file being uploaded
      - target_format: Optional. Desired output format (e.g., pdf, docx, txt) only pdf to markdown is available now
      - callback_url: Optional. URL to call for transformation status updates

  ## Returns
    - `{:ok, %{file_id: string, filename: string}}`
    - `{:error, reason}`
  """
  @spec upload_file(map(), non_neg_integer()) ::
          {:ok, map()} | {:error, String.t()}
  def upload_file(params, organization_id) do
    with {:ok, filename} <- validate_and_normalize_file_extension(params.media.filename),
         document_params = %{
           path: params.media.path,
           filename: filename,
           target_format: params[:target_format],
           callback_url: params[:callback_url]
         },
         {:ok, %{data: document_data}} <- Kaapi.upload_document(document_params, organization_id) do
      Metrics.increment("Assistant File Uploaded", organization_id)

      {:ok,
       %{
         file_id: document_data[:id],
         filename: document_data[:fname],
         uploaded_at: document_data[:inserted_at],
         file_size: File.stat!(params.media.path).size
       }}
    else
      {:error, reason} -> format_kaapi_file_error("File upload", reason)
    end
  end

  @doc """
  Get a knowledge base file's metadata and signed download URL from Kaapi.

  A knowledge base version with no `kaapi_job_id` was synced straight from OpenAI
  before the knowledge base rewrite, so Kaapi holds no document for its files and
  those downloads are rejected upfront.
  """
  @spec get_file(String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, String.t()}
  def get_file(file_id, organization_id) do
    with false <- legacy_file?(file_id, organization_id),
         {:ok, document_data} <- Kaapi.get_document(file_id, organization_id) do
      {:ok,
       %{
         file_id: document_data[:id],
         filename: document_data[:fname],
         signed_url: document_data[:signed_url]
       }}
    else
      true ->
        {:error,
         "This file belongs to a legacy knowledge base created before the knowledge base rewrite and cannot be downloaded"}

      {:error, reason} ->
        format_kaapi_file_error("File download", reason)
    end
  end

  @spec legacy_file?(String.t(), non_neg_integer()) :: boolean()
  defp legacy_file?(file_id, organization_id) do
    KnowledgeBaseVersion
    |> where([kbv], is_nil(kbv.kaapi_job_id))
    |> where([kbv], fragment("jsonb_exists(?, ?)", kbv.files, ^file_id))
    |> Repo.exists?(organization_id: organization_id)
  end

  @spec format_kaapi_file_error(String.t(), map() | binary() | any()) :: {:error, String.t()}
  defp format_kaapi_file_error(action, %{status: status, body: body}),
    do: {:error, "#{action} failed (status #{status}): #{body[:error]}"}

  defp format_kaapi_file_error(_action, reason) when is_binary(reason), do: {:error, reason}

  defp format_kaapi_file_error(action, reason),
    do: {:error, "#{action} failed: #{Glific.SafeLog.safe_inspect(reason)}"}

  @doc """
  Delete an assistant config from Kaapi first, then deletes
  the assistant from the database.
  """
  @spec delete_assistant(non_neg_integer()) ::
          {:ok, Assistant.t()} | {:error, any()}
  def delete_assistant(id) do
    with {:ok, assistant} <- Repo.fetch_by(Assistant, %{id: id}),
         :ok <- delete_from_kaapi(assistant.kaapi_uuid, assistant.organization_id),
         {:ok, deleted} <- Repo.delete(assistant) do
      Metrics.increment("Assistant Deleted", assistant.organization_id)
      {:ok, deleted}
    end
  end

  @spec validate_and_normalize_file_extension(String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp validate_and_normalize_file_extension(filename) do
    raw_extension = String.split(filename, ".") |> List.last()
    extension = String.downcase(raw_extension)

    if extension in @assistant_supported_file_extensions do
      {:ok, String.replace_suffix(filename, raw_extension, extension)}
    else
      {:error, "Files with extension '.#{extension}' not supported in Assistants"}
    end
  end

  @doc """
    Create a new knowledge base, knowledge_base_version in Glific and creates a corresponding Collection in Kaapi.
    If Kaapi collection creation fails, any newly created records are cleaned up immediately:
    - The KnowledgeBaseVersion is always deleted on Kaapi failure.
    - The KnowledgeBase is deleted only if it was newly created (not fetched from an existing ID).

    Kaapi rejects collections with no documents, so when `media_info` is empty this skips
    Kaapi and the DB writes entirely and returns a nil knowledge base/version.
  """
  @spec create_knowledge_base_with_version(params :: map()) ::
          {:ok, map()} | {:error, Ecto.Changeset.t() | String.t()}
  def create_knowledge_base_with_version(%{media_info: []}),
    do: {:ok, %{knowledge_base_version: nil, knowledge_base: nil}}

  def create_knowledge_base_with_version(params) do
    newly_created_kb = is_nil(params[:id])

    with {:ok, knowledge_base} <- maybe_create_knowledge_base(params),
         {:ok, knowledge_base_version} <- create_knowledge_base_version(knowledge_base, params),
         api_params <- build_collection_params(knowledge_base_version, params),
         {:ok, %{data: %{job_id: job_id}}} <-
           create_kaapi_collection(
             api_params,
             params[:organization_id],
             knowledge_base,
             knowledge_base_version,
             newly_created_kb
           ),
         {:ok, knowledge_base_version} <-
           update_knowledge_base_version(knowledge_base_version, %{kaapi_job_id: job_id}) do
      Metrics.increment("Knowledge Base Created", params[:organization_id])
      {:ok, %{knowledge_base_version: knowledge_base_version, knowledge_base: knowledge_base}}
    else
      {:error, %Ecto.Changeset{} = error} ->
        {:error, error}

      {:error, error} ->
        Glific.log_exception(%Error{
          message: "Create knowledge base failed. Reason: #{Glific.SafeLog.safe_inspect(error)}",
          reason: Glific.SafeLog.safe_inspect(error)
        })

        {:error, "Failed to create knowledge base"}
    end
  end

  # Calls Kaapi to create a collection. On failure, cleans up the orphaned
  # KnowledgeBaseVersion and, if it was newly created, the KnowledgeBase too.
  @spec create_kaapi_collection(
          map(),
          non_neg_integer(),
          KnowledgeBase.t(),
          KnowledgeBaseVersion.t(),
          boolean()
        ) :: {:ok, map()} | {:error, any()}
  defp create_kaapi_collection(
         api_params,
         organization_id,
         knowledge_base,
         knowledge_base_version,
         newly_created_kb
       ) do
    case Kaapi.create_collection(api_params, organization_id) do
      {:ok, result} ->
        {:ok, result}

      {:error, reason} ->
        delete_orphaned_records(knowledge_base, knowledge_base_version, newly_created_kb)
        {:error, reason}
    end
  end

  @spec delete_orphaned_records(KnowledgeBase.t(), KnowledgeBaseVersion.t(), boolean()) :: :ok
  defp delete_orphaned_records(knowledge_base, knowledge_base_version, newly_created_kb) do
    Logger.warning(
      "Kaapi collection creation failed. Cleaning up orphaned KnowledgeBaseVersion ID: #{knowledge_base_version.id}"
    )

    with {:error, reason} <- Repo.delete(knowledge_base_version) do
      Logger.error(
        "Failed to delete orphaned KnowledgeBaseVersion ID: #{knowledge_base_version.id}, reason: #{Glific.SafeLog.safe_inspect(reason)}"
      )
    end

    if newly_created_kb do
      Logger.warning("Cleaning up orphaned KnowledgeBase ID: #{knowledge_base.id}")

      with {:error, reason} <- Repo.delete(knowledge_base) do
        Logger.error(
          "Failed to delete orphaned KnowledgeBase ID: #{knowledge_base.id}, reason: #{Glific.SafeLog.safe_inspect(reason)}"
        )
      end
    end

    :ok
  end

  @doc """
  Queues a chat message on Kaapi for the selected (or live) config version of an assistant.
  """
  @spec send_message(map(), non_neg_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, any()}
  def send_message(%{assistant_id: assistant_id, input: input} = params, organization_id, user_id) do
    request_id = Ecto.UUID.generate()

    with {:ok, {kaapi_uuid, kaapi_version_number}} <-
           fetch_kaapi_config(assistant_id, params[:config_version_id], organization_id),
         payload =
           build_assistant_chat_payload(
             input,
             params[:conversation_id],
             kaapi_uuid,
             kaapi_version_number,
             organization_id,
             user_id,
             request_id
           ),
         {:ok, ack} <- Kaapi.llm_call(payload, organization_id) do
      {:ok, %{job_id: ack.job_id, request_id: request_id, conversation_id: ack.conversation_id}}
    end
  end

  @spec fetch_kaapi_config(
          non_neg_integer(),
          non_neg_integer() | String.t() | nil,
          non_neg_integer()
        ) :: {:ok, {String.t(), non_neg_integer()}} | {:error, String.t()}
  defp fetch_kaapi_config(assistant_id, config_version_id, organization_id) do
    with {:ok, assistant} <-
           Repo.fetch_by(Assistant, %{id: assistant_id, organization_id: organization_id}),
         %Assistant{kaapi_uuid: kaapi_uuid} when not is_nil(kaapi_uuid) <- assistant,
         %AssistantConfigVersion{kaapi_version_number: kaapi_version_number}
         when not is_nil(kaapi_version_number) <-
           fetch_config_version(assistant, config_version_id, organization_id) do
      {:ok, {kaapi_uuid, kaapi_version_number}}
    else
      {:error, _} ->
        {:error, "Assistant not found"}

      %Assistant{} ->
        {:error, "Assistant is not available on Kaapi yet"}

      _ when is_nil(config_version_id) ->
        {:error, "Assistant does not have a live config version yet"}

      _ ->
        {:error, "Selected assistant version is not available on Kaapi yet"}
    end
  end

  @spec fetch_config_version(
          Assistant.t(),
          non_neg_integer() | String.t() | nil,
          non_neg_integer()
        ) :: AssistantConfigVersion.t() | nil
  defp fetch_config_version(assistant, nil, _organization_id),
    do: Repo.preload(assistant, :active_config_version).active_config_version

  defp fetch_config_version(assistant, config_version_id, organization_id) do
    AssistantConfigVersion
    |> where(
      [v],
      v.id == ^config_version_id and v.assistant_id == ^assistant.id and
        v.organization_id == ^organization_id and is_nil(v.deleted_at)
    )
    |> Repo.one()
  end

  @spec build_assistant_chat_payload(
          String.t(),
          String.t() | nil,
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) :: map()
  defp build_assistant_chat_payload(
         input,
         conversation_id,
         kaapi_uuid,
         kaapi_version_number,
         organization_id,
         user_id,
         request_id
       ) do
    %{
      query: %{input: input, conversation: build_conversation(conversation_id)},
      config: %{id: kaapi_uuid, version: kaapi_version_number},
      callback_url: build_assistant_chat_callback_url(organization_id),
      request_metadata: %{request_id: request_id, user_id: user_id},
      include_guardrail_metadata:
        Flags.get_flag_enabled(:is_ai_guardrail_enabled, Partners.organization(organization_id))
    }
  end

  @spec build_conversation(String.t() | nil) :: map()
  defp build_conversation(nil), do: %{auto_create: true}
  defp build_conversation(conversation_id), do: %{id: conversation_id}

  @spec build_assistant_chat_callback_url(non_neg_integer()) :: String.t()
  defp build_assistant_chat_callback_url(organization_id) do
    organization = Partners.organization(organization_id)
    Glific.api_callback_base(organization.shortcode) <> "/kaapi/assistant_chat"
  end

  @doc """
  Handles Kaapi's async assistant chat callback, publishing the result over the
  `assistant_chat_response` subscription on the `"{organization_id}:{user_id}"` topic.
  """
  @spec handle_assistant_chat_callback(non_neg_integer(), map()) :: :ok
  def handle_assistant_chat_callback(
        organization_id,
        %{"metadata" => %{"request_id" => request_id, "user_id" => user_id}} = params
      ) do
    Absinthe.Subscription.publish(
      GlificWeb.Endpoint,
      build_assistant_chat_response(params, request_id),
      [{:assistant_chat_response, "#{organization_id}:#{user_id}"}]
    )

    :ok
  end

  def handle_assistant_chat_callback(organization_id, params) do
    Glific.log_exception(%Error{
      message: "Unexpected assistant_chat callback payload for org_id=#{organization_id}",
      reason: Glific.SafeLog.safe_inspect(params),
      organization_id: organization_id
    })

    :ok
  end

  @spec build_assistant_chat_response(map(), String.t()) :: map()
  defp build_assistant_chat_response(%{"success" => true} = params, request_id) do
    params
    |> LlmCalls.guardrail_metadata()
    |> Map.merge(%{
      request_id: request_id,
      conversation_id: get_in(params, ["data", "response", "conversation_id"]),
      answer: get_in(params, ["data", "response", "output", "content", "value"]),
      errors: []
    })
  end

  defp build_assistant_chat_response(params, request_id) do
    error_message = params["error"] || Glific.SafeLog.safe_inspect(params["errors"])

    %{
      request_id: request_id,
      conversation_id: nil,
      answer: nil,
      errors: [%{key: "error", message: error_message}]
    }
  end

  @doc """
  Handles the callback from Kaapi for knowledge base creation.
  """
  @spec handle_knowledge_base_callback(map) ::
          KnowledgeBaseVersion.t() | {:error, String.t()}
  def handle_knowledge_base_callback(%{"data" => %{"job_id" => job_id} = data}) do
    knowledge_base_version_params =
      case get_in(data, ["collection", "knowledge_base_id"]) do
        nil ->
          %{status: data["status"]}

        llm_service_id ->
          %{status: data["status"], llm_service_id: llm_service_id}
      end

    with {:ok, knowledge_base_version} <-
           Repo.fetch_by(KnowledgeBaseVersion, %{kaapi_job_id: job_id}),
         {:ok, knowledge_base_version} <-
           apply_callback_updates(knowledge_base_version, knowledge_base_version_params),
         :ok <-
           update_linked_config_version(
             knowledge_base_version,
             data["status"],
             data["error_message"]
           ) do
      knowledge_base_version
    else
      {:error, [_, "Resource not found"]} ->
        Logger.error(
          "Failed to update knowledge base version status, Knowledge Base Version not found. Job ID: #{job_id}"
        )

        {:error, "Failed to update knowledge base version status"}

      {:error, :failed} ->
        Logger.error("Knowledge Base Version already failed, Job ID: #{job_id}")

        {:error, "Failed to update knowledge base version status"}
    end
  end

  @spec update_linked_config_version(KnowledgeBaseVersion.t(), String.t(), String.t() | nil) ::
          :ok
  defp update_linked_config_version(knowledge_base_version, status, error_message)
       when status != "SUCCESSFUL" do
    knowledge_base_version =
      Repo.preload(knowledge_base_version, [
        :knowledge_base,
        assistant_config_versions: :assistant
      ])

    failure_reason = error_message || "Knowledge base creation failed with status #{status}"

    case knowledge_base_version.assistant_config_versions do
      [config_version] ->
        update_config_version_status(config_version, %{
          status: :failed,
          failure_reason: failure_reason
        })

        send_kb_notification(
          knowledge_base_version,
          "Knowledge Base creation failed for assistant \"#{config_version.assistant.name}\". " <>
            "Reason: #{failure_reason}. Please try again.",
          %{
            assistant_name: config_version.assistant.name,
            config_version_id: config_version.id,
            failure_reason: failure_reason
          }
        )

      _ ->
        nil
    end

    :ok
  end

  # When the knowledge base is ready, register the linked config version with Kaapi
  # and update its status based on the Kaapi response.
  defp update_linked_config_version(knowledge_base_version, "SUCCESSFUL", _error_message) do
    knowledge_base_version =
      Repo.preload(knowledge_base_version, assistant_config_versions: :assistant)

    case knowledge_base_version.assistant_config_versions do
      [config_version] ->
        create_deferred_kaapi_config(config_version, knowledge_base_version)

      _ ->
        nil
    end

    :ok
  end

  @spec create_deferred_kaapi_config(AssistantConfigVersion.t(), KnowledgeBaseVersion.t()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, any()}
  defp create_deferred_kaapi_config(config_version, knowledge_base_version) do
    assistant = config_version.assistant

    kaapi_config = %{
      name: assistant.name,
      model: config_version.model,
      prompt: config_version.prompt,
      description: config_version.description || "Assistant configuration",
      settings: config_version.settings || %{},
      input_guardrails: config_version.input_guardrails,
      output_guardrails: config_version.output_guardrails,
      knowledge_base_ids: [knowledge_base_version.llm_service_id],
      organization_id: assistant.organization_id
    }

    if is_nil(assistant.kaapi_uuid),
      do: deferred_create_new_assistant(assistant, config_version, kaapi_config),
      else: deferred_create_new_version(assistant, config_version, kaapi_config)
  end

  @spec deferred_create_new_assistant(Assistant.t(), AssistantConfigVersion.t(), map()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, any()}
  defp deferred_create_new_assistant(assistant, config_version, kaapi_config) do
    case Kaapi.create_assistant_config(kaapi_config, assistant.organization_id) do
      {:ok, kaapi_response} ->
        kaapi_version_number = kaapi_response.data.version.version

        assistant
        |> Assistant.changeset(%{kaapi_uuid: kaapi_response.data.id})
        |> Repo.update()

        update_config_version_status(config_version, %{
          status: :ready,
          kaapi_version_number: kaapi_version_number
        })

      {:error, reason} ->
        Logger.error(
          "Deferred Kaapi config creation failed for assistant #{assistant.id}: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        update_config_version_status(config_version, %{
          status: :failed,
          failure_reason:
            "Deferred Kaapi config creation failed: #{Glific.SafeLog.safe_inspect(reason)}"
        })

        {:error, "Deferred Kaapi config creation failed: #{Glific.SafeLog.safe_inspect(reason)}"}
    end
  end

  @spec deferred_create_new_version(Assistant.t(), AssistantConfigVersion.t(), map()) ::
          {:ok, AssistantConfigVersion.t()} | {:error, any()}
  defp deferred_create_new_version(assistant, config_version, kaapi_config) do
    case Kaapi.create_config_version(
           assistant.kaapi_uuid,
           kaapi_config,
           assistant.organization_id
         ) do
      {:ok, kaapi_response} ->
        kaapi_version_number = kaapi_response.data.version

        update_config_version_status(config_version, %{
          status: :ready,
          kaapi_version_number: kaapi_version_number
        })

      {:error, reason} ->
        Logger.error(
          "Deferred Kaapi config version creation failed for assistant #{assistant.id}: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        update_config_version_status(config_version, %{
          status: :failed,
          failure_reason:
            "Deferred Kaapi config creation failed: #{Glific.SafeLog.safe_inspect(reason)}"
        })

        {:error, "Deferred Kaapi config creation failed: #{Glific.SafeLog.safe_inspect(reason)}"}
    end
  end

  # Private
  @spec maybe_create_knowledge_base(map()) ::
          {:ok, KnowledgeBase.t()} | {:error, Ecto.Changeset.t()}
  defp maybe_create_knowledge_base(%{id: id}) when not is_nil(id),
    do: Repo.fetch(KnowledgeBase, id)

  defp maybe_create_knowledge_base(params) do
    params = %{name: generate_knowledge_base_name(), organization_id: params[:organization_id]}
    create_knowledge_base(params)
  end

  # Similar to `create_knowledge_base_version/1`, but first builds the
  # Knowledge Base Version params and then creates a new Knowledge Base Version.
  @spec create_knowledge_base_version(KnowledgeBase.t(), map()) ::
          {:ok, KnowledgeBaseVersion.t()} | {:error, Ecto.Changeset.t()}
  defp create_knowledge_base_version(knowledge_base, params) do
    files_details =
      Enum.reduce(params.media_info, %{}, fn info, files ->
        Map.put(files, info.file_id, info)
      end)

    total_size =
      Enum.reduce(params.media_info, 0, fn info, acc -> acc + (info[:file_size] || 0) end)

    params = %{
      knowledge_base_id: knowledge_base.id,
      organization_id: params[:organization_id],
      files: files_details,
      size: total_size,
      status: :in_progress,
      llm_service_id: generate_temporary_llm_service_id()
    }

    create_knowledge_base_version(params)
  end

  @spec generate_knowledge_base_name() :: String.t()
  defp generate_knowledge_base_name do
    random_string =
      24
      |> :crypto.strong_rand_bytes()
      |> Base.encode32(case: :lower, padding: false)
      |> binary_part(0, 24)

    "VectorStore-#{random_string}"
  end

  # Temporary LLM Service ID that looks like what is
  # generated by Kaapi or other providers.
  @spec generate_temporary_llm_service_id() :: String.t()
  defp generate_temporary_llm_service_id do
    random_string =
      24
      |> :crypto.strong_rand_bytes()
      |> Base.encode32(case: :lower, padding: false)
      |> binary_part(0, 24)

    "temporary-vs-#{random_string}"
  end

  @spec build_collection_params(KnowledgeBaseVersion.t(), map()) :: map()
  defp build_collection_params(%KnowledgeBaseVersion{id: id, files: files}, params) do
    organization = Partners.organization(params[:organization_id])

    callback_url =
      Glific.api_callback_base(organization.shortcode) <>
        "/kaapi/knowledge_base_version"

    # Kaapi dedupes on name, so a retried request returns the running job instead of a new collection
    %{
      name: "kbv_#{id}",
      documents: Map.keys(files),
      callback_url: callback_url
    }
  end

  @spec apply_callback_updates(KnowledgeBaseVersion.t(), map()) ::
          {:ok, KnowledgeBaseVersion.t()} | {:error, Ecto.Changeset.t()} | {:error, :failed}
  defp apply_callback_updates(%{status: :failed}, _), do: {:error, :failed}

  defp apply_callback_updates(knowledge_base_version, %{status: status} = params) do
    params = Map.put(params, :status, @knowledge_base_version_status_mapping[status])
    update_knowledge_base_version(knowledge_base_version, params)
  end

  @doc """
  Checks for in-progress KnowledgeBaseVersions that have exceeded
  """
  @spec process_timeouts(non_neg_integer()) :: :ok
  def process_timeouts(org_id) do
    org_id
    |> find_timed_out_versions()
    |> Enum.each(fn knowledge_base_version ->
      mark_as_failed(knowledge_base_version)
    end)

    :ok
  end

  @spec find_timed_out_versions(non_neg_integer()) :: [KnowledgeBaseVersion.t()]
  defp find_timed_out_versions(org_id) do
    timeout_threshold = DateTime.utc_now() |> DateTime.add(-@timeout_hours, :hour)

    KnowledgeBaseVersion
    |> where([kbv], kbv.organization_id == ^org_id)
    |> where([kbv], kbv.status == :in_progress)
    |> where([kbv], kbv.inserted_at < ^timeout_threshold)
    |> preload([:knowledge_base, assistant_config_versions: :assistant])
    |> Repo.all()
  end

  @spec mark_as_failed(KnowledgeBaseVersion.t()) ::
          {:ok, Notifications.Notification.t()} | {:error, Ecto.Changeset.t()}
  defp mark_as_failed(knowledge_base_version) do
    Logger.warning(
      "Marking KnowledgeBaseVersion #{knowledge_base_version.id} as failed due to timeout"
    )

    {:ok, _updated} = update_knowledge_base_version(knowledge_base_version, %{status: :failed})

    affected_config_versions =
      knowledge_base_version.assistant_config_versions

    affected_config_version_ids = update_linked_config_versions(affected_config_versions)

    send_timeout_notification(
      knowledge_base_version,
      affected_config_versions,
      affected_config_version_ids
    )
  end

  @spec update_linked_config_versions([AssistantConfigVersion.t()]) :: [non_neg_integer()]
  defp update_linked_config_versions(config_versions) do
    Enum.map(config_versions, fn config_version ->
      {:ok, updated} =
        update_config_version_status(config_version, %{
          status: :failed,
          failure_reason: "Linked vector store creation timed out"
        })

      updated.id
    end)
  end

  @spec send_timeout_notification(KnowledgeBaseVersion.t(), [AssistantConfigVersion.t()], [
          non_neg_integer()
        ]) ::
          {:ok, Notifications.Notification.t()} | {:error, Ecto.Changeset.t()}
  defp send_timeout_notification(
         knowledge_base_version,
         affected_config_versions,
         affected_config_version_ids
       ) do
    affected_assistant_names =
      affected_config_versions
      |> Enum.map(& &1.assistant)
      |> Enum.map(& &1.name)
      |> Enum.uniq()

    send_kb_notification(
      knowledge_base_version,
      "Knowledge Base creation timeout",
      %{
        affected_config_version_ids: affected_config_version_ids,
        affected_assistant_names: affected_assistant_names
      }
    )
  end

  defp send_kb_notification(knowledge_base_version, message, entity) do
    entity =
      Map.merge(
        %{
          knowledge_base_version_id: knowledge_base_version.id,
          knowledge_base_id: knowledge_base_version.knowledge_base_id,
          knowledge_base_name: knowledge_base_version.knowledge_base.name,
          version_number: knowledge_base_version.version_number
        },
        entity
      )

    Notifications.create_notification(%{
      category: "Assistant",
      message: message,
      severity: Notifications.types().warning,
      organization_id: knowledge_base_version.organization_id,
      entity: entity
    })
  end

  @doc false
  @spec delete_from_kaapi(String.t() | nil, non_neg_integer()) ::
          :ok | {:error, any()}

  defp delete_from_kaapi(nil, _organization_id), do: :ok

  defp delete_from_kaapi(kaapi_uuid, organization_id) do
    case Kaapi.delete_config(kaapi_uuid, organization_id) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, "Failed to delete assistant from Kaapi: #{Glific.SafeLog.safe_inspect(reason)}"}
    end
  end
end
