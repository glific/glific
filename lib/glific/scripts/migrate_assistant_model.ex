defmodule Glific.Scripts.MigrateAssistantModel do
  @moduledoc """
  Moves the live version of every assistant from one OpenAI model to another, enables the PII
  guardrail on it, and deprecates the versions left on the old model. One run is one source
  model, one target model and one deprecation reason.

  For each assistant with a live version on the source model, a new major version is copied
  from the live one (same prompt, knowledge base and guardrails, settings filtered to what the
  target accepts, reasoning `effort` set to `"low"`), registered in Kaapi and only then made
  live. The previous live version stays in history. Every version of the assistant on the
  source model, drafts included, is stamped with `deprecated_at` and `deprecation_reason`.
  Assistants without a live version are not copied but their source-model versions are stamped.
  Live versions on any other model that lack the PII guardrail get a copy on the same model.

  ## Runbook (IEx, `gigalixir remote_console`)

  The next model change needs only the source model, the target model and a reason.

      alias Glific.Scripts.MigrateAssistantModel, as: M
      sheet = "https://docs.google.com/spreadsheets/d/<id>/edit?gid=0"

      # 1. Dry run for one organization first (read-only)
      {:ok, plan} = M.plan("gpt-4o", "gpt-6-luna", reason: "gpt-4o shutdown 2027-01-14", org_ids: [12])
      M.summary(plan)

      # 2. Optional: record the plan in the sheet without changing anything
      {:ok, _} = M.apply(plan, dry_run: true, sheet_url: sheet, sheet_org_id: 1)

      # 3. Apply (refuses if live state changed since the plan or the sheet is unusable)
      {:ok, report} = M.apply(plan, sheet_url: sheet, sheet_org_id: 1, sleep_ms: 500)

      # 4. All organizations: plan with `org_ids: :all`, then apply the same way
      {:ok, plan} = M.plan("gpt-4o", "gpt-6-luna", reason: "gpt-4o shutdown 2027-01-14", org_ids: :all)

      # 5. Confirm no live assistant is on the source or a deprecated model or lacks the guardrail,
      #    and no source-model version is left unstamped. Empty means complete only with `source:`
      #    set to the planned source model.
      {:ok, []} = M.verify(:all, source: "gpt-4o")

  `plan` refuses a reason that already stamps any version in the selected organizations ("reason
  already used; use a unique reason per run"), so a later run, or a re-run after a partial one,
  needs a new reason (for example a `-2` suffix); that is what keeps one run's rollback from ever
  clearing another run's stamps. Re-running is otherwise safe: migrated assistants plan as
  `current`, and stamps are set only where `deprecated_at` is null. Re-run `verify` with the source
  model after every run, and after any rollback.

  The new version has no evaluation runs, so an assistant's last evaluation shows blank until
  an evaluation is re-run on the migrated version.

  A crash can leave a copy `:in_progress` that Kaapi never confirmed (only this script creates
  an in-progress major version). List those (dry run by default), then mark them failed so the assistant can be edited again:

      M.fail_abandoned_copies([12], 30)
      M.fail_abandoned_copies([12], 30, dry_run: false)

  ## Rollback

  Reads the run sheet, or takes the rows from the `apply/2` report when the sheet could not be
  written (rows with `dry_run = false` and status `migrated` or `stamped`). Per
  assistant, live is repointed to `from_version_id` only if it is still `to_version_id`, and
  only the versions listed in the row's `stamped_version_ids` are cleared; otherwise the row is
  skipped and reported. Rows from a sheet without that column are rejected. Kaapi is not
  called: flows resolve the Kaapi version from the live pointer.

      M.rollback(sheet, sheet_org_id: 1, org_ids: [12])
      M.rollback(sheet, sheet_org_id: 1, org_ids: [12], assistant_ids: [7])
      M.rollback(report, org_ids: [12])

  ## Safety

  - `plan/3` and `summary/1` write nothing.
  - Each assistant's sheet row is written right after its change, so a crash mid-run still
    leaves a rollback record. The sheet header is verified before anything changes; if the
    sheet is unusable the run refuses. Rows go to the tab named by the URL's `gid` (the first
    tab's `gid=0` when absent), looked up by its `sheetId`, so tab order and visibility do not
    matter; an unknown `gid` is refused. Rollback reads the same `gid`.
    A failed sheet write for an assistant that was changed is logged and reported, and stops
    every further change in the run (`sheet_unavailable`): the report keeps that assistant's
    row, so keep the report and pass it to `rollback/2` if needed. Share the sheet narrowly and
    do not edit rows: it is the rollback record.
  - After an organization runs, each assistant it changed is checked (live is the new version
    and every source-model version is stamped). Only assistants that fail the check are undone;
    undo outcomes are `reconcile_rolled_back`, `reconcile_live_version_changed` (live moved
    meanwhile, left alone) or `reconcile_restore_failed`.
  - An exception for one assistant marks its copy `:failed`, is logged, and the run moves on.
    After `:max_consecutive_failures` (default 3) failed assistants in a row, the rest of that
    organization's copies are skipped as `kaapi_unavailable`.
  - A stamp never covers a version that is live at that moment (checked under the lock
    `Assistants.set_live_version/2` takes), so a manager's activation is never deprecated away.
  - A copy is refused (`live_version_changed`) if live is no longer the version that was
    planned; Kaapi failures leave the new version `:failed` and live untouched.
  """

  require Logger

  import Ecto.Query
  import Kernel, except: [apply: 2]

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.VersionDeprecation
  alias Glific.Partners.Organization
  alias Glific.Repo
  alias Glific.Scripts.AssistantMigrationSheet
  alias Glific.ThirdParty.Kaapi

  @type org_ids :: :all | [non_neg_integer()]

  @type entry :: %{
          assistant_id: non_neg_integer(),
          assistant: String.t(),
          action: :migrate | :add_pii | :stamp_only | :current | :skip,
          skip_reason: atom() | nil,
          from_version_id: non_neg_integer() | nil,
          from_version: String.t() | nil,
          from_model: String.t() | nil,
          pii_added: boolean(),
          dropped_settings: [String.t()],
          to_model: String.t() | nil,
          versions_to_stamp: non_neg_integer()
        }

  @type plan :: %{
          source: String.t(),
          target: String.t(),
          reason: String.t(),
          planned_at: DateTime.t(),
          orgs: [%{org_id: non_neg_integer(), org: String.t(), entries: [entry()]}]
        }

  @description_prefix "Model migration: "
  @copy_actions [:migrate, :add_pii]
  @stamp_actions [:migrate, :add_pii, :stamp_only, :current]

  @doc """
  Builds a read-only plan of what a run would do. `opts` needs `:reason` and `:org_ids`.
  """
  @spec plan(String.t(), String.t(), keyword()) :: {:ok, plan()} | {:error, String.t()}
  def plan(source, target, opts) do
    with :ok <- validate_run(source, target, opts),
         {:ok, orgs} <- list_organizations(opts[:org_ids]),
         :ok <- ensure_reason_unused(orgs, String.trim(opts[:reason])),
         :ok <- ensure_target_model(orgs, target) do
      {:ok,
       %{
         source: source,
         target: target,
         reason: String.trim(opts[:reason]),
         planned_at: DateTime.utc_now(),
         orgs: Enum.map(orgs, &plan_organization(&1, source, target))
       }}
    end
  end

  @doc "Counts the organizations, assistants and versions a plan would touch, with skip reasons."
  @spec summary(plan()) :: map()
  def summary(plan) do
    orgs = Enum.map(plan.orgs, &summarize_organization/1)

    %{
      source: plan.source,
      target: plan.target,
      reason: plan.reason,
      totals: %{
        orgs: length(orgs),
        assistants: sum(orgs, :assistants),
        migrate: sum(orgs, :migrate),
        add_pii: sum(orgs, :add_pii),
        stamp_only: sum(orgs, :stamp_only),
        current: sum(orgs, :current),
        skipped: orgs |> Enum.flat_map(& &1.skipped) |> length(),
        versions_to_stamp: sum(orgs, :versions_to_stamp)
      },
      orgs: orgs
    }
  end

  @doc """
  Runs a plan. Options: `:sheet_url` and `:sheet_org_id` (required unless `dry_run: true`),
  `:sleep_ms` between Kaapi calls, `:max_consecutive_failures` (default 3) before an organization's
  remaining copies are skipped, `dry_run: true` to record the plan without changing anything (a
  dry run given no sheet options skips the sheet). Sheet options that are supplied must be valid.
  A failed sheet write for a changed assistant stops every further change in the run
  (`sheet_unavailable`); the report still holds that row, so `rollback/2` accepts it.
  """
  @spec apply(plan(), keyword()) :: {:ok, map()} | {:error, any()}
  def apply(plan, opts) do
    dry_run = Keyword.get(opts, :dry_run, false)

    with :ok <- validate_apply_options(opts),
         :ok <- ensure_plan_current(plan),
         {:ok, sheet_tab} <- preflight_sheet(opts) do
      context = %{
        plan: plan,
        dry_run: dry_run,
        sheet_url: opts[:sheet_url],
        sheet_org_id: opts[:sheet_org_id],
        sheet_tab: sheet_tab,
        sleep_ms: Keyword.get(opts, :sleep_ms, 0),
        max_consecutive_failures: Keyword.get(opts, :max_consecutive_failures, 3),
        run_meta: %{
          run_at: DateTime.to_iso8601(DateTime.utc_now()),
          dry_run: dry_run,
          reason: plan.reason
        }
      }

      {orgs, _halted?} =
        Enum.map_reduce(plan.orgs, false, &apply_organization(&1, context, &2))

      {:ok,
       %{
         dry_run: dry_run,
         run_meta: context.run_meta,
         orgs: orgs,
         totals: run_totals(orgs)
       }}
    end
  end

  @doc """
  Reverts the rows of a run, read from the run sheet URL or taken from the `apply/2` report
  (the way to revert a run whose sheet writes failed). Options: `:org_ids` (required) and
  `:sheet_org_id` (required for a URL), `:assistant_ids` to narrow to some assistants.
  """
  @spec rollback(String.t() | map(), keyword()) :: {:ok, [map()]} | {:error, any()}
  def rollback(sheet_url, opts) when is_binary(sheet_url) do
    with {:ok, sheet_org_id} <- fetch_option(opts, :sheet_org_id),
         {:ok, org_ids} <- fetch_option(opts, :org_ids),
         {:ok, rows} <-
           preserving_context(fn -> AssistantMigrationSheet.read(sheet_org_id, sheet_url) end) do
      {:ok, rollback_rows(rows, org_ids, opts[:assistant_ids])}
    end
  end

  def rollback(%{orgs: orgs, run_meta: run_meta}, opts) do
    with {:ok, org_ids} <- fetch_option(opts, :org_ids) do
      rows =
        for org <- orgs,
            result <- org.results,
            do: sheet_row(Map.get(result, :rollback_source, result), org, run_meta)

      {:ok, rollback_rows(Enum.map(rows, &stringify_row/1), org_ids, opts[:assistant_ids])}
    end
  end

  @spec rollback_rows([map()], org_ids(), [non_neg_integer()] | nil) :: [map()]
  defp rollback_rows(rows, org_ids, assistant_ids) do
    undone = undone_rows(rows)

    rows
    |> Enum.filter(&rollback_row?(&1, org_ids, assistant_ids))
    |> Enum.reject(&(row_key(&1) in undone))
    |> Enum.reverse()
    |> Enum.group_by(& &1["org_id"])
    |> Enum.flat_map(fn {org_id, org_rows} -> rollback_organization(org_id, org_rows) end)
  end

  @spec stringify_row(map()) :: map()
  defp stringify_row(row), do: Map.new(row, fn {key, value} -> {key, to_string(value)} end)

  @doc """
  Lists live versions still on a model Kaapi deprecates or without the PII guardrail and, when
  `:source` is given, live versions still on it and assistants (live or not) with source-model
  versions not yet stamped. An empty list means the migration is complete only when `:source`
  is the planned source model.
  """
  @spec verify(org_ids(), keyword()) :: {:ok, [map()]} | {:error, String.t()}
  def verify(org_ids \\ :all, opts \\ []) do
    with {:ok, orgs} <- list_organizations(org_ids) do
      {:ok, Enum.flat_map(orgs, &verify_organization(&1, opts[:source]))}
    end
  end

  @doc """
  Finds copies this script left `:in_progress` with no Kaapi version for longer than the given
  minutes, in the given organizations, and marks them failed unless `dry_run: true` (default).
  A copy whose registration still holds its advisory lock is reported as `active_registration`
  and left alone.
  """
  @spec fail_abandoned_copies([non_neg_integer()], pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, String.t()}
  def fail_abandoned_copies(org_ids, older_than_minutes, opts \\ [])
      when is_list(org_ids) and is_integer(older_than_minutes) and older_than_minutes > 0 do
    dry_run = Keyword.get(opts, :dry_run, true)

    cutoff =
      DateTime.utc_now()
      |> DateTime.add(-older_than_minutes * 60, :second)
      |> DateTime.truncate(:second)

    with {:ok, orgs} <- list_organizations(org_ids) do
      {:ok, Enum.flat_map(orgs, &abandoned_copies(&1, cutoff, dry_run))}
    end
  end

  @spec abandoned_copies(Organization.t(), DateTime.t(), boolean()) :: [map()]
  defp abandoned_copies(org, cutoff, dry_run) do
    with_organization(org.id, fn ->
      query =
        from(v in AssistantConfigVersion,
          where:
            v.status == :in_progress and is_nil(v.kaapi_version_number) and
              v.bump_type == :major and like(v.description, ^"#{@description_prefix}%") and
              v.inserted_at < ^cutoff
        )

      listed =
        select(query, [v], %{
          org_id: v.organization_id,
          assistant_id: v.assistant_id,
          version_id: v.id
        })

      found = Repo.all(listed)

      if dry_run,
        do: Enum.map(found, &Map.put(&1, :marked_failed, false)),
        else: Enum.flat_map(found, &fail_abandoned_copy/1)
    end)
  end

  @spec fail_abandoned_copy(map()) :: [map()]
  defp fail_abandoned_copy(copy) do
    case Assistants.fail_copy_unless_registering(
           copy.version_id,
           "Abandoned by an interrupted model migration"
         ) do
      :failed ->
        [Map.put(copy, :marked_failed, true)]

      :active_registration ->
        [copy |> Map.put(:marked_failed, false) |> Map.put(:skipped, :active_registration)]

      :not_in_progress ->
        []
    end
  end

  @spec validate_run(String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  defp validate_run(source, target, opts) do
    cond do
      not (is_binary(opts[:reason]) and String.trim(opts[:reason]) != "") ->
        {:error, "reason is required"}

      opts[:org_ids] != :all and not (is_list(opts[:org_ids]) and opts[:org_ids] != []) ->
        {:error, "org_ids is required: :all or a list of organization ids"}

      source == target ->
        {:error, "source and target models are the same"}

      true ->
        :ok
    end
  end

  @spec validate_apply_options(keyword()) :: :ok | {:error, String.t()}
  defp validate_apply_options(opts) do
    sheet_given? = not is_nil(opts[:sheet_url]) or not is_nil(opts[:sheet_org_id])

    cond do
      valid_sheet_options?(opts) -> :ok
      Keyword.get(opts, :dry_run, false) and not sheet_given? -> :ok
      true -> {:error, "sheet_url and sheet_org_id are required"}
    end
  end

  @spec valid_sheet_options?(keyword()) :: boolean()
  defp valid_sheet_options?(opts) do
    is_binary(opts[:sheet_url]) and String.trim(opts[:sheet_url]) != "" and
      is_integer(opts[:sheet_org_id]) and opts[:sheet_org_id] > 0
  end

  @spec preflight_sheet(keyword()) ::
          {:ok, String.t() | nil} | {:error, {:sheet_unusable, any()}}
  defp preflight_sheet(opts) do
    if valid_sheet_options?(opts) do
      case preserving_context(fn ->
             AssistantMigrationSheet.preflight(opts[:sheet_org_id], opts[:sheet_url])
           end) do
        {:ok, tab} -> {:ok, tab}
        {:error, reason} -> {:error, {:sheet_unusable, reason}}
      end
    else
      {:ok, nil}
    end
  end

  @spec ensure_reason_unused([Organization.t()], String.t()) :: :ok | {:error, String.t()}
  defp ensure_reason_unused(orgs, reason) do
    used? =
      Enum.any?(orgs, fn org ->
        with_organization(org.id, fn ->
          Repo.exists?(from(v in AssistantConfigVersion, where: v.deprecation_reason == ^reason))
        end)
      end)

    if used?,
      do: {:error, "reason already used; use a unique reason per run"},
      else: :ok
  end

  @spec ensure_target_model([Organization.t()], String.t()) :: :ok | {:error, String.t()}
  defp ensure_target_model(orgs, target) do
    case preserving_context(fn -> Enum.find(orgs, &kaapi_active?/1) end) do
      nil -> :ok
      org -> check_model_listed(preserving_context(fn -> Kaapi.list_models(org.id) end), target)
    end
  end

  @spec check_model_listed({:ok, [map()]} | {:error, any()}, String.t()) ::
          :ok | {:error, String.t()}
  defp check_model_listed({:ok, models}, target) do
    if Enum.any?(models, &(&1.model_name == target)),
      do: :ok,
      else: {:error, "target model #{target} is not available in Kaapi"}
  end

  defp check_model_listed({:error, reason}, _target),
    do: {:error, "could not list Kaapi models: #{Glific.SafeLog.safe_inspect(reason)}"}

  @spec kaapi_active?(Organization.t() | non_neg_integer()) :: boolean()
  defp kaapi_active?(%Organization{id: id}), do: kaapi_active?(id)
  defp kaapi_active?(org_id), do: match?({:ok, _}, Kaapi.fetch_kaapi_creds(org_id))

  @spec fetch_option(keyword(), atom()) :: {:ok, any()} | {:error, String.t()}
  defp fetch_option(opts, key) do
    case opts[key] do
      nil -> {:error, "#{key} is required"}
      value -> {:ok, value}
    end
  end

  @spec list_organizations(org_ids() | nil) :: {:ok, [Organization.t()]} | {:error, String.t()}
  defp list_organizations(:all) do
    orgs =
      Organization
      |> where([o], o.is_active)
      |> order_by([o], o.id)
      |> Repo.all(skip_organization_id: true)

    {:ok, orgs}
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

  @spec with_organization(non_neg_integer(), (-> result)) :: result when result: var
  defp with_organization(org_id, fun) do
    preserving_context(fn ->
      Repo.put_process_state(org_id)
      fun.()
    end)
  end

  @spec preserving_context((-> result)) :: result when result: var
  defp preserving_context(fun) do
    previous_org_id = Repo.get_organization_id()
    previous_user = Repo.get_current_user()
    logged_org_id = Logger.metadata()[:org_id]
    logged_user_id = Logger.metadata()[:user_id]

    try do
      fun.()
    after
      Repo.clear_process_state()
      if previous_org_id, do: Repo.put_organization_id(previous_org_id)
      if previous_user, do: Repo.put_current_user(previous_user)
      Logger.metadata(org_id: logged_org_id, user_id: logged_user_id)
    end
  end

  @spec plan_organization(Organization.t(), String.t(), String.t()) :: map()
  defp plan_organization(org, source, target) do
    with_organization(org.id, fn ->
      %{org_id: org.id, org: org.name, entries: plan_entries(source, target)}
    end)
  end

  @spec plan_entries(String.t(), String.t()) :: [entry()]
  defp plan_entries(source, target) do
    Assistant
    |> order_by([a], a.id)
    |> Repo.all()
    |> Repo.preload([:config_versions, active_config_version: :knowledge_base_versions])
    |> Enum.map(&plan_entry(&1, source, target))
  end

  @spec plan_entry(Assistant.t(), String.t(), String.t()) :: entry()
  defp plan_entry(assistant, source, target) do
    live = assistant.active_config_version
    to_model = copy_model(live, source, target)

    {action, skip_reason} =
      assistant |> plan_action(to_model, source) |> require_kaapi(assistant.organization_id)

    {action, skip_reason, preview} = preview_for(assistant, action, skip_reason, to_model)

    %{
      assistant_id: assistant.id,
      assistant: assistant.name,
      action: action,
      skip_reason: skip_reason,
      from_version_id: live && live.id,
      from_version: live && AssistantConfigVersion.version_label(live),
      from_model: live && live.model,
      to_model: to_model,
      pii_added: preview.pii_added,
      dropped_settings: preview.dropped_settings,
      versions_to_stamp: versions_to_stamp(assistant, action, source)
    }
  end

  @spec require_kaapi({atom(), atom() | nil}, non_neg_integer()) :: {atom(), atom() | nil}
  defp require_kaapi({action, nil}, org_id) when action in @copy_actions do
    if kaapi_active?(org_id), do: {action, nil}, else: {:skip, :kaapi_not_active}
  end

  defp require_kaapi(planned, _org_id), do: planned

  @spec preview_for(Assistant.t(), atom(), atom() | nil, String.t() | nil) ::
          {atom(), atom() | nil, map()}
  defp preview_for(assistant, action, nil, to_model) when action in @copy_actions do
    case Assistants.preview_copy(assistant, to_model) do
      {:ok, preview} -> {action, nil, preview}
      {:error, reason} -> {:skip, preview_skip_reason(reason), no_preview()}
    end
  end

  defp preview_for(_assistant, action, skip_reason, _to_model),
    do: {action, skip_reason, no_preview()}

  @spec no_preview() :: map()
  defp no_preview, do: %{pii_added: false, dropped_settings: []}

  @spec preview_skip_reason(String.t()) :: atom()
  defp preview_skip_reason("Kaapi is not active"), do: :kaapi_not_active
  defp preview_skip_reason("Kaapi has no config for model" <> _), do: :model_unavailable
  defp preview_skip_reason(_reason), do: :kaapi_unavailable

  @spec copy_model(AssistantConfigVersion.t() | nil, String.t(), String.t()) :: String.t() | nil
  defp copy_model(nil, _source, _target), do: nil
  defp copy_model(%{model: source}, source, target), do: target
  defp copy_model(%{model: model}, _source, _target), do: model

  @spec plan_action(Assistant.t(), String.t() | nil, String.t()) ::
          {:migrate | :add_pii | :stamp_only | :current | :skip, atom() | nil}
  defp plan_action(assistant, to_model, source) do
    case Assistants.copy_eligibility(assistant, to_model) do
      :copy ->
        if assistant.active_config_version.model == source,
          do: {:migrate, nil},
          else: {:add_pii, nil}

      {:skip, :no_live_version} ->
        {:stamp_only, nil}

      {:skip, :already_current} ->
        {:current, nil}

      {:skip, reason} ->
        {:skip, reason}
    end
  end

  @spec versions_to_stamp(Assistant.t(), atom(), String.t()) :: non_neg_integer()
  defp versions_to_stamp(assistant, action, source) when action in @stamp_actions,
    do: Enum.count(assistant.config_versions, &(&1.model == source and is_nil(&1.deprecated_at)))

  defp versions_to_stamp(_assistant, _action, _source), do: 0

  @spec summarize_organization(map()) :: map()
  defp summarize_organization(%{org_id: org_id, org: org, entries: entries}) do
    %{
      org_id: org_id,
      org: org,
      assistants: length(entries),
      migrate: Enum.count(entries, &(&1.action == :migrate)),
      add_pii: Enum.count(entries, &(&1.action == :add_pii)),
      stamp_only: Enum.count(entries, &(&1.action == :stamp_only)),
      current: Enum.count(entries, &(&1.action == :current)),
      skipped:
        for(
          %{action: :skip} = entry <- entries,
          do: %{
            assistant_id: entry.assistant_id,
            assistant: entry.assistant,
            reason: entry.skip_reason
          }
        ),
      versions_to_stamp: entries |> Enum.map(& &1.versions_to_stamp) |> Enum.sum()
    }
  end

  @spec sum([map()], atom()) :: non_neg_integer()
  defp sum(orgs, key), do: orgs |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  @spec ensure_plan_current(plan()) :: :ok | {:error, {:plan_drifted, [non_neg_integer()]}}
  defp ensure_plan_current(plan) do
    drifted =
      for org <- plan.orgs,
          with_organization(org.org_id, fn -> plan_entries(plan.source, plan.target) end) !=
            org.entries,
          do: org.org_id

    if drifted == [], do: :ok, else: {:error, {:plan_drifted, drifted}}
  end

  @spec apply_organization(map(), map(), boolean()) :: {map(), boolean()}
  defp apply_organization(org, %{dry_run: true} = context, halted?) do
    results = Enum.map(org.entries, &(&1 |> planned_result() |> record(org, context)))
    {%{org_id: org.org_id, org: org.org, status: :planned, results: results}, halted?}
  end

  defp apply_organization(org, context, halted?) do
    with_organization(org.org_id, fn ->
      {results, {_failures, halted?}} =
        Enum.map_reduce(org.entries, {0, halted?}, fn entry, {failures, halted?} ->
          result = entry |> run_entry(failures, halted?, context) |> record(org, context)
          pause_after_copy(entry, result, context)
          {result, {next_failures(result, failures), halted? or sheet_write_lost?(result)}}
        end)

      results = Enum.map(results, &reconcile(&1, org, context))

      status =
        if Enum.any?(results, &(&1.reason in ["kaapi_unavailable", "sheet_unavailable"])),
          do: :stopped,
          else: :completed

      {%{org_id: org.org_id, org: org.org, status: status, results: results}, halted?}
    end)
  end

  @spec pause_after_copy(entry(), map(), map()) :: :ok
  defp pause_after_copy(%{action: action}, %{reason: reason}, %{sleep_ms: sleep_ms})
       when action in @copy_actions and sleep_ms > 0 and
              reason not in ["kaapi_unavailable", "sheet_unavailable"],
       do: Process.sleep(sleep_ms)

  defp pause_after_copy(_entry, _result, _context), do: :ok

  @spec sheet_write_lost?(map()) :: boolean()
  defp sheet_write_lost?(%{status: status, sheet_error: error}),
    do: status in [:migrated, :stamped] and not is_nil(error)

  @spec run_entry(entry(), non_neg_integer(), boolean(), map()) :: map()
  defp run_entry(%{action: action} = entry, _failures, true, _context)
       when action != :skip,
       do: %{base_result(entry) | status: :skipped, reason: "sheet_unavailable"}

  defp run_entry(%{action: action} = entry, failures, false, context)
       when action in @copy_actions and failures >= context.max_consecutive_failures,
       do: %{base_result(entry) | status: :skipped, reason: "kaapi_unavailable"}

  defp run_entry(entry, _failures, _halted?, context), do: apply_entry(entry, context)

  @spec next_failures(map(), non_neg_integer()) :: non_neg_integer()
  defp next_failures(%{status: :failed}, failures), do: failures + 1
  defp next_failures(%{status: :migrated}, _failures), do: 0
  defp next_failures(_result, failures), do: failures

  @spec base_result(entry()) :: map()
  defp base_result(entry) do
    %{
      assistant_id: entry.assistant_id,
      assistant: entry.assistant,
      from_version_id: entry.from_version_id,
      from_version: entry.from_version,
      from_model: entry.from_model,
      to_version_id: nil,
      to_version: nil,
      to_model: entry.to_model,
      pii_added: false,
      dropped_settings: [],
      stamped_version_ids: [],
      failed_version_id: nil,
      status: :unchanged,
      reason: nil,
      sheet_error: nil
    }
  end

  @spec planned_result(entry()) :: map()
  defp planned_result(entry) do
    reason = to_string(if entry.action == :skip, do: entry.skip_reason, else: entry.action)

    %{
      base_result(entry)
      | status: :planned,
        reason: reason,
        pii_added: entry.pii_added,
        dropped_settings: entry.dropped_settings
    }
  end

  @spec apply_entry(entry(), map()) :: map()
  defp apply_entry(%{action: action} = entry, context) when action in @copy_actions do
    copy_assistant(entry, context.plan)
  rescue
    exception -> failed_result(entry, exception)
  end

  defp apply_entry(%{action: :skip} = entry, _context),
    do: %{base_result(entry) | status: :skipped, reason: to_string(entry.skip_reason)}

  defp apply_entry(entry, context) do
    result = stamp(base_result(entry), entry, context.plan)
    %{result | status: if(result.stamped_version_ids == [], do: :unchanged, else: :stamped)}
  rescue
    exception -> failed_result(entry, exception)
  end

  @spec failed_result(entry(), Exception.t()) :: map()
  defp failed_result(entry, exception) do
    Glific.log_exception(exception)
    %{base_result(entry) | status: :failed, reason: Exception.message(exception)}
  end

  @spec copy_assistant(entry(), plan()) :: map()
  defp copy_assistant(entry, plan) do
    result = base_result(entry)

    case Assistants.copy_live_version(entry.assistant_id, %{
           model: entry.to_model,
           description: description(entry, plan),
           expected_live_version_id: entry.from_version_id
         }) do
      {:ok, copy} ->
        %{
          result
          | from_version_id: copy.from.id,
            from_version: AssistantConfigVersion.version_label(copy.from),
            from_model: copy.from.model,
            to_version_id: copy.to.id,
            to_version: AssistantConfigVersion.version_label(copy.to),
            pii_added: copy.pii_added,
            dropped_settings: copy.dropped_settings,
            status: :migrated
        }
        |> stamp_after_copy(entry, plan)

      {:skip, reason} ->
        %{result | status: :skipped, reason: to_string(reason)}

      {:skip, reason, copy_id} ->
        %{result | status: :skipped, reason: "#{reason} (copy #{copy_id} kept ready)"}

      {:error, %{reason: reason, failed_version_id: failed_version_id}} ->
        %{result | status: :failed, reason: reason, failed_version_id: failed_version_id}
    end
  end

  @spec description(entry(), plan()) :: String.t()
  defp description(%{action: :migrate}, plan),
    do: "#{@description_prefix}#{plan.source} -> #{plan.target}"

  defp description(_entry, _plan), do: "#{@description_prefix}enable PII guardrail"

  # A stamp failure here leaves live moved; the reconcile pass catches it and undoes the copy.
  @spec stamp_after_copy(map(), entry(), plan()) :: map()
  defp stamp_after_copy(result, entry, plan) do
    stamp(result, entry, plan)
  rescue
    exception ->
      Glific.log_exception(exception)
      %{result | reason: Exception.message(exception)}
  end

  @spec stamp(map(), entry(), plan()) :: map()
  defp stamp(result, entry, plan) do
    ids = VersionDeprecation.deprecate_model(entry.assistant_id, plan.source, plan.reason)
    %{result | stamped_version_ids: ids}
  end

  @spec reconcile(map(), map(), map()) :: map()
  defp reconcile(%{status: status} = result, org, context) when status in [:migrated, :stamped] do
    case reconcile_problem(result, context.plan.source) do
      nil -> result
      problem -> result |> undo(problem, context.plan.reason) |> record(org, context)
    end
  end

  defp reconcile(result, _org, _context), do: result

  @spec reconcile_problem(map(), String.t()) :: atom() | nil
  defp reconcile_problem(result, source) do
    live_id =
      Repo.one(
        from(a in Assistant,
          where: a.id == ^result.assistant_id,
          select: a.active_config_version_id
        )
      )

    unstamped? =
      Repo.exists?(
        from(v in AssistantConfigVersion,
          where:
            v.assistant_id == ^result.assistant_id and v.model == ^source and
              is_nil(v.deprecated_at)
        )
      )

    cond do
      result.to_version_id && live_id != result.to_version_id -> :live_not_on_new_version
      unstamped? -> :source_versions_not_stamped
      true -> nil
    end
  end

  @spec undo(map(), atom(), String.t()) :: map()
  defp undo(result, problem, reason) do
    restored =
      if result.to_version_id,
        do:
          restore_live_version(
            result.assistant_id,
            result.to_version_id,
            result.from_version_id,
            result.stamped_version_ids,
            reason
          ),
        else: clear_stamped(result.assistant_id, result.stamped_version_ids, reason)

    status =
      case restored do
        {:ok, _cleared} -> :reconcile_rolled_back
        {:error, :live_version_changed} -> :reconcile_live_version_changed
        {:error, _reason} -> :reconcile_restore_failed
      end

    undone = %{result | status: status, reason: to_string(problem)}

    if status == :reconcile_rolled_back,
      do: undone,
      else: Map.put(undone, :rollback_source, result)
  end

  @spec clear_stamped(non_neg_integer(), [non_neg_integer()], String.t()) ::
          {:ok, non_neg_integer()} | {:error, :stamps_not_cleared}
  defp clear_stamped(assistant_id, stamped_ids, reason) do
    case {VersionDeprecation.clear_ids(assistant_id, stamped_ids, reason), stamped_ids} do
      {0, [_ | _]} -> {:error, :stamps_not_cleared}
      {count, _} -> {:ok, count}
    end
  end

  @spec restore_live_version(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [non_neg_integer()],
          String.t()
        ) :: {:ok, non_neg_integer()} | {:error, any()}
  defp restore_live_version(assistant_id, expected_live_id, restore_id, stamped_ids, reason) do
    Repo.transaction(fn ->
      Assistants.lock_assistant(assistant_id)

      cleared =
        assistant_id
        |> VersionDeprecation.clear_ids([restore_id | stamped_ids], reason)
        |> ensure_stamps_cleared(stamped_ids)

      case Assistants.repoint_live_version_locked(assistant_id, expected_live_id, restore_id) do
        {:ok, _assistant} -> cleared
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @spec ensure_stamps_cleared(non_neg_integer(), [non_neg_integer()]) :: non_neg_integer()
  defp ensure_stamps_cleared(0, [_ | _]), do: Repo.rollback(:stamps_not_cleared)
  defp ensure_stamps_cleared(count, _stamped_ids), do: count

  @spec record(map(), map(), map()) :: map()
  defp record(%{status: :unchanged} = result, _org, _context), do: result
  defp record(result, _org, %{sheet_url: nil}), do: result

  defp record(result, org, context) do
    appended =
      preserving_context(fn ->
        AssistantMigrationSheet.append(
          context.sheet_org_id,
          context.sheet_url,
          context.sheet_tab,
          [
            sheet_row(result, org, context.run_meta)
          ]
        )
      end)

    case appended do
      :ok -> result
      {:error, reason} -> %{result | sheet_error: Glific.SafeLog.safe_inspect(reason)}
    end
  end

  @spec sheet_row(map(), map(), map()) :: map()
  defp sheet_row(result, org, run_meta) do
    %{
      "run_at" => run_meta.run_at,
      "dry_run" => run_meta.dry_run,
      "org_id" => org.org_id,
      "org" => org.org,
      "assistant_id" => result.assistant_id,
      "assistant" => result.assistant,
      "from_version_id" => result.from_version_id,
      "from_version" => version_text(result.from_version),
      "to_version_id" => result.to_version_id,
      "to_version" => version_text(result.to_version),
      "from_model" => result.from_model,
      "to_model" => result.to_model,
      "pii_added" => result.pii_added,
      "dropped_settings" => Enum.join(result.dropped_settings, ","),
      "deprecation_reason" => run_meta.reason,
      "status" => result.status,
      "reason" => one_line(result.reason),
      "failed_version_id" => result.failed_version_id,
      "stamped_version_ids" => Enum.join(result.stamped_version_ids, ",")
    }
  end

  @spec one_line(String.t() | nil) :: String.t() | nil
  defp one_line(nil), do: nil

  defp one_line(text),
    do: text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 300)

  # A bare "1.0" would be reformatted to "1" by the sheet's number parsing.
  @spec version_text(String.t() | nil) :: String.t() | nil
  defp version_text(nil), do: nil
  defp version_text(label), do: "v" <> label

  @spec run_totals([map()]) :: map()
  defp run_totals(orgs) do
    results = Enum.flat_map(orgs, & &1.results)

    results
    |> Enum.frequencies_by(& &1.status)
    |> Map.put(:sheet_write_errors, Enum.count(results, & &1.sheet_error))
    |> Map.put(:orgs_stopped, Enum.count(orgs, &(&1.status == :stopped)))
  end

  @spec rollback_row?(map(), org_ids(), [non_neg_integer()] | nil) :: boolean()
  defp rollback_row?(row, org_ids, assistant_ids) do
    String.downcase(row["dry_run"] || "") == "false" and
      row["status"] in ["migrated", "stamped"] and
      id_selected?(row["org_id"], org_ids) and
      (is_nil(assistant_ids) or id_selected?(row["assistant_id"], assistant_ids))
  end

  @spec id_selected?(String.t() | nil, org_ids() | [non_neg_integer()]) :: boolean()
  defp id_selected?(_value, :all), do: true

  defp id_selected?(value, ids) do
    case Integer.parse(value || "") do
      {id, ""} -> id in ids
      _ -> false
    end
  end

  @spec rollback_organization(String.t(), [map()]) :: [map()]
  defp rollback_organization(org_id, rows) do
    with {id, ""} <- Integer.parse(org_id),
         true <-
           Repo.exists?(from(o in Organization, where: o.id == ^id), skip_organization_id: true) do
      with_organization(id, fn -> Enum.map(rows, &rollback_row(id, &1)) end)
    else
      _ -> Enum.map(rows, &rollback_result(nil, &1, :skipped_unknown_organization))
    end
  end

  @spec rollback_row(non_neg_integer(), map()) :: map()
  defp rollback_row(org_id, row) do
    case Integer.parse(row["assistant_id"]) do
      {assistant_id, ""} -> rollback_result(org_id, row, restore_assistant(row, assistant_id))
      _ -> rollback_result(org_id, row, :skipped_invalid_row)
    end
  end

  @spec restore_assistant(map(), non_neg_integer()) :: atom()
  defp restore_assistant(%{"status" => status} = row, assistant_id) do
    case parse_stamped_ids(row["stamped_version_ids"]) do
      {:ok, stamped_ids} when status == "stamped" ->
        clear_stamps(assistant_id, stamped_ids, row["deprecation_reason"] || "")

      {:ok, stamped_ids} ->
        repoint_and_clear(row, assistant_id, stamped_ids)

      {:error, outcome} ->
        outcome
    end
  end

  @spec parse_stamped_ids(String.t() | nil) :: {:ok, [non_neg_integer()]} | {:error, atom()}
  defp parse_stamped_ids(nil), do: {:error, :skipped_old_sheet_format}

  defp parse_stamped_ids(text) do
    parsed = text |> String.split(",", trim: true) |> Enum.map(&Integer.parse/1)

    if Enum.all?(parsed, &match?({_id, ""}, &1)),
      do: {:ok, Enum.map(parsed, &elem(&1, 0))},
      else: {:error, :skipped_invalid_row}
  end

  @spec repoint_and_clear(map(), non_neg_integer(), [non_neg_integer()]) :: atom()
  defp repoint_and_clear(row, assistant_id, stamped_ids) do
    with {from_id, ""} <- Integer.parse(row["from_version_id"]),
         {to_id, ""} <- Integer.parse(row["to_version_id"]) do
      case restore_live_version(
             assistant_id,
             to_id,
             from_id,
             stamped_ids,
             row["deprecation_reason"] || ""
           ) do
        {:ok, _cleared} -> :rolled_back
        {:error, :live_version_changed} -> :skipped_live_version_changed
        {:error, _reason} -> :failed
      end
    else
      _ -> :skipped_invalid_row
    end
  end

  @spec clear_stamps(non_neg_integer(), [non_neg_integer()], String.t()) :: atom()
  defp clear_stamps(assistant_id, stamped_ids, reason) do
    case clear_stamped(assistant_id, stamped_ids, reason) do
      {:ok, _count} -> :stamps_cleared
      {:error, _reason} -> :failed
    end
  end

  @spec undone_rows([map()]) :: MapSet.t()
  defp undone_rows(rows),
    do:
      for(
        row <- rows,
        row["status"] == "reconcile_rolled_back",
        into: MapSet.new(),
        do: row_key(row)
      )

  @spec row_key(map()) :: {String.t(), String.t(), String.t(), String.t()}
  defp row_key(row),
    do: {row["run_at"], row["org_id"], row["assistant_id"], row["to_version_id"]}

  @spec rollback_result(non_neg_integer() | nil, map(), atom()) :: map()
  defp rollback_result(org_id, row, outcome),
    do: %{org_id: org_id, assistant_id: row["assistant_id"], outcome: outcome}

  @spec verify_organization(Organization.t(), String.t() | nil) :: [map()]
  defp verify_organization(org, source) do
    with_organization(org.id, fn ->
      Assistant
      |> join(:left, [a], v in AssistantConfigVersion, on: v.id == a.active_config_version_id)
      |> select([a, v], %{
        org_id: a.organization_id,
        assistant_id: a.id,
        assistant: a.name,
        version_id: v.id,
        model: v.model,
        input_guardrails: v.input_guardrails,
        unstamped_source_versions:
          fragment(
            "(SELECT count(*) FROM assistant_config_versions u WHERE u.assistant_id = ? AND u.model = ? AND u.deprecated_at IS NULL AND u.id <> COALESCE(?, 0))",
            a.id,
            type(^source, :string),
            a.active_config_version_id
          )
      })
      |> order_by([a], a.id)
      |> Repo.all()
      |> Enum.map(&verify_problems(&1, source))
      |> Enum.reject(&(&1.problems == []))
    end)
  end

  @spec verify_problems(map(), String.t() | nil) :: map()
  defp verify_problems(live, source) do
    problems =
      live_problems(live, source) ++
        if(live.unstamped_source_versions > 0, do: [:source_versions_not_stamped], else: [])

    live
    |> Map.drop([:input_guardrails, :unstamped_source_versions])
    |> Map.put(:problems, problems)
  end

  @spec live_problems(map(), String.t() | nil) :: [atom()]
  defp live_problems(%{version_id: nil}, _source), do: []

  defp live_problems(live, source) do
    pii? = Enum.any?(live.input_guardrails, &(&1["type"] == "pii_remover"))

    for {problem, true} <- [
          deprecated_model: Kaapi.deprecated_model?(live.model),
          still_on_source_model: not is_nil(source) and live.model == source,
          pii_guardrail_missing: not pii?
        ],
        do: problem
  end
end
