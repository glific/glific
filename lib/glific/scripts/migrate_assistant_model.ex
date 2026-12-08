defmodule Glific.Scripts.MigrateAssistantModel do
  @moduledoc """
  Moves the live version of every assistant from one OpenAI model to another and enables the PII
  guardrail on it.

  For an assistant live on the source model, a new major version is copied from the live one
  (same prompt, knowledge base and guardrails, settings filtered to what the target accepts,
  reasoning `effort` kept, or `"low"` when unset), registered in Kaapi and only then made live.
  Versions of the assistant on the source model are stamped deprecated in the same transaction. A
  live version on another model without the PII guardrail gets a copy on the same model (`add_pii`).

  Run it from IEx by one admin in a quiet window: the script takes no locks, so nobody should
  edit assistants meanwhile and only one run should happen at a time.

  The journal is a Google Sheet, one per run, whose first tab must start with the `columns/0`
  header row. A real run writes that header to an empty sheet and refuses any other first row;
  rollback only reads, and refuses an empty or different header. Rows are only ever appended,
  with the SaaS organization's `google_sheets` credential.

  Any Kaapi error, exception or journal write failure stops the whole run, across organizations.

  ## Runbook

      alias Glific.Scripts.MigrateAssistantModel, as: M
      url = "https://docs.google.com/spreadsheets/d/<id>/edit?gid=0"

      M.run("gpt-4o", "gpt-6-luna", org_ids: [12])
      M.run("gpt-4o", "gpt-6-luna", org_ids: [12], dry_run: false, sheet_url: url)
      #=> {:ok, report} | {:stopped, %{run_id: "...", org_id: 12, assistant_id: 7, reason: "..."}}

      # after fixing the cause of a stop, resume with the same run id
      M.run("gpt-4o", "gpt-6-luna", org_ids: [12], dry_run: false, sheet_url: url, run_id: "...")

      M.rollback(url, run_id: "...", org_ids: [12], assistant_ids: [7])
      M.verify(source: "gpt-4o")

  The first call is a dry run: it only prints the actions. `org_ids` is a list or `:all`;
  `sleep_ms` pauses between assistants. Rollback only moves the live pointer back, without
  calling Kaapi, and leaves the stamps in place.
  """

  import Ecto.Query

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Partners.Organization
  alias Glific.Partners.Saas
  alias Glific.Repo
  alias Glific.Sheets
  alias Glific.Sheets.GoogleSheets
  alias Glific.ThirdParty.Kaapi

  @columns ~w(run_id at org_id org assistant_id assistant action from_version_id from_model
    to_model to_version_id deprecated_version_ids status reason)a

  @header_error "the sheet's first row must be the journal header (M.columns())"

  @pii_guardrail %{"type" => "pii_remover"}

  @type result :: {:ok, [map()]} | {:stopped, map()}

  @doc "Header row of the journal sheet."
  @spec columns() :: [String.t()]
  def columns, do: Enum.map(@columns, &Atom.to_string/1)

  @doc "Migrates assistants live on `source` to `target`; a dry run (the default) only prints."
  @spec run(String.t(), String.t(), keyword()) :: result() | {:error, any()}
  def run(source, target, opts) do
    dry_run? = Keyword.get(opts, :dry_run, true)

    with :ok <- validate(source, target, dry_run?, opts),
         {:ok, orgs} <- list_organizations(opts[:org_ids]),
         :ok <- ensure_target_model(orgs, target),
         :ok <- ensure_header(opts[:sheet_url], :write_if_empty, dry_run?),
         {:ok, journal} <- resume_journal(dry_run?, opts) do
      ctx = %{
        source: source,
        target: target,
        dry_run?: dry_run?,
        sheet_url: opts[:sheet_url],
        run_id: opts[:run_id] || Ecto.UUID.generate(),
        sleep_ms: Keyword.get(opts, :sleep_ms, 0),
        journal: journal
      }

      each_until_stopped(orgs, &migrate_organization(&1, ctx))
    end
  end

  @doc "Repoints assistants to the version they were live on before the journal's succeeded rows."
  @spec rollback(String.t(), keyword()) :: result() | {:error, any()}
  def rollback(sheet_url, opts) do
    with :ok <- ensure_header(sheet_url, :read_only, false),
         {:ok, rows} <- read_journal(sheet_url) do
      rolled_back =
        for %{"status" => "rolled_back"} = row <- rows, into: MapSet.new(), do: row_key(row)

      rows
      |> Enum.filter(&pending_rollback?(&1, rolled_back, opts))
      |> Enum.reverse()
      |> each_until_stopped(&rollback_row(&1, sheet_url))
    end
  end

  @doc "Lists assistants live on `:source`, without the PII guardrail, or with unstamped source versions."
  @spec verify(keyword()) :: [map()] | {:error, any()}
  def verify(opts) do
    with {:ok, orgs} <- list_organizations(Keyword.get(opts, :org_ids, :all)) do
      Enum.flat_map(orgs, fn org ->
        Repo.put_process_state(org.id)

        Assistant
        |> Repo.all()
        |> Repo.preload([:active_config_version, :config_versions])
        |> Enum.map(
          &%{org_id: org.id, assistant_id: &1.id, problems: problems(&1, opts[:source])}
        )
        |> Enum.reject(&(&1.problems == []))
      end)
    end
  end

  @spec problems(Assistant.t(), String.t() | nil) :: [atom()]
  defp problems(%Assistant{active_config_version: live, config_versions: versions}, source) do
    for {problem, true} <- [
          live_on_source: live != nil and live.model == source,
          pii_guardrail_missing: live != nil and not pii?(live),
          source_versions_not_stamped: Enum.any?(versions, &unstamped_source?(&1, live, source))
        ],
        do: problem
  end

  @spec validate(String.t(), String.t(), boolean(), keyword()) :: :ok | {:error, String.t()}
  defp validate(source, source, _dry_run?, _opts),
    do: {:error, "source and target models must differ"}

  defp validate(source, target, dry_run?, opts) do
    case Keyword.get(opts, :sleep_ms, 0) do
      sleep_ms when is_integer(sleep_ms) and sleep_ms >= 0 ->
        validate_sheet(source, target, dry_run?, opts)

      _ ->
        {:error, "sleep_ms must be a non-negative integer"}
    end
  end

  @spec validate_sheet(String.t(), String.t(), boolean(), keyword()) ::
          :ok | {:error, String.t()}
  defp validate_sheet(_source, _target, false, opts) do
    if is_binary(opts[:sheet_url]),
      do: :ok,
      else: {:error, "sheet_url is required unless dry_run"}
  end

  defp validate_sheet(_source, _target, true, _opts), do: :ok

  @spec list_organizations(:all | [non_neg_integer()] | nil) ::
          {:ok, [Organization.t()]} | {:error, String.t()}
  defp list_organizations(:all) do
    {:ok,
     Organization
     |> where([o], o.is_active)
     |> order_by([o], o.id)
     |> Repo.all(skip_organization_id: true)}
  end

  defp list_organizations(org_ids) when is_list(org_ids) do
    orgs =
      Organization
      |> where([o], o.id in ^org_ids)
      |> order_by([o], o.id)
      |> Repo.all(skip_organization_id: true)

    case org_ids -- Enum.map(orgs, & &1.id) do
      [] -> {:ok, orgs}
      unknown -> {:error, "unknown organization ids: #{Enum.join(unknown, ", ")}"}
    end
  end

  defp list_organizations(_org_ids), do: {:error, "org_ids must be :all or a list of ids"}

  @spec ensure_target_model([Organization.t()], String.t()) :: :ok | {:error, String.t()}
  defp ensure_target_model(orgs, target) do
    with %Organization{id: org_id} <- Enum.find(orgs, &kaapi_active?/1),
         {:ok, models} <- Kaapi.list_models(org_id) do
      if Enum.any?(models, &(&1.model_name == target)),
        do: :ok,
        else: {:error, "target model #{target} is not available in Kaapi"}
    else
      nil -> :ok
      {:error, reason} -> {:error, "could not list Kaapi models: #{text(reason)}"}
    end
  end

  @spec kaapi_active?(Organization.t()) :: boolean()
  defp kaapi_active?(org) do
    Repo.put_process_state(org.id)
    match?({:ok, _creds}, Kaapi.fetch_kaapi_creds(org.id))
  end

  @spec each_until_stopped([term()], (term() -> result())) :: result()
  defp each_until_stopped(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, report} ->
      case fun.(item) do
        {:ok, entries} -> {:cont, {:ok, report ++ entries}}
        {:stopped, _info} = stopped -> {:halt, stopped}
      end
    end)
  end

  @spec migrate_organization(Organization.t(), map()) :: result()
  defp migrate_organization(org, ctx) do
    Repo.put_process_state(org.id)

    Assistant
    |> order_by([a], a.id)
    |> Repo.all()
    |> Repo.preload(active_config_version: :knowledge_base_versions)
    |> each_until_stopped(&migrate_assistant(&1, org, ctx))
  end

  @spec migrate_assistant(Assistant.t(), Organization.t(), map()) :: result()
  defp migrate_assistant(assistant, org, ctx) do
    case settle_interrupted(assistant, org, ctx) do
      :ok ->
        assistant |> action(ctx) |> run_action(assistant, org, ctx)

      {:error, {:sheet, reason}} ->
        stopped(ctx, org, assistant, "journal write failed: #{text(reason)}")
    end
  end

  @spec action(Assistant.t(), map()) ::
          :none | {:skip, atom()} | {:migrate | :add_pii, String.t()}
  defp action(%Assistant{active_config_version: nil}, _ctx), do: {:skip, :no_live_version}

  defp action(%Assistant{active_config_version: live} = assistant, ctx) do
    cond do
      live.model == ctx.source -> copyable(assistant, {:migrate, ctx.target})
      pii?(live) -> :none
      true -> copyable(assistant, {:add_pii, live.model})
    end
  end

  @spec copyable(Assistant.t(), {atom(), String.t()}) :: {:skip, atom()} | {atom(), String.t()}
  defp copyable(assistant, action) do
    knowledge_bases = assistant.active_config_version.knowledge_base_versions

    cond do
      is_nil(assistant.kaapi_uuid) -> {:skip, :kaapi_uuid_missing}
      Enum.any?(knowledge_bases, &is_nil(&1.kaapi_job_id)) -> {:skip, :legacy_knowledge_base}
      Enum.any?(knowledge_bases, &(&1.status != :completed)) -> {:skip, :knowledge_base_not_ready}
      true -> action
    end
  end

  @spec run_action(:none | {atom(), any()}, Assistant.t(), Organization.t(), map()) :: result()
  defp run_action(:none, _assistant, _org, _ctx), do: {:ok, []}

  defp run_action({:skip, reason}, assistant, org, ctx) do
    print(ctx, "org #{org.id} assistant #{assistant.id}: skipped (#{reason})")
    {:ok, [entry(org, assistant, nil, reason: reason)]}
  end

  defp run_action({action, to_model}, assistant, org, %{dry_run?: true} = ctx) do
    print(
      ctx,
      "org #{org.id} assistant #{assistant.id}: #{action} " <>
        "#{assistant.active_config_version.model} -> #{to_model}"
    )

    {:ok, [entry(org, assistant, action, to_model: to_model)]}
  end

  defp run_action({action, to_model}, assistant, org, ctx) do
    entry = entry(org, assistant, action, to_model: to_model)
    started_at = DateTime.truncate(DateTime.utc_now(), :second)

    case attempt(assistant, entry, started_at, ctx) do
      {:ok, entry} ->
        Process.sleep(ctx.sleep_ms)
        {:ok, [entry]}

      {:error, {:sheet, reason}, copy} ->
        fail_copy(copy)
        stopped(ctx, org, assistant, "journal write failed: #{text(reason)}")

      {:error, reason, copy} ->
        case committed_version(assistant.id, entry) do
          nil ->
            fail_copy(copy)
            stop_after_failure(ctx, org, assistant, entry, text(reason))

          live ->
            stop_after_commit(
              ctx,
              org,
              assistant,
              %{entry | to_version_id: live.id},
              text(reason)
            )
        end
    end
  end

  @spec committed_version(non_neg_integer(), map()) :: AssistantConfigVersion.t() | nil
  defp committed_version(assistant_id, entry) do
    live =
      AssistantConfigVersion
      |> join(:inner, [v], a in Assistant, on: a.active_config_version_id == v.id)
      |> where([_v, a], a.id == ^assistant_id)
      |> Repo.one()

    if moved_to_target?(live, entry.to_model, entry.from_version_id), do: live
  end

  @spec moved_to_target?(AssistantConfigVersion.t() | nil, String.t(), term()) :: boolean()
  defp moved_to_target?(nil, _to_model, _from_version_id), do: false

  defp moved_to_target?(live, to_model, from_version_id),
    do: live.model == to_model and to_string(live.id) != to_string(from_version_id)

  @spec stop_after_commit(map(), Organization.t(), Assistant.t(), map(), String.t()) ::
          {:stopped, map()}
  defp stop_after_commit(ctx, org, assistant, entry, reason) do
    case append(ctx, journal_row(ctx, entry, :succeeded)) do
      :ok ->
        stopped(ctx, org, assistant, reason)

      {:error, {:sheet, sheet}} ->
        stopped(ctx, org, assistant, "#{reason}; journal write failed: #{text(sheet)}")
    end
  end

  @spec stop_after_failure(map(), Organization.t(), Assistant.t(), map(), String.t()) ::
          {:stopped, map()}
  defp stop_after_failure(ctx, org, assistant, entry, reason) do
    case append(ctx, journal_row(ctx, entry, :failed, reason: reason)) do
      :ok ->
        stopped(ctx, org, assistant, reason)

      {:error, {:sheet, sheet}} ->
        stopped(ctx, org, assistant, "#{reason}; journal write failed: #{text(sheet)}")
    end
  end

  @spec attempt(Assistant.t(), map(), DateTime.t(), map()) ::
          {:ok, map()} | {:error, any(), AssistantConfigVersion.t() | nil}
  defp attempt(assistant, entry, started_at, ctx) do
    with {:ok, copy, kaapi_config} <- prepare_copy(assistant, entry, started_at, ctx) do
      finish_migration(assistant, copy, kaapi_config, entry, ctx)
    end
  end

  @spec prepare_copy(Assistant.t(), map(), DateTime.t(), map()) ::
          {:ok, AssistantConfigVersion.t(), map()}
          | {:error, any(), AssistantConfigVersion.t() | nil}
  defp prepare_copy(assistant, entry, started_at, ctx) do
    live = assistant.active_config_version
    knowledge_base_version = List.first(live.knowledge_base_versions)
    started = journal_row(ctx, entry, :started, at: DateTime.to_iso8601(started_at))

    with :ok <- append(ctx, started),
         {:ok, settings} <- copy_settings(live, entry.to_model, assistant.organization_id),
         kaapi_config = kaapi_config(assistant, entry, settings, knowledge_base_version),
         {:ok, copy} <-
           Assistants.insert_config_copy(assistant, kaapi_config, knowledge_base_version) do
      record_copy(copy, kaapi_config, entry, ctx)
    else
      {:error, reason} -> {:error, reason, nil}
    end
  rescue
    exception ->
      Glific.log_exception(exception)
      {:error, Exception.message(exception), nil}
  end

  @spec record_copy(AssistantConfigVersion.t(), map(), map(), map()) ::
          {:ok, AssistantConfigVersion.t(), map()} | {:error, any(), AssistantConfigVersion.t()}
  defp record_copy(copy, kaapi_config, entry, ctx) do
    case append(ctx, journal_row(ctx, %{entry | to_version_id: copy.id}, :copied)) do
      :ok -> {:ok, copy, kaapi_config}
      {:error, reason} -> {:error, reason, copy}
    end
  end

  @spec finish_migration(Assistant.t(), AssistantConfigVersion.t(), map(), map(), map()) ::
          {:ok, map()} | {:error, any(), AssistantConfigVersion.t()}
  defp finish_migration(assistant, copy, kaapi_config, entry, ctx) do
    with {:ok, _kaapi_id} <- Assistants.create_kaapi_config_version(assistant, copy, kaapi_config),
         {:ok, version_ids} <- go_live(assistant, copy.id, entry, ctx),
         entry = %{entry | to_version_id: copy.id, deprecated_version_ids: version_ids},
         :ok <- append(ctx, journal_row(ctx, entry, :succeeded)) do
      {:ok, %{entry | status: :succeeded}}
    else
      {:error, reason} -> {:error, reason, copy}
    end
  rescue
    exception ->
      Glific.log_exception(exception)
      {:error, Exception.message(exception), copy}
  end

  @spec kaapi_config(Assistant.t(), map(), map(), map() | nil) :: map()
  defp kaapi_config(assistant, entry, settings, knowledge_base_version) do
    live = assistant.active_config_version

    %{
      settings: settings,
      input_guardrails:
        if(pii?(live), do: live.input_guardrails, else: live.input_guardrails ++ [@pii_guardrail]),
      output_guardrails: live.output_guardrails,
      model: entry.to_model,
      organization_id: assistant.organization_id,
      name: assistant.name,
      description: "Model migration: #{live.model} -> #{entry.to_model}",
      knowledge_base_ids: Enum.map(List.wrap(knowledge_base_version), & &1.llm_service_id),
      prompt: live.prompt
    }
  end

  @spec copy_settings(AssistantConfigVersion.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, any()}
  defp copy_settings(%{model: model, settings: settings}, model, _organization_id),
    do: {:ok, settings}

  defp copy_settings(%{settings: settings}, model, organization_id) do
    with {:ok, models} <- Kaapi.list_models(organization_id),
         %{config: %{} = config} <- Enum.find(models, &(&1.model_name == model)) do
      accepted = config |> Map.keys() |> Enum.map(&to_string/1)
      kept = Map.filter(settings, fn {key, _value} -> key in accepted end)
      {:ok, if("effort" in accepted, do: Map.put_new(kept, "effort", "low"), else: kept)}
    else
      {:error, reason} -> {:error, reason}
      _no_config -> {:error, "Kaapi returned no config for model #{model}"}
    end
  end

  @spec go_live(Assistant.t(), non_neg_integer(), map(), map()) ::
          {:ok, [non_neg_integer()]} | {:error, any()}
  defp go_live(assistant, copy_id, entry, ctx) do
    Repo.transaction(fn ->
      with %AssistantConfigVersion{status: :ready, kaapi_version_number: number}
           when not is_nil(number) <- Repo.get(AssistantConfigVersion, copy_id),
           {:ok, _assistant} <-
             assistant
             |> Assistant.set_active_config_version_changeset(%{
               active_config_version_id: copy_id,
               last_evaluation_run_id: nil
             })
             |> Repo.update() do
        if entry.action == :migrate,
          do: stamp_source_versions(assistant.id, copy_id, ctx),
          else: []
      else
        {:error, reason} -> Repo.rollback(reason)
        _not_ready -> Repo.rollback("The copied version is not ready in Kaapi")
      end
    end)
  end

  @spec stamp_source_versions(non_neg_integer(), non_neg_integer(), map()) :: [non_neg_integer()]
  defp stamp_source_versions(assistant_id, copy_id, ctx) do
    {_count, ids} =
      AssistantConfigVersion
      |> where([v], v.assistant_id == ^assistant_id and v.id != ^copy_id)
      |> where([v], v.model == ^ctx.source and is_nil(v.deprecated_at))
      |> select([v], v.id)
      |> Repo.update_all(
        set: [
          deprecated_at: DateTime.utc_now(),
          deprecation_reason: "#{ctx.source} is deprecated; migrated to #{ctx.target}"
        ]
      )

    ids
  end

  @spec settle_interrupted(Assistant.t(), Organization.t(), map()) ::
          :ok | {:error, {:sheet, any()}}
  defp settle_interrupted(assistant, org, %{journal: journal} = ctx) do
    case Map.get(journal, to_string(assistant.id)) do
      %{"status" => status} = row when status in ["started", "copied"] ->
        live = assistant.active_config_version

        entry =
          entry(org, assistant, nil,
            from_version_id: row["from_version_id"],
            to_model: row["to_model"]
          )

        if moved_to_target?(live, row["to_model"], row["from_version_id"]) do
          append(
            ctx,
            journal_row(ctx, %{entry | to_version_id: live.id}, :succeeded, action: row["action"])
          )
        else
          reason = abandon(row)
          append(ctx, journal_row(ctx, entry, :failed, action: row["action"], reason: reason))
        end

      _settled ->
        :ok
    end
  end

  @spec abandon(map()) :: String.t()
  defp abandon(%{"status" => "copied", "to_version_id" => copy_id}) do
    fail_copy(Repo.get(AssistantConfigVersion, copy_id))
    "interrupted; unfinished copy marked failed"
  end

  defp abandon(_started), do: "interrupted before the copy was recorded"

  @spec fail_copy(AssistantConfigVersion.t() | nil) :: :ok
  defp fail_copy(nil), do: :ok

  defp fail_copy(%AssistantConfigVersion{id: id}) do
    AssistantConfigVersion
    |> where([v], v.id == ^id and v.status == :in_progress)
    |> Repo.update_all(set: [status: :failed, failure_reason: "Model migration did not finish"])

    :ok
  end

  @spec ensure_header(String.t() | nil, :write_if_empty | :read_only, boolean()) ::
          :ok | {:error, any()}
  defp ensure_header(_sheet_url, _mode, true), do: :ok

  defp ensure_header(sheet_url, mode, false) do
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)
    columns = columns()

    case GoogleSheets.get_headers(Saas.organization_id(), spreadsheet_id) do
      {:ok, ^columns} ->
        :ok

      {:error, "No headers found in the spreadsheet"} when mode == :write_if_empty ->
        with {:error, {:sheet, reason}} <-
               append(%{sheet_url: sheet_url}, Map.new(columns, &{&1, &1})),
             do: {:error, "could not write the journal header: #{text(reason)}"}

      {:error, "No headers found in the spreadsheet"} ->
        {:error, @header_error}

      {:error, reason} ->
        {:error, "could not read the journal header: #{text(reason)}"}

      {:ok, _other} ->
        {:error, @header_error}
    end
  end

  @spec resume_journal(boolean(), keyword()) :: {:ok, map()} | {:error, any()}
  defp resume_journal(false, opts) do
    run_id = opts[:run_id]

    with true <- is_binary(run_id),
         {:ok, rows} <- read_journal(opts[:sheet_url]),
         [_ | _] = rows <- Enum.filter(rows, &(&1["run_id"] == run_id)) do
      {:ok, Map.new(rows, &{&1["assistant_id"], &1})}
    else
      false -> {:ok, %{}}
      [] -> {:error, "no journal rows for run_id #{run_id}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resume_journal(true, _opts), do: {:ok, %{}}

  @spec rollback_row(map(), String.t()) :: result()
  defp rollback_row(row, sheet_url) do
    [org_id, assistant_id, from_id] =
      Enum.map([row["org_id"], row["assistant_id"], row["from_version_id"]], &String.to_integer/1)

    Repo.put_process_state(org_id)
    rolled_back = row |> Map.put("status", "rolled_back") |> Map.put("at", now())

    with %AssistantConfigVersion{} <-
           Repo.get_by(AssistantConfigVersion, id: from_id, assistant_id: assistant_id),
         {1, _} <- repoint(assistant_id, String.to_integer(row["to_version_id"]), from_id),
         :ok <- append(%{sheet_url: sheet_url}, rolled_back) do
      {:ok, [%{org_id: org_id, assistant_id: assistant_id, status: :rolled_back}]}
    else
      {:error, {:sheet, reason}} ->
        reason = "journal write failed: #{text(reason)}"
        {:stopped, %{org_id: org_id, assistant_id: assistant_id, reason: reason}}

      {0, _} ->
        {:ok,
         [
           %{
             org_id: org_id,
             assistant_id: assistant_id,
             status: :skipped,
             reason: :live_version_changed
           }
         ]}

      _skipped ->
        {:ok, [%{org_id: org_id, assistant_id: assistant_id, status: :skipped}]}
    end
  end

  @spec repoint(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: {integer(), nil}
  defp repoint(assistant_id, to_id, from_id) do
    Assistant
    |> where([a], a.id == ^assistant_id and a.active_config_version_id == ^to_id)
    |> Repo.update_all(
      set: [
        active_config_version_id: from_id,
        updated_at: DateTime.truncate(DateTime.utc_now(), :second)
      ]
    )
  end

  @spec pending_rollback?(map(), MapSet.t(), keyword()) :: boolean()
  defp pending_rollback?(row, rolled_back, opts) do
    row["status"] == "succeeded" and not MapSet.member?(rolled_back, row_key(row)) and
      selected?(row, opts)
  end

  @spec selected?(map(), keyword()) :: boolean()
  defp selected?(row, opts) do
    in_scope?(row["run_id"], opts[:run_id] && [opts[:run_id]]) and
      in_scope?(row["org_id"], opts[:org_ids] && Enum.map(opts[:org_ids], &to_string/1)) and
      in_scope?(
        row["assistant_id"],
        opts[:assistant_ids] && Enum.map(opts[:assistant_ids], &to_string/1)
      )
  end

  @spec in_scope?(String.t(), [String.t()] | nil) :: boolean()
  defp in_scope?(_value, nil), do: true
  defp in_scope?(value, values), do: value in values

  @spec row_key(map()) :: {String.t(), String.t(), String.t()}
  defp row_key(row), do: {row["run_id"], row["assistant_id"], row["to_version_id"]}

  @spec read_journal(String.t()) :: {:ok, [map()]} | {:error, any()}
  defp read_journal(sheet_url) do
    range = "A:#{<<?A + length(@columns) - 1>>}"
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)
    padding = List.duplicate("", length(@columns))

    with {:ok, rows} <- GoogleSheets.get_values(Saas.organization_id(), spreadsheet_id, range) do
      {:ok,
       for(row <- Enum.drop(rows, 1), do: columns() |> Enum.zip(row ++ padding) |> Map.new())}
    end
  end

  @spec append(map(), map()) :: :ok | {:error, {:sheet, any()}}
  defp append(%{sheet_url: sheet_url}, row) do
    values = Enum.map(@columns, &(row |> cell(&1) |> to_string()))
    params = %{range: "A1", data: [values]}
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)

    case GoogleSheets.insert_row(Saas.organization_id(), spreadsheet_id, params,
           value_input_option: "RAW"
         ) do
      {:ok, _response} -> :ok
      {:error, reason} -> {:error, {:sheet, reason}}
    end
  rescue
    exception -> {:error, {:sheet, Exception.message(exception)}}
  end

  @spec cell(map(), atom()) :: term()
  defp cell(row, column), do: Map.get(row, column) || Map.get(row, Atom.to_string(column), "")

  @spec journal_row(map(), map(), atom(), keyword()) :: map()
  defp journal_row(ctx, entry, status, extra \\ []) do
    entry
    |> Map.merge(%{run_id: ctx.run_id, at: now(), status: status})
    |> Map.update!(:deprecated_version_ids, &Enum.join(&1, ","))
    |> Map.merge(Map.new(extra))
  end

  @spec entry(Organization.t(), Assistant.t(), atom() | nil, keyword()) :: map()
  defp entry(org, assistant, action, extra) do
    live = assistant.active_config_version

    Map.merge(
      %{
        org_id: org.id,
        org: org.name,
        assistant_id: assistant.id,
        assistant: assistant.name,
        action: action,
        from_version_id: live && live.id,
        from_model: live && live.model,
        to_model: nil,
        to_version_id: nil,
        deprecated_version_ids: [],
        status: if(action, do: :planned, else: :skipped),
        reason: nil
      },
      Map.new(extra)
    )
  end

  @spec stopped(map(), Organization.t(), Assistant.t(), String.t()) :: {:stopped, map()}
  defp stopped(ctx, org, assistant, reason) do
    {:stopped, %{run_id: ctx.run_id, org_id: org.id, assistant_id: assistant.id, reason: reason}}
  end

  @spec print(map(), String.t()) :: :ok
  defp print(%{dry_run?: true}, line), do: IO.puts(line)
  defp print(_ctx, _line), do: :ok

  @spec pii?(AssistantConfigVersion.t()) :: boolean()
  defp pii?(version), do: Enum.any?(version.input_guardrails, &(&1["type"] == "pii_remover"))

  @spec unstamped_source?(
          AssistantConfigVersion.t(),
          AssistantConfigVersion.t() | nil,
          String.t() | nil
        ) ::
          boolean()
  defp unstamped_source?(version, live, source),
    do:
      version.model == source and is_nil(version.deprecated_at) and
        version.id != (live && live.id)

  @spec now() :: String.t()
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  @spec text(any()) :: String.t()
  defp text(reason) when is_binary(reason), do: reason
  defp text(%{body: %{error: message}}) when is_binary(message), do: message
  defp text(reason), do: Glific.SafeLog.safe_inspect(reason)
end
