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

      # 3. Apply (refuses if live state changed since the plan)
      {:ok, report} = M.apply(plan, sheet_url: sheet, sheet_org_id: 1, sleep_ms: 500)

      # 4. All organizations: plan with `org_ids: :all`, then apply the same way
      {:ok, plan} = M.plan("gpt-4o", "gpt-6-luna", reason: "gpt-4o shutdown 2027-01-14", org_ids: :all)

      # 5. Confirm no live assistant is on a GPT-4 family model or lacks the PII guardrail
      {:ok, []} = M.verify()

  Re-running is safe: migrated assistants plan as `current`, and stamps are set only where
  `deprecated_at` is null.

  ## Rollback

  Reads the run sheet (rows with `dry_run = false` and status `migrated` or `stamped`). Per
  assistant, live is repointed to `from_version_id` only if it is still `to_version_id`, and
  the stamps carrying the row's `deprecation_reason` are cleared; otherwise the row is skipped
  and reported. Kaapi is not called: flows resolve the Kaapi version from the live pointer.

      M.rollback(sheet, sheet_org_id: 1, org_ids: [12])
      M.rollback(sheet, sheet_org_id: 1, org_ids: [12], assistant_ids: [7])

  ## Safety

  - `plan/3` and `summary/1` write nothing.
  - Each organization is reconciled after it runs (assistant, version and live-pointer counts,
    and no migrated assistant left on the source model); on a mismatch that organization is
    rolled back and none of its rows are written to the sheet as `migrated`.
  - The sheet rows of an organization are appended once it has been reconciled. A sheet write
    failure is logged and does not stop the run. Share the sheet narrowly and do not edit rows:
    it is the rollback record.
  - Kaapi failures leave the new version `:failed`, the live version untouched, and the run
    continues with the next assistant.
  """

  import Ecto.Query
  import Kernel, except: [apply: 2]

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.VersionDeprecation
  alias Glific.Partners.Organization
  alias Glific.Repo
  alias Glific.Scripts.AssistantMigrationSheet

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

  @gpt4_prefix "gpt-4"
  @copy_actions [:migrate, :add_pii]
  @stamp_actions [:migrate, :add_pii, :stamp_only, :current]

  @doc """
  Builds a read-only plan of what a run would do. `opts` needs `:reason` and `:org_ids`.
  """
  @spec plan(String.t(), String.t(), keyword()) :: {:ok, plan()} | {:error, String.t()}
  def plan(source, target, opts) do
    with :ok <- validate_run(source, target, opts),
         {:ok, orgs} <- list_organizations(opts[:org_ids]) do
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
  `:sleep_ms` between Kaapi calls, `dry_run: true` to record the plan without changing anything.
  """
  @spec apply(plan(), keyword()) :: {:ok, map()} | {:error, any()}
  def apply(plan, opts) do
    with :ok <- validate_apply_options(opts),
         :ok <- ensure_plan_current(plan) do
      context = %{
        plan: plan,
        dry_run: Keyword.get(opts, :dry_run, false),
        sheet_url: opts[:sheet_url],
        sheet_org_id: opts[:sheet_org_id],
        sleep_ms: Keyword.get(opts, :sleep_ms, 0),
        run_at: DateTime.to_iso8601(DateTime.utc_now())
      }

      orgs = Enum.map(plan.orgs, &apply_organization(&1, context))
      {:ok, %{dry_run: context.dry_run, orgs: orgs, totals: run_totals(orgs)}}
    end
  end

  @doc """
  Reverts the rows of a run sheet. Options: `:sheet_org_id` and `:org_ids` (required),
  `:assistant_ids` to narrow to some assistants.
  """
  @spec rollback(String.t(), keyword()) :: {:ok, [map()]} | {:error, any()}
  def rollback(sheet_url, opts) do
    with {:ok, sheet_org_id} <- fetch_option(opts, :sheet_org_id),
         {:ok, org_ids} <- fetch_option(opts, :org_ids),
         {:ok, rows} <- AssistantMigrationSheet.read(sheet_org_id, sheet_url) do
      assistant_ids = opts[:assistant_ids]

      results =
        rows
        |> Enum.filter(&rollback_row?(&1, org_ids, assistant_ids))
        |> Enum.reverse()
        |> Enum.group_by(& &1["org_id"])
        |> Enum.flat_map(fn {org_id, org_rows} -> rollback_organization(org_id, org_rows) end)

      {:ok, results}
    end
  end

  @doc """
  Lists live versions still on a GPT-4 family model or without the PII guardrail; an empty list
  means the migration is complete.
  """
  @spec verify(org_ids()) :: {:ok, [map()]} | {:error, String.t()}
  def verify(org_ids \\ :all) do
    with {:ok, orgs} <- list_organizations(org_ids) do
      {:ok, Enum.flat_map(orgs, &verify_organization/1)}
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
    if Keyword.get(opts, :dry_run, false) or (opts[:sheet_url] && opts[:sheet_org_id]),
      do: :ok,
      else: {:error, "sheet_url and sheet_org_id are required"}
  end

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
    previous = Repo.get_organization_id()
    Repo.put_process_state(org_id)

    try do
      fun.()
    after
      Repo.put_organization_id(previous)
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
    {action, skip_reason} = plan_action(assistant, to_model, source)
    preview = preview_for(assistant, action, to_model)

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

  @spec preview_for(Assistant.t(), atom(), String.t() | nil) :: map()
  defp preview_for(assistant, action, to_model) when action in @copy_actions do
    case Assistants.preview_copy(assistant, to_model) do
      {:ok, preview} -> preview
      {:error, _reason} -> %{pii_added: false, dropped_settings: []}
    end
  end

  defp preview_for(_assistant, _action, _to_model), do: %{pii_added: false, dropped_settings: []}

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

  @spec apply_organization(map(), map()) :: map()
  defp apply_organization(org, %{dry_run: true} = context) do
    results = Enum.map(org.entries, &planned_result/1)
    write_rows(org, results, context)
    %{org_id: org.org_id, org: org.org, status: :planned, mismatch: nil, results: results}
  end

  defp apply_organization(org, context) do
    with_organization(org.org_id, fn ->
      before_counts = count_records()
      results = Enum.map(org.entries, &apply_entry(&1, context))

      case reconcile(before_counts, count_records(), results, context.plan.source) do
        :ok ->
          write_rows(org, results, context)
          %{org_id: org.org_id, org: org.org, status: :completed, mismatch: nil, results: results}

        {:error, mismatch} ->
          results = undo_results(results)
          write_rows(org, results, context)

          %{
            org_id: org.org_id,
            org: org.org,
            status: :rolled_back,
            mismatch: mismatch,
            results: results
          }
      end
    end)
  end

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
      created_version_id: nil,
      status: :unchanged,
      reason: nil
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
    result = copy_assistant(entry, context.plan)
    if context.sleep_ms > 0, do: Process.sleep(context.sleep_ms)
    result
  end

  defp apply_entry(%{action: :skip} = entry, _context),
    do: %{base_result(entry) | status: :skipped, reason: to_string(entry.skip_reason)}

  defp apply_entry(entry, context), do: stamp_result(base_result(entry), entry, context.plan)

  @spec copy_assistant(entry(), plan()) :: map()
  defp copy_assistant(entry, plan) do
    result = base_result(entry)

    case Assistants.copy_live_version(entry.assistant_id, %{
           model: entry.to_model,
           description: description(entry, plan)
         }) do
      {:ok, copy} ->
        %{
          result
          | to_version_id: copy.to.id,
            to_version: AssistantConfigVersion.version_label(copy.to),
            created_version_id: copy.to.id,
            pii_added: copy.pii_added,
            dropped_settings: copy.dropped_settings
        }
        |> stamp_result(entry, plan)
        |> Map.put(:status, :migrated)

      {:skip, reason} ->
        %{result | status: :skipped, reason: to_string(reason)}

      {:error, %{reason: reason, failed_version_id: failed_version_id}} ->
        %{result | status: :failed, reason: reason, created_version_id: failed_version_id}
    end
  end

  @spec description(entry(), plan()) :: String.t()
  defp description(%{action: :migrate}, plan),
    do: "Model change: #{plan.source} -> #{plan.target}"

  defp description(_entry, _plan), do: "Enable PII guardrail"

  @spec stamp_result(map(), entry(), plan()) :: map()
  defp stamp_result(result, entry, plan) do
    ids = VersionDeprecation.deprecate_model(entry.assistant_id, plan.source, plan.reason)
    status = if ids == [], do: :unchanged, else: :stamped
    %{result | stamped_version_ids: ids, status: status}
  end

  @spec count_records() :: map()
  defp count_records do
    %{
      assistants: Repo.aggregate(Assistant, :count),
      versions: Repo.aggregate(AssistantConfigVersion, :count),
      live_pointers:
        Assistant
        |> where([a], not is_nil(a.active_config_version_id))
        |> Repo.aggregate(:count)
    }
  end

  @spec reconcile(map(), map(), [map()], String.t()) :: :ok | {:error, map()}
  defp reconcile(before_counts, after_counts, results, source) do
    created = Enum.count(results, & &1.created_version_id)

    expected = %{
      assistants: before_counts.assistants,
      versions: before_counts.versions + created,
      live_pointers: before_counts.live_pointers,
      migrated_still_on_source: 0
    }

    actual = Map.put(after_counts, :migrated_still_on_source, still_on_source(results, source))

    case Enum.reject(expected, fn {key, value} -> Map.fetch!(actual, key) == value end) do
      [] ->
        :ok

      failed ->
        {:error,
         Map.new(failed, fn {key, value} -> {key, %{expected: value, actual: actual[key]}} end)}
    end
  end

  @spec still_on_source([map()], String.t()) :: non_neg_integer()
  defp still_on_source(results, source) do
    ids =
      for %{status: :migrated, from_model: ^source} = result <- results, do: result.assistant_id

    Assistant
    |> join(:inner, [a], v in AssistantConfigVersion, on: v.id == a.active_config_version_id)
    |> where([a, v], a.id in ^ids and v.model == ^source)
    |> Repo.aggregate(:count)
  end

  @spec undo_results([map()]) :: [map()]
  defp undo_results(results) do
    Enum.map(results, fn result ->
      if result.status in [:migrated, :stamped] do
        if result.to_version_id,
          do:
            Assistants.repoint_live_version(
              result.assistant_id,
              result.to_version_id,
              result.from_version_id
            )

        VersionDeprecation.clear_ids(result.stamped_version_ids)
        %{result | status: :reconcile_rolled_back}
      else
        result
      end
    end)
  end

  @spec write_rows(map(), [map()], map()) :: :ok
  defp write_rows(_org, _results, %{sheet_url: nil}), do: :ok

  defp write_rows(org, results, context) do
    rows =
      for result <- results, result.status != :unchanged do
        sheet_row(result, org, context)
      end

    _ = AssistantMigrationSheet.append(context.sheet_org_id, context.sheet_url, rows)
    :ok
  end

  @spec sheet_row(map(), map(), map()) :: map()
  defp sheet_row(result, org, context) do
    %{
      "run_at" => context.run_at,
      "dry_run" => context.dry_run,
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
      "deprecation_reason" => context.plan.reason,
      "status" => result.status,
      "reason" => result.reason
    }
  end

  # A bare "1.0" would be reformatted to "1" by the sheet's number parsing.
  @spec version_text(String.t() | nil) :: String.t() | nil
  defp version_text(nil), do: nil
  defp version_text(label), do: "v" <> label

  @spec run_totals([map()]) :: map()
  defp run_totals(orgs) do
    results = Enum.flat_map(orgs, & &1.results)

    results
    |> Enum.frequencies_by(& &1.status)
    |> Map.put(:orgs_rolled_back, Enum.count(orgs, &(&1.status == :rolled_back)))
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
    with {assistant_id, ""} <- Integer.parse(row["assistant_id"]),
         reason when reason != "" <- row["deprecation_reason"] do
      outcome = restore_assistant(row, assistant_id, reason)
      rollback_result(org_id, row, outcome)
    else
      _ -> rollback_result(org_id, row, :skipped_invalid_row)
    end
  end

  @spec restore_assistant(map(), non_neg_integer(), String.t()) :: atom()
  defp restore_assistant(%{"status" => "stamped"}, assistant_id, reason) do
    VersionDeprecation.clear_reason(assistant_id, reason)
    :stamps_cleared
  end

  defp restore_assistant(row, assistant_id, reason) do
    with {from_id, ""} <- Integer.parse(row["from_version_id"]),
         {to_id, ""} <- Integer.parse(row["to_version_id"]) do
      case Assistants.repoint_live_version(assistant_id, to_id, from_id) do
        {:ok, _assistant} ->
          VersionDeprecation.clear_reason(assistant_id, reason)
          :rolled_back

        {:error, :live_version_changed} ->
          :skipped_live_version_changed

        {:error, _reason} ->
          :failed
      end
    else
      _ -> :skipped_invalid_row
    end
  end

  @spec rollback_result(non_neg_integer() | nil, map(), atom()) :: map()
  defp rollback_result(org_id, row, outcome),
    do: %{org_id: org_id, assistant_id: row["assistant_id"], outcome: outcome}

  @spec verify_organization(Organization.t()) :: [map()]
  defp verify_organization(org) do
    with_organization(org.id, fn ->
      Assistant
      |> join(:inner, [a], v in AssistantConfigVersion, on: v.id == a.active_config_version_id)
      |> select([a, v], %{
        org_id: a.organization_id,
        assistant_id: a.id,
        assistant: a.name,
        version_id: v.id,
        model: v.model,
        input_guardrails: v.input_guardrails
      })
      |> order_by([a], a.id)
      |> Repo.all()
      |> Enum.map(&verify_problems/1)
      |> Enum.reject(&(&1.problems == []))
    end)
  end

  @spec verify_problems(map()) :: map()
  defp verify_problems(live) do
    gpt4? = String.starts_with?(live.model, @gpt4_prefix)
    pii? = Enum.any?(live.input_guardrails, &(&1["type"] == "pii_remover"))

    problems =
      Enum.filter([gpt4? && :gpt4_family_model, not pii? && :pii_guardrail_missing], & &1)

    live |> Map.delete(:input_guardrails) |> Map.put(:problems, problems)
  end
end
