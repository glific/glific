defmodule Glific.Scripts.MigrateAssistantModelTest do
  use Glific.DataCase

  import ExUnit.CaptureLog
  import Glific.AssistantModelHelpers
  import Mock

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Fixtures
  alias Glific.Partners
  alias Glific.Repo
  alias Glific.Scripts.AssistantMigrationSheet
  alias Glific.Scripts.MigrateAssistantModel, as: M

  @sheet_url "https://docs.google.com/spreadsheets/d/1IeKH9O7rVyKmup3MHm98yh8MFp7VsRpx3r_SEjXNCk0/edit?gid=0#gid=0"
  @reason "gpt-4o shutdown 2027-01-14"

  setup_with_mocks([
    {Goth.Token, [],
     [
       fetch: fn _url ->
         {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
       end
     ]}
  ]) do
    :ok
  end

  setup %{organization_id: organization_id} do
    Fixtures.kaapi_credential_fixture(%{organization_id: organization_id})

    {:ok, _credential} =
      Partners.create_credential(%{
        shortcode: "google_sheets",
        secrets: %{
          "service_account" =>
            Jason.encode!(%{
              project_id: "DEFAULT PROJECT ID",
              private_key_id: "DEFAULT API KEY",
              client_email: "DEFAULT CLIENT EMAIL",
              private_key: "DEFAULT PRIVATE KEY"
            })
        },
        is_active: true,
        organization_id: organization_id
      })

    mock_apis()
    :ok
  end

  defp assistant(organization_id, attrs \\ %{}),
    do: Fixtures.model_assistant_fixture(Map.put(attrs, :organization_id, organization_id))

  defp reload(assistant), do: Repo.get!(Assistant, assistant.id)

  defp version(id), do: Repo.get!(AssistantConfigVersion, id)

  defp draft(assistant, attrs \\ %{}) do
    Fixtures.assistant_config_version_fixture(
      Map.merge(
        %{
          assistant_id: assistant.id,
          organization_id: assistant.organization_id,
          model: "gpt-4o"
        },
        attrs
      )
    )
  end

  defp versions_of(assistant) do
    import Ecto.Query
    Repo.all(from(v in AssistantConfigVersion, where: v.assistant_id == ^assistant.id))
  end

  defp plan!(organization_id) do
    {:ok, plan} =
      M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [organization_id])

    plan
  end

  defp apply_opts(extra \\ []),
    do: Keyword.merge([sheet_url: @sheet_url, sheet_org_id: 1], extra)

  defp sheet_rows_as_maps(rows) do
    [header | data] = rows
    Enum.map(data, &(header |> Enum.zip(&1) |> Map.new()))
  end

  describe "plan/3 and summary/1" do
    test "refuses a run without a reason, organizations or a different target" do
      assert {:error, "reason is required"} = M.plan("gpt-4o", "gpt-6-luna", org_ids: [1])

      assert {:error, "reason is required"} =
               M.plan("gpt-4o", "gpt-6-luna", reason: " ", org_ids: [1])

      assert {:error, "org_ids is required" <> _} = M.plan("gpt-4o", "gpt-6-luna", reason: "r")

      assert {:error, "source and target" <> _} =
               M.plan("gpt-4o", "gpt-4o", reason: "r", org_ids: [1])

      assert {:error, "unknown organization ids: 0"} =
               M.plan("gpt-4o", "gpt-6-luna", reason: "r", org_ids: [0])
    end

    test "classifies every assistant and writes nothing", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      draft(migrate)
      add_pii = assistant(organization_id, %{model: "gpt-4.1"})

      current =
        assistant(organization_id, %{
          model: "gpt-6-luna",
          settings: %{"effort" => "low"},
          input_guardrails: [%{"type" => "pii_remover"}]
        })

      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      draft(no_live)

      in_progress = assistant(organization_id)
      draft(in_progress, %{status: :in_progress})
      no_uuid = assistant(organization_id, %{kaapi_uuid: nil})
      kb_pending = assistant(organization_id, %{knowledge_base_status: :in_progress})

      assert {:ok, plan} =
               M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [organization_id])

      actions = Map.new(hd(plan.orgs).entries, &{&1.assistant_id, {&1.action, &1.skip_reason}})
      assert actions[migrate.id] == {:migrate, nil}
      assert actions[add_pii.id] == {:add_pii, nil}
      assert actions[current.id] == {:current, nil}
      assert actions[no_live.id] == {:stamp_only, nil}
      assert actions[in_progress.id] == {:skip, :version_in_progress}
      assert actions[no_uuid.id] == {:skip, :kaapi_uuid_missing}
      assert actions[kb_pending.id] == {:skip, :knowledge_base_not_ready}

      summary = M.summary(plan)

      assert %{
               orgs: 1,
               assistants: 7,
               migrate: 1,
               add_pii: 1,
               current: 1,
               stamp_only: 1,
               skipped: 3,
               versions_to_stamp: 3
             } = summary.totals

      assert [%{reason: reason} | _] = hd(summary.orgs).skipped
      assert is_atom(reason)
      assert length(versions_of(migrate)) == 2
      refute_received {:kaapi_body, _}
      assert appended_sheet_rows() == []
    end
  end

  describe "apply/2" do
    test "migrates, deprecates every source version and records the run",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id, %{settings: %{"temperature" => 0.5}})
      source_draft = draft(migrate)
      other = draft(migrate, %{model: "gpt-4.1"})
      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      no_live_draft = draft(no_live)
      from_id = migrate.active_config_version_id

      assert {:ok, report} = M.apply(plan!(organization_id), apply_opts(sleep_ms: 1))
      assert %{migrated: 1, stamped: 1, orgs_rolled_back: 0} = report.totals

      live = version(reload(migrate).active_config_version_id)
      assert live.id != from_id
      assert live.model == "gpt-6-luna"
      assert live.settings == %{"effort" => "low"}
      assert live.input_guardrails == [%{"type" => "pii_remover"}]
      assert is_nil(live.deprecated_at)

      for id <- [from_id, source_draft.id, no_live_draft.id] do
        assert %{deprecation_reason: @reason, deprecated_at: %DateTime{}} = version(id)
      end

      assert %{deprecated_at: nil} = version(other.id)
      assert is_nil(reload(no_live).active_config_version_id)

      [header | _] = rows = appended_sheet_rows()
      assert header == AssistantMigrationSheet.columns()
      by_assistant = Map.new(sheet_rows_as_maps(rows), &{&1["assistant_id"], &1})

      assert %{
               "dry_run" => "false",
               "status" => "migrated",
               "from_version_id" => from,
               "to_version_id" => to,
               "from_model" => "gpt-4o",
               "to_model" => "gpt-6-luna",
               "pii_added" => "true",
               "dropped_settings" => "temperature",
               "deprecation_reason" => @reason
             } = by_assistant[to_string(migrate.id)]

      assert {from, to} == {to_string(from_id), to_string(live.id)}
      assert by_assistant[to_string(no_live.id)]["status"] == "stamped"
    end

    test "a dry run changes nothing but records the plan", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      draft(migrate)
      plan = plan!(organization_id)
      from_id = migrate.active_config_version_id

      assert {:ok, %{dry_run: true, totals: %{planned: 1}}} =
               M.apply(plan, apply_opts(dry_run: true))

      assert reload(migrate).active_config_version_id == from_id
      assert length(versions_of(migrate)) == 2
      assert Enum.all?(versions_of(migrate), &is_nil(&1.deprecated_at))
      refute_received {:kaapi_body, _}

      assert [%{"dry_run" => "true", "status" => "planned"}] =
               sheet_rows_as_maps(appended_sheet_rows())

      assert {:ok, %{dry_run: true}} = M.apply(plan, dry_run: true)
    end

    test "a dry run previews pii, dropped settings and the action per assistant",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id, %{settings: %{"temperature" => 0.5}})
      add_pii = assistant(organization_id, %{model: "gpt-4.1"})

      current =
        assistant(organization_id, %{
          model: "gpt-6-luna",
          input_guardrails: [%{"type" => "pii_remover"}]
        })

      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      draft(no_live)
      no_uuid = assistant(organization_id, %{kaapi_uuid: nil})

      assert {:ok, _} = M.apply(plan!(organization_id), apply_opts(dry_run: true))

      rows = Map.new(sheet_rows_as_maps(appended_sheet_rows()), &{&1["assistant_id"], &1})

      assert %{"pii_added" => "true", "dropped_settings" => "temperature", "reason" => "migrate"} =
               rows[to_string(migrate.id)]

      assert %{"pii_added" => "true", "dropped_settings" => "", "reason" => "add_pii"} =
               rows[to_string(add_pii.id)]

      assert %{"pii_added" => "false", "reason" => "current"} = rows[to_string(current.id)]
      assert %{"pii_added" => "false", "reason" => "stamp_only"} = rows[to_string(no_live.id)]

      assert %{"pii_added" => "false", "reason" => "kaapi_uuid_missing"} =
               rows[to_string(no_uuid.id)]
    end

    test "needs a sheet unless it is a dry run", %{organization_id: organization_id} do
      assert {:error, "sheet_url and sheet_org_id are required"} =
               M.apply(plan!(organization_id), [])
    end

    test "refuses a plan whose live state has drifted", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      plan = plan!(organization_id)

      other = draft(migrate)

      {:ok, _} =
        Assistants.repoint_live_version(migrate.id, migrate.active_config_version_id, other.id)

      assert {:error, {:plan_drifted, [^organization_id]}} = M.apply(plan, apply_opts())
      assert reload(migrate).active_config_version_id == other.id
      assert appended_sheet_rows() == []
    end

    test "an assistant Kaapi rejects stays on its live version without blocking the others",
         %{organization_id: organization_id} do
      failing = assistant(organization_id, %{kaapi_uuid: "uuid-failing"})
      healthy = assistant(organization_id)
      failing_from = failing.active_config_version_id
      mock_apis(failing_uuids: ["uuid-failing"])

      assert {:ok, %{totals: %{migrated: 1, failed: 1}}} =
               M.apply(plan!(organization_id), apply_opts())

      assert reload(failing).active_config_version_id == failing_from
      assert %{deprecated_at: nil} = version(failing_from)
      assert [%{status: :failed}] = Enum.filter(versions_of(failing), &(&1.id != failing_from))
      assert version(reload(healthy).active_config_version_id).model == "gpt-6-luna"

      rows = sheet_rows_as_maps(appended_sheet_rows())
      failed = Enum.find(rows, &(&1["assistant_id"] == to_string(failing.id)))
      assert failed["status"] == "failed"
      assert failed["reason"] =~ "rejected"
    end

    test "a sheet write failure is logged and the run continues", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      mock_apis(sheet_write_status: 403)
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          assert {:ok, %{totals: %{migrated: 1}}} = M.apply(plan!(organization_id), apply_opts())
        end)

      assert log =~ "Assistant migration sheet write failed"
      assert version(reload(migrate).active_config_version_id).model == "gpt-6-luna"
    end

    test "rolls an organization back when the counts do not reconcile",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      source_draft = draft(migrate)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      with_mock Assistants, [:passthrough],
        copy_live_version: fn assistant_id, params ->
          result = passthrough([assistant_id, params])
          draft(migrate)
          result
        end do
        assert {:ok, %{orgs: [org], totals: %{orgs_rolled_back: 1}}} = M.apply(plan, apply_opts())
        assert org.status == :rolled_back
        assert %{versions: %{expected: 3, actual: 4}} = org.mismatch
      end

      assert reload(migrate).active_config_version_id == from_id
      assert %{deprecated_at: nil} = version(from_id)
      assert %{deprecated_at: nil} = version(source_draft.id)

      assert ["reconcile_rolled_back"] =
               appended_sheet_rows() |> sheet_rows_as_maps() |> Enum.map(& &1["status"])
    end

    test "re-running a finished run is a no-op", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      draft(migrate)
      {:ok, _report} = M.apply(plan!(organization_id), apply_opts())
      appended_sheet_rows()
      live_id = reload(migrate).active_config_version_id
      version_count = length(versions_of(migrate))

      plan = plan!(organization_id)

      assert %{totals: %{migrate: 0, add_pii: 0, versions_to_stamp: 0, current: 1}} =
               M.summary(plan)

      assert {:ok, %{totals: totals}} = M.apply(plan, apply_opts())
      assert totals == %{unchanged: 1, orgs_rolled_back: 0}

      assert reload(migrate).active_config_version_id == live_id
      assert length(versions_of(migrate)) == version_count
      assert appended_sheet_rows() == []
    end

    test "stamps only versions that are not yet deprecated", %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      earlier =
        draft(migrate, %{deprecated_at: DateTime.utc_now(), deprecation_reason: "earlier"})

      assert {:ok, _report} = M.apply(plan!(organization_id), apply_opts())
      assert %{deprecation_reason: "earlier"} = version(earlier.id)
    end
  end

  describe "rollback/2" do
    defp run_and_capture_sheet(organization_id) do
      {:ok, _report} = M.apply(plan!(organization_id), apply_opts())
      appended_sheet_rows()
    end

    test "restores the live version and clears only this run's stamps",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      source_draft = draft(migrate)

      other_stamp =
        draft(migrate, %{deprecated_at: DateTime.utc_now(), deprecation_reason: "earlier"})

      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      no_live_draft = draft(no_live)
      from_id = migrate.active_config_version_id
      rows = run_and_capture_sheet(organization_id)
      mock_apis(sheet_values: rows)

      assert {:ok, results} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      assert Enum.sort(Enum.map(results, & &1.outcome)) == [:rolled_back, :stamps_cleared]
      assert reload(migrate).active_config_version_id == from_id
      assert %{deprecated_at: nil, deprecation_reason: nil} = version(from_id)
      assert %{deprecated_at: nil} = version(source_draft.id)
      assert %{deprecated_at: nil} = version(no_live_draft.id)
      assert %{deprecation_reason: "earlier"} = version(other_stamp.id)
    end

    test "skips an assistant whose live version changed since the run",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      rows = run_and_capture_sheet(organization_id)
      migrated_id = reload(migrate).active_config_version_id
      newer = draft(migrate, %{model: "gpt-6-luna"})
      {:ok, _} = Assistants.repoint_live_version(migrate.id, migrated_id, newer.id)
      mock_apis(sheet_values: rows)

      assert {:ok, [%{outcome: :skipped_live_version_changed}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      assert reload(migrate).active_config_version_id == newer.id
      assert %{deprecation_reason: @reason} = version(from_id)
    end

    test "ignores dry-run rows and rows outside the selected organizations and assistants",
         %{organization_id: organization_id} do
      first = assistant(organization_id)
      second = assistant(organization_id)
      {:ok, _} = M.apply(plan!(organization_id), apply_opts(dry_run: true))
      dry_rows = appended_sheet_rows()
      mock_apis(sheet_values: dry_rows)

      assert {:ok, []} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      mock_apis()
      rows = run_and_capture_sheet(organization_id)
      migrated = reload(first).active_config_version_id
      second_migrated = reload(second).active_config_version_id
      mock_apis(sheet_values: rows)

      assert {:ok, []} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id + 1])

      assert {:ok, [%{outcome: :rolled_back}]} =
               M.rollback(@sheet_url,
                 sheet_org_id: 1,
                 org_ids: [organization_id],
                 assistant_ids: [first.id]
               )

      assert reload(first).active_config_version_id == first.active_config_version_id
      assert reload(first).active_config_version_id != migrated
      assert reload(second).active_config_version_id == second_migrated
    end

    test "requires the sheet organization and organizations" do
      assert {:error, "sheet_org_id is required"} = M.rollback(@sheet_url, org_ids: [1])
      assert {:error, "org_ids is required"} = M.rollback(@sheet_url, sheet_org_id: 1)
    end
  end

  describe "verify/1" do
    test "reports live versions on a GPT-4 model or without the PII guardrail, then comes clean",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      assert {:ok, [%{assistant_id: assistant_id, problems: problems}]} =
               M.verify([organization_id])

      assert assistant_id == migrate.id
      assert problems == [:gpt4_family_model, :pii_guardrail_missing]

      {:ok, _report} = M.apply(plan!(organization_id), apply_opts())
      assert {:ok, []} = M.verify([organization_id])
      assert {:ok, []} = M.verify()
    end
  end
end
