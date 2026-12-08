defmodule Glific.Scripts.MigrateAssistantModel do
  @moduledoc """
  Moves every assistant live on a deprecated OpenAI model to that model's replacement and enables
  the PII guardrail, in one new version.

  `Glific.ThirdParty.Kaapi.model_replacements/0`, the same list that marks models deprecated in
  the model picker, maps each deprecated model to its replacement; `models:` overrides it. For
  an assistant live on a deprecated model, a new major version is copied from the live one (same
  prompt, knowledge base and guardrails, settings filtered to what the replacement accepts,
  reasoning `effort` kept, or `"low"` when unset), registered in Kaapi and only then made live.
  The assistant's other versions on any deprecated model are stamped deprecated in the same
  transaction. A live version on any other model without the PII guardrail gets a copy on the
  same model (`add_pii`).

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

      M.run(org_ids: [12], assistant_ids: [7])
      M.run(org_ids: [12], assistant_ids: [7], dry_run: false, sheet_url: url)
      M.run(org_ids: :all, dry_run: false, sheet_url: url)
      #=> {:ok, report} | {:stopped, %{run_id: "...", org_id: 12, assistant_id: 7, reason: "..."}}

      # after fixing the cause of a stop, resume with the same run id
      M.run(org_ids: :all, dry_run: false, sheet_url: url, run_id: "...")

      M.rollback(url, run_id: "...", org_ids: [12], assistant_ids: [7])
      M.verify(org_ids: :all)

  A run is a dry run unless `dry_run: false`: it only prints the actions. `org_ids` is a list or
  `:all`; `assistant_ids` limits the run to those assistants; `sleep_ms` pauses between
  assistants. Rollback only moves the live pointer back, without calling Kaapi, and leaves the
  stamps in place.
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

  @doc "Migrates assistants live on a deprecated model; a dry run (the default) only prints."
  @spec run(keyword()) :: result() | {:error, any()}
  def run(opts) do
    dry_run? = Keyword.get(opts, :dry_run, true)
    models = Keyword.get(opts, :models, Kaapi.model_replacements())

    with :ok <- validate(models, dry_run?, opts),
         {:ok, orgs} <- list_organizations(opts[:org_ids]),
         {:ok, orgs} <- scope_to_assistants(orgs, opts[:assistant_ids]),
         :ok <- ensure_target_models(orgs, models),
         :ok <- ensure_header(opts[:sheet_url], :write_if_empty, dry_run?),
         {:ok, journal} <- resume_journal(dry_run?, opts) do
      ctx = %{
        models: models,
        assistant_ids: opts[:assistant_ids],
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

  @doc "Lists assistants live on a deprecated model, without PII, or with unstamped deprecated versions."
  @spec verify(keyword()) :: [map()] | {:error, any()}
  def verify(opts \\ []) do
    sources = opts |> Keyword.get(:models, Kaapi.model_replacements()) |> Map.keys()

    with {:ok, orgs} <- list_organizations(Keyword.get(opts, :org_ids, :all)) do
      Enum.flat_map(orgs, fn org ->
        Repo.put_process_state(org.id)

        Assistant
        |> Repo.all()
        |> Repo.preload([:active_config_version, :config_versions])
        |> Enum.map(&%{org_id: org.id, assistant_id: &1.id, problems: problems(&1, sources)})
        |> Enum.reject(&(&1.problems == []))
      end)
    end
  end

  @spec problems(Assistant.t(), [String.t()]) :: [atom()]
  defp problems(%Assistant{active_config_version: live, config_versions: versions}, sources) do
    for {problem, true} <- [
          live_on_deprecated_model: live != nil and live.model in sources,
          pii_guardrail_missing: live != nil and not pii?(live),
          deprecated_versions_not_stamped:
            Enum.any?(versions, &unstamped_deprecated?(&1, live, sources))
        ],
        do: problem
  end

  @spec validate(map(), boolean(), keyword()) :: :ok | {:error, String.t()}
  defp validate(models, dry_run?, opts) do
    with :ok <- validate_models(models),
         :ok <- validate_assistant_ids(opts[:assistant_ids]),
         :ok <- validate_sleep(Keyword.get(opts, :sleep_ms, 0)) do
      validate_sheet(dry_run?, opts)
    end
  end

  @spec validate_models(any()) :: :ok | {:error, String.t()}
  defp validate_models(models) when is_map(models) and map_size(models) > 0 do
    case models |> Map.values() |> Enum.filter(&Map.has_key?(models, &1)) |> Enum.uniq() do
      [] -> :ok
      chained -> {:error, "target models cannot also be sources: #{Enum.join(chained, ", ")}"}
    end
  end

  defp validate_models(_models),
    do: {:error, "models must be a non-empty map of source model to target model"}

  @spec validate_assistant_ids(any()) :: :ok | {:error, String.t()}
  defp validate_assistant_ids(nil), do: :ok

  defp validate_assistant_ids([_ | _] = ids) do
    if Enum.all?(ids, &is_integer/1),
      do: :ok,
      else: {:error, "assistant_ids must be a list of ids"}
  end

  defp validate_assistant_ids(_ids), do: {:error, "assistant_ids must be a list of ids"}

  @spec validate_sleep(any()) :: :ok | {:error, String.t()}
  defp validate_sleep(sleep_ms) when is_integer(sleep_ms) and sleep_ms >= 0, do: :ok
  defp validate_sleep(_sleep_ms), do: {:error, "sleep_ms must be a non-negative integer"}

  @spec validate_sheet(boolean(), keyword()) :: :ok | {:error, String.t()}
  defp validate_sheet(false, opts) do
    if is_binary(opts[:sheet_url]),
      do: :ok,
      else: {:error, "sheet_url is required unless dry_run"}
  end

  defp validate_sheet(true, _opts), do: :ok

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

  @spec scope_to_assistants([Organization.t()], [non_neg_integer()] | nil) ::
          {:ok, [Organization.t()]} | {:error, String.t()}
  defp scope_to_assistants(orgs, nil), do: {:ok, orgs}

  defp scope_to_assistants(orgs, assistant_ids) do
    found =
      Assistant
      |> where([a], a.id in ^assistant_ids and a.organization_id in ^Enum.map(orgs, & &1.id))
      |> select([a], {a.id, a.organization_id})
      |> Repo.all(skip_organization_id: true)
      |> Map.new()

    case assistant_ids |> Enum.uniq() |> Enum.reject(&Map.has_key?(found, &1)) do
      [] ->
        owners = found |> Map.values() |> MapSet.new()
        {:ok, Enum.filter(orgs, &MapSet.member?(owners, &1.id))}

      missing ->
        {:error,
         "assistants not found in the selected organizations: #{Enum.join(missing, ", ")}"}
    end
  end

  @spec ensure_target_models([Organization.t()], map()) :: :ok | {:error, String.t()}
  defp ensure_target_models(orgs, models) do
    with %Organization{id: org_id} <- Enum.find(orgs, &kaapi_active?/1),
         {:ok, available} <- Kaapi.list_models(org_id) do
      names = Enum.map(available, & &1.model_name)

      case models |> Map.values() |> Enum.uniq() |> Enum.reject(&(&1 in names)) |> Enum.sort() do
        [] -> :ok
        missing -> {:error, "target models not available in Kaapi: #{Enum.join(missing, ", ")}"}
      end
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
    |> only_assistants(ctx.assistant_ids)
    |> Repo.all()
    |> Repo.preload(active_config_version: :knowledge_base_versions)
    |> each_until_stopped(&migrate_assistant(&1, org, ctx))
  end

  @spec only_assistants(Ecto.Query.t() | module(), [non_neg_integer()] | nil) ::
          Ecto.Query.t() | module()
  defp only_assistants(query, nil), do: query
  defp only_assistants(query, assistant_ids), do: where(query, [a], a.id in ^assistant_ids)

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
    case Map.fetch(ctx.models, live.model) do
      {:ok, target} -> copyable(assistant, {:migrate, target})
      :error -> if pii?(live), do: :none, else: copyable(assistant, {:add_pii, live.model})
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
    live = assistant.active_config_version
    pii = if pii?(live), do: "PII guardrail already on", else: "PII guardrail added"

    print(
      ctx,
      "org #{org.id} assistant #{assistant.id}: #{action} #{live.model} -> #{to_model}, #{pii}"
    )

    {:ok, [entry(org, assistant, action, to_model: to_model)]}
  end

  defp run_action({action, to_model}, assistant, org, ctx) do
    entry = entry(org, assistant, action, to_model: to_model, to_version_id: reserve_version_id())

    case attempt(assistant, entry, ctx) do
      {:ok, entry} ->
        Process.sleep(ctx.sleep_ms)
        {:ok, [entry]}

      {:error, {:sheet, reason}} ->
        fail_copy(assistant.id, entry.to_version_id)
        stopped(ctx, org, assistant, "journal write failed: #{text(reason)}")

      {:error, reason} ->
        if committed?(assistant.id, entry.to_version_id) do
          stop_after_commit(ctx, org, assistant, entry, text(reason))
        else
          fail_copy(assistant.id, entry.to_version_id)
          stop_after_failure(ctx, org, assistant, entry, text(reason))
        end
    end
  end

  @spec reserve_version_id() :: non_neg_integer()
  defp reserve_version_id do
    %{rows: [[id]]} =
      Repo.query!("SELECT nextval(pg_get_serial_sequence('assistant_config_versions', 'id'))")

    id
  end

  @spec committed?(non_neg_integer(), non_neg_integer()) :: boolean()
  defp committed?(assistant_id, copy_id) do
    live_id =
      Assistant
      |> where([a], a.id == ^assistant_id)
      |> select([a], a.active_config_version_id)
      |> Repo.one()

    live_id == copy_id
  end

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

  @spec attempt(Assistant.t(), map(), map()) :: {:ok, map()} | {:error, any()}
  defp attempt(assistant, entry, ctx) do
    live = assistant.active_config_version
    knowledge_base_version = List.first(live.knowledge_base_versions)

    with :ok <- append(ctx, journal_row(ctx, entry, :started)),
         {:ok, settings} <- copy_settings(live, entry.to_model, assistant.organization_id),
         kaapi_config = kaapi_config(assistant, entry, settings, knowledge_base_version),
         {:ok, copy} <-
           Assistants.insert_config_copy(assistant, kaapi_config, knowledge_base_version,
             id: entry.to_version_id
           ),
         {:ok, _kaapi_id} <- Assistants.create_kaapi_config_version(assistant, copy, kaapi_config),
         {:ok, version_ids} <- go_live(assistant, copy.id, entry, ctx),
         entry = %{entry | deprecated_version_ids: version_ids},
         :ok <- append(ctx, journal_row(ctx, entry, :succeeded)) do
      {:ok, %{entry | status: :succeeded}}
    end
  rescue
    exception ->
      Glific.log_exception(exception)
      {:error, Exception.message(exception)}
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
      description: version_description(live, entry),
      knowledge_base_ids: Enum.map(List.wrap(knowledge_base_version), & &1.llm_service_id),
      prompt: live.prompt
    }
  end

  @spec version_description(AssistantConfigVersion.t(), map()) :: String.t()
  defp version_description(live, entry) do
    changes =
      [
        entry.action == :migrate &&
          "model migrated from #{live.model} (deprecated) to #{entry.to_model}",
        not pii?(live) && "PII guardrail added"
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" and ")

    "Updated by System from Version #{live.major_version}.#{live.minor_version}: #{changes}."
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
          do: stamp_deprecated_versions(assistant.id, copy_id, entry.to_model, ctx),
          else: []
      else
        {:error, reason} -> Repo.rollback(reason)
        _not_ready -> Repo.rollback("The copied version is not ready in Kaapi")
      end
    end)
  end

  @spec stamp_deprecated_versions(non_neg_integer(), non_neg_integer(), String.t(), map()) ::
          [non_neg_integer()]
  defp stamp_deprecated_versions(assistant_id, copy_id, target, ctx) do
    {_count, ids} =
      AssistantConfigVersion
      |> where([v], v.assistant_id == ^assistant_id and v.id != ^copy_id)
      |> where([v], v.model in ^Map.keys(ctx.models) and is_nil(v.deprecated_at))
      |> select([v], v.id)
      |> update([v],
        set: [
          deprecated_at: ^DateTime.utc_now(),
          deprecation_reason:
            fragment("? || ' is deprecated; migrated to ' || ?", v.model, type(^target, :string))
        ]
      )
      |> Repo.update_all([])

    ids
  end

  @spec settle_interrupted(Assistant.t(), Organization.t(), map()) ::
          :ok | {:error, {:sheet, any()}}
  defp settle_interrupted(assistant, org, %{journal: journal} = ctx) do
    row = Map.get(journal, to_string(assistant.id), %{})

    entry =
      entry(org, assistant, nil,
        from_version_id: row["from_version_id"],
        to_model: row["to_model"]
      )

    case row do
      %{"status" => "started", "to_version_id" => copy_id} ->
        if copy_id != "" and to_string(assistant.active_config_version_id) == copy_id do
          append(
            ctx,
            journal_row(ctx, %{entry | to_version_id: copy_id}, :succeeded, action: row["action"])
          )
        else
          fail_copy(assistant.id, copy_id)

          append_interrupted(
            ctx,
            %{entry | to_version_id: copy_id},
            row,
            "interrupted; unfinished copy marked failed"
          )
        end

      _settled ->
        :ok
    end
  end

  @spec append_interrupted(map(), map(), map(), String.t()) :: :ok | {:error, {:sheet, any()}}
  defp append_interrupted(ctx, entry, row, reason),
    do: append(ctx, journal_row(ctx, entry, :failed, action: row["action"], reason: reason))

  @spec fail_copy(non_neg_integer(), non_neg_integer() | String.t()) :: :ok
  defp fail_copy(assistant_id, id) when is_binary(id) do
    case Integer.parse(id) do
      {id, ""} -> fail_copy(assistant_id, id)
      _no_copy -> :ok
    end
  end

  defp fail_copy(assistant_id, id) do
    AssistantConfigVersion
    |> where([v], v.id == ^id and v.assistant_id == ^assistant_id and v.status == :in_progress)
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

  @spec unstamped_deprecated?(
          AssistantConfigVersion.t(),
          AssistantConfigVersion.t() | nil,
          [String.t()]
        ) :: boolean()
  defp unstamped_deprecated?(version, live, sources),
    do:
      version.model in sources and is_nil(version.deprecated_at) and
        version.id != (live && live.id)

  @spec now() :: String.t()
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  @spec text(any()) :: String.t()
  defp text(reason) when is_binary(reason), do: reason
  defp text(%{body: %{error: message}}) when is_binary(message), do: message
  defp text(reason), do: Glific.SafeLog.safe_inspect(reason)
end
