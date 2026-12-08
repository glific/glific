defmodule Glific.Scripts.MigrateAssistantModelTest do
  use Glific.DataCase

  import ExUnit.CaptureLog
  import Glific.AssistantModelHelpers
  import Mock

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.VersionDeprecation
  alias Glific.Fixtures
  alias Glific.Partners
  alias Glific.Repo
  alias Glific.Scripts.AssistantMigrationSheet
  alias Glific.Scripts.MigrateAssistantModel, as: M
  alias Glific.Sheets.GoogleSheets
  alias Glific.ThirdParty.Kaapi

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
          model: "gpt-4o",
          kaapi_version_number: 9
        },
        attrs
      )
    )
  end

  defp versions_of(assistant) do
    import Ecto.Query
    Repo.all(from(v in AssistantConfigVersion, where: v.assistant_id == ^assistant.id))
  end

  defp plan!(organization_id, reason \\ @reason) do
    {:ok, plan} =
      M.plan("gpt-4o", "gpt-6-luna", reason: reason, org_ids: [organization_id])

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
      assert %{migrated: 1, stamped: 1, orgs_stopped: 0, sheet_write_errors: 0} = report.totals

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

    test "a failed sheet write stops further changes and rollback uses the report", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id)
      second = assistant(organization_id)
      first_from = first.active_config_version_id
      mock_apis(sheet_values: [AssistantMigrationSheet.columns()], sheet_write_status: 403)
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          assert {:ok, %{orgs: [org], totals: totals} = report} =
                   M.apply(plan!(organization_id), apply_opts())

          assert org.status == :stopped
          assert %{migrated: 1, skipped: 1, sheet_write_errors: 2} = totals
          send(self(), {:report, report})
        end)

      assert log =~ "Assistant migration sheet write failed"
      assert_received {:report, report}
      assert version(reload(first).active_config_version_id).model == "gpt-6-luna"
      assert reload(second).active_config_version_id == second.active_config_version_id

      assert [%{reason: "sheet_unavailable"}] =
               Enum.filter(hd(report.orgs).results, &(&1.assistant_id == second.id))

      assert {:ok, [%{outcome: :rolled_back}]} = M.rollback(report, org_ids: [organization_id])
      assert reload(first).active_config_version_id == first_from
      assert {:error, "org_ids is required"} = M.rollback(report, [])
    end

    test "rejects invalid sheet options before any change, except a dry run with none",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      for opts <- [
            [sheet_url: 123, sheet_org_id: 1],
            [sheet_url: @sheet_url, sheet_org_id: "1"],
            [sheet_url: " ", sheet_org_id: 1],
            [sheet_url: @sheet_url],
            [dry_run: true, sheet_url: 123, sheet_org_id: 1],
            [dry_run: true, sheet_org_id: 1]
          ] do
        assert {:error, "sheet_url and sheet_org_id are required"} = M.apply(plan, opts)
      end

      assert {:ok, %{dry_run: true}} = M.apply(plan, dry_run: true)
      assert reload(migrate).active_config_version_id == from_id
    end

    test "refuses to run when the existing header cannot be rewritten", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      mock_apis(sheet_values: [AssistantMigrationSheet.columns()], sheet_update_status: 403)

      assert {:error, {:sheet_unusable, _}} = M.apply(plan!(organization_id), apply_opts())
      assert reload(migrate).active_config_version_id == migrate.active_config_version_id
    end

    test "keeps the target organization when the sheet organization differs", %{
      organization_id: organization_id
    } do
      other_org = Fixtures.organization_fixture()
      Fixtures.kaapi_credential_fixture(%{organization_id: other_org.id})
      first = assistant(other_org.id)
      second = assistant(other_org.id)
      {:ok, plan} = M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [other_org.id])

      with_mock AssistantMigrationSheet, [:passthrough],
        append: fn sheet_org_id, url, tab, rows ->
          Repo.put_process_state(sheet_org_id)
          passthrough([sheet_org_id, url, tab, rows])
        end do
        assert {:ok, %{totals: %{migrated: 2}}} =
                 M.apply(plan, apply_opts(sheet_org_id: organization_id))
      end

      for migrated <- [first, second],
          do: assert(version(reload(migrated).active_config_version_id).model == "gpt-6-luna")
    end

    test "a one-line, bounded reason reaches the sheet", %{organization_id: organization_id} do
      assistant(organization_id)
      mock_apis(post_status: 500)

      assert {:ok, _} = M.apply(plan!(organization_id), apply_opts())

      assert [%{"reason" => reason}] = appended_sheet_rows() |> sheet_rows_as_maps()
      refute reason =~ "\n"
      assert String.length(reason) <= 300
    end

    test "a live change during the Kaapi call is skipped, not failed", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      moved = draft(migrate)

      with_mock Kaapi, [:passthrough],
        create_config_version: fn _, _, _ ->
          Repo.update_all(from(a in Assistant, where: a.id == ^migrate.id),
            set: [active_config_version_id: moved.id]
          )

          {:ok, %{data: %{id: "x", version: 5}}}
        end do
        assert {:ok, %{orgs: [%{results: [result]}]}} =
                 M.apply(plan!(organization_id), apply_opts())

        assert %{
                 status: :skipped,
                 failed_version_id: nil,
                 reason: "live_version_changed (copy " <> _
               } =
                 result
      end
    end

    test "refuses to run when the sheet header cannot be verified or written", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id

      mock_apis(sheet_values: [["wrong", "header"]])

      assert {:error, {:sheet_unusable, "The sheet's header row does not match" <> _}} =
               M.apply(plan!(organization_id), apply_opts())

      mock_apis(sheet_write_status: 403)
      assert {:error, {:sheet_unusable, _}} = M.apply(plan!(organization_id), apply_opts())

      assert reload(migrate).active_config_version_id == from_id
      assert length(versions_of(migrate)) == 1
    end

    test "writes to the tab named by the gid, wherever it sits and whatever it is called",
         %{organization_id: organization_id} do
      assistant(organization_id)

      tabs = [
        %{sheetId: 0, title: "Hidden first", index: 1},
        %{sheetId: 456, title: "Bob's run", index: 0}
      ]

      url = "https://docs.google.com/spreadsheets/d/abc/edit?gid=456#gid=456"
      mock_apis(sheets: tabs)

      assert {:ok, _} = M.apply(plan!(organization_id), apply_opts(sheet_url: url))
      assert_received {:sheet_range, "'Bob''s run'!1:1"}
      assert_received {:sheet_range, "'Bob''s run'!A1"}
      assert_received {:sheet_range, "'Bob''s run'!A1"}

      mock_apis(sheets: tabs, sheet_values: [AssistantMigrationSheet.columns()])
      assert {:ok, []} = M.rollback(url, sheet_org_id: 1, org_ids: [organization_id])
      assert_received {:sheet_range, "'Bob''s run'!A:ZZ"}

      mock_apis(sheets: tabs)
      assert {:ok, _} = M.apply(plan!(organization_id, "next run"), apply_opts(dry_run: true))
      assert_received {:sheet_range, "'Hidden first'!1:1"}
    end

    test "uses gid 0 when the url names none, even if that tab is not first",
         %{organization_id: organization_id} do
      assistant(organization_id)

      mock_apis(
        sheets: [
          %{sheetId: 9, title: "Other", index: 0},
          %{sheetId: 0, title: "My Tab", index: 1}
        ]
      )

      assert {:ok, _} =
               M.apply(
                 plan!(organization_id),
                 apply_opts(sheet_url: "https://docs.google.com/spreadsheets/d/abc/edit")
               )

      assert_received {:sheet_range, "'My Tab'!A1"}
    end

    test "refuses to run when the header cannot be read", %{organization_id: organization_id} do
      assistant(organization_id)

      with_mock GoogleSheets, [:passthrough], get_headers: fn _, _, _ -> {:error, "boom"} end do
        assert {:error, {:sheet_unusable, "boom"}} = M.apply(plan!(organization_id), apply_opts())
      end
    end

    test "refuses a gid the spreadsheet does not have, for apply and rollback",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      url = "https://docs.google.com/spreadsheets/d/abc/edit?gid=123#gid=123"

      assert {:error, {:sheet_unusable, "Sheet with gid 123 not found"}} =
               M.apply(plan!(organization_id), apply_opts(sheet_url: url))

      assert {:error, "Sheet with gid 123 not found"} =
               M.rollback(url, sheet_org_id: 1, org_ids: [organization_id])

      assert length(versions_of(migrate)) == 1
    end

    test "writes values exactly as sent, as raw input", %{organization_id: organization_id} do
      names = ["=SUM(1)", "+1", "-1", "@now"]

      for name <- names do
        assistant = assistant(organization_id)
        Repo.update_all(from(a in Assistant, where: a.id == ^assistant.id), set: [name: name])
      end

      assert {:ok, _} = M.apply(plan!(organization_id), apply_opts(dry_run: true))

      assert_received {:sheet_value_input_option, "USER_ENTERED"}
      assert_received {:sheet_value_input_option, "RAW"}

      written =
        appended_sheet_rows()
        |> sheet_rows_as_maps()
        |> Enum.map(& &1["assistant"])
        |> Enum.sort()

      assert written == Enum.sort(names)
    end

    test "writes each assistant's row before the next one runs", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id)
      second = assistant(organization_id)
      plan = plan!(organization_id)

      with_mock Assistants, [:passthrough],
        copy_live_version: fn assistant_id, params ->
          if assistant_id == second.id,
            do: exit(:crash),
            else: passthrough([assistant_id, params])
        end do
        assert catch_exit(M.apply(plan, apply_opts())) == :crash
      end

      rows = sheet_rows_as_maps(appended_sheet_rows())
      assert [%{"assistant_id" => id, "status" => "migrated"}] = rows
      assert id == to_string(first.id)
    end

    test "a failure for one assistant is logged and the run continues", %{
      organization_id: organization_id
    } do
      raising = assistant(organization_id)
      skipped = assistant(organization_id)
      healthy = assistant(organization_id)
      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      no_live_draft = draft(no_live)
      plan = plan!(organization_id)

      with_mocks [
        {Assistants, [:passthrough],
         copy_live_version: fn assistant_id, params ->
           cond do
             assistant_id == raising.id -> raise "boom"
             assistant_id == skipped.id -> {:skip, :live_version_changed}
             true -> passthrough([assistant_id, params])
           end
         end},
        {VersionDeprecation, [:passthrough],
         deprecate_model: fn assistant_id, source, reason ->
           if assistant_id == no_live.id,
             do: raise("stamp boom"),
             else: passthrough([assistant_id, source, reason])
         end}
      ] do
        assert {:ok, %{orgs: [%{results: results}], totals: totals}} =
                 M.apply(plan, apply_opts())

        by_id = Map.new(results, &{&1.assistant_id, &1})
        assert %{status: :failed, reason: "boom"} = by_id[raising.id]
        assert %{status: :skipped, reason: "live_version_changed"} = by_id[skipped.id]
        assert %{status: :migrated} = by_id[healthy.id]
        assert %{status: :failed, reason: "stamp boom"} = by_id[no_live.id]
        assert %{failed: 2, skipped: 1, migrated: 1} = totals
      end

      assert %{deprecated_at: nil} = version(no_live_draft.id)
      assert version(reload(healthy).active_config_version_id).model == "gpt-6-luna"
    end

    test "marks the copy failed and keeps live when Kaapi raises",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      with_mock Kaapi, [:passthrough],
        create_config_version: fn _, _, _ -> raise "kaapi boom" end do
        assert {:ok, %{totals: %{failed: 1}}} = M.apply(plan, apply_opts())
      end

      assert reload(migrate).active_config_version_id == from_id
      assert [%{status: :failed}] = Enum.filter(versions_of(migrate), &(&1.id != from_id))

      assert [%{"status" => "failed", "failed_version_id" => failed_id}] =
               appended_sheet_rows() |> sheet_rows_as_maps()

      assert failed_id != ""
    end

    test "stops an organization after consecutive failures and skips the rest", %{
      organization_id: organization_id
    } do
      uuids = for n <- 1..4, do: "uuid-down-#{n}"
      for uuid <- uuids, do: assistant(organization_id, %{kaapi_uuid: uuid})
      mock_apis(failing_uuids: uuids)

      assert {:ok, %{orgs: [org], totals: totals}} =
               M.apply(plan!(organization_id), apply_opts(max_consecutive_failures: 2))

      assert org.status == :stopped
      assert %{failed: 2, skipped: 2, orgs_stopped: 1} = totals
      assert Enum.count(org.results, &(&1.reason == "kaapi_unavailable")) == 2
    end

    test "undoes only the assistant whose live pointer is not on the new version", %{
      organization_id: organization_id
    } do
      moved = assistant(organization_id)
      kept = assistant(organization_id)
      moved_from = moved.active_config_version_id
      plan = plan!(organization_id)

      with_mock Assistants, [:passthrough],
        copy_live_version: fn assistant_id, params ->
          result = passthrough([assistant_id, params])

          with true <- assistant_id == moved.id,
               {:ok, %{to: to}} <- result do
            newer = draft(moved, %{model: "gpt-6-luna"})
            {:ok, _} = Assistants.repoint_live_version(moved.id, to.id, newer.id)
          end

          result
        end do
        assert {:ok, %{orgs: [%{results: results}]}} = M.apply(plan, apply_opts())
        by_id = Map.new(results, &{&1.assistant_id, &1})
        assert %{status: :reconcile_live_version_changed} = by_id[moved.id]
        assert %{status: :migrated} = by_id[kept.id]
      end

      assert version(reload(moved).active_config_version_id).model == "gpt-6-luna"
      assert %{deprecation_reason: @reason} = version(moved_from)
      assert version(reload(kept).active_config_version_id).model == "gpt-6-luna"
    end

    test "restores the old live version when the source versions were not stamped, and rollback skips it",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      with_mock VersionDeprecation, [:passthrough],
        deprecate_model: fn _, _, _ -> raise "x" end do
        assert {:ok, %{totals: %{reconcile_rolled_back: 1}}} = M.apply(plan, apply_opts())
      end

      assert reload(migrate).active_config_version_id == from_id

      [_header | _] = rows = appended_sheet_rows()

      assert Enum.map(sheet_rows_as_maps(rows), & &1["status"]) == [
               "migrated",
               "reconcile_rolled_back"
             ]

      mock_apis(sheet_values: rows)
      assert {:ok, []} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
    end

    test "reports a failed restore separately", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      plan = plan!(organization_id)

      with_mocks [
        {VersionDeprecation, [:passthrough], deprecate_model: fn _, _, _ -> [] end},
        {Assistants, [:passthrough],
         repoint_live_version_locked: fn _, _, _ -> {:error, "boom"} end}
      ] do
        assert {:ok, %{totals: %{reconcile_restore_failed: 1}}} = M.apply(plan, apply_opts())
      end

      assert version(reload(migrate).active_config_version_id).model == "gpt-6-luna"
    end

    test "undoes a stamp-only result whose stamps did not hold", %{
      organization_id: organization_id
    } do
      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      stamped = draft(no_live)
      plan = plan!(organization_id)

      with_mock VersionDeprecation, [:passthrough],
        deprecate_model: fn assistant_id, source, reason ->
          [id] = passthrough([assistant_id, source, reason])

          Repo.update_all(from(v in AssistantConfigVersion, where: v.id == ^id),
            set: [deprecated_at: nil]
          )

          [id]
        end do
        assert {:ok, %{totals: %{reconcile_rolled_back: 1}}} = M.apply(plan, apply_opts())
      end

      assert %{deprecated_at: nil, deprecation_reason: nil} = version(stamped.id)
    end

    test "re-running a finished run is a no-op", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      draft(migrate)
      {:ok, _report} = M.apply(plan!(organization_id), apply_opts())
      appended_sheet_rows()
      mock_apis(sheet_values: [AssistantMigrationSheet.columns()])
      live_id = reload(migrate).active_config_version_id
      version_count = length(versions_of(migrate))

      plan = plan!(organization_id, "second run")

      assert %{totals: %{migrate: 0, add_pii: 0, versions_to_stamp: 0, current: 1}} =
               M.summary(plan)

      assert {:ok, %{totals: totals}} = M.apply(plan, apply_opts())
      assert totals == %{unchanged: 1, orgs_stopped: 0, sheet_write_errors: 0}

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
    test "reports live versions on a deprecated model or without the PII guardrail, then comes clean",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      assert {:ok, [%{assistant_id: assistant_id, problems: problems}]} =
               M.verify([organization_id])

      assert assistant_id == migrate.id
      assert problems == [:deprecated_model, :pii_guardrail_missing]

      {:ok, _report} = M.apply(plan!(organization_id), apply_opts())
      assert {:ok, []} = M.verify([organization_id])
      assert {:ok, []} = M.verify()
    end
  end

  describe "plan/3 against Kaapi" do
    test "fails fast when the target model is not in Kaapi or the catalog cannot be read",
         %{organization_id: organization_id} do
      assert {:error, "target model gpt-9 is not available in Kaapi"} =
               M.plan("gpt-4o", "gpt-9", reason: @reason, org_ids: [organization_id])

      with_mock Kaapi, [:passthrough], list_models: fn _ -> {:error, "down"} end do
        assert {:error, "could not list Kaapi models: " <> _} =
                 M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [organization_id])
      end
    end

    test "reports why an assistant cannot be copied", %{organization_id: organization_id} do
      other_org = Fixtures.organization_fixture()
      no_kaapi = assistant(other_org.id)
      legacy = assistant(organization_id, %{knowledge_base_status: :completed})

      Repo.update_all(Glific.Assistants.KnowledgeBaseVersion, [set: [kaapi_job_id: nil]],
        skip_organization_id: true
      )

      migrate = assistant(organization_id)

      assert {:ok, plan} =
               M.plan("gpt-4o", "gpt-6-luna",
                 reason: @reason,
                 org_ids: [organization_id, other_org.id]
               )

      actions =
        plan.orgs
        |> Enum.flat_map(& &1.entries)
        |> Map.new(&{&1.assistant_id, {&1.action, &1.skip_reason}})

      assert actions[no_kaapi.id] == {:skip, :kaapi_not_active}
      assert actions[legacy.id] == {:skip, :legacy_knowledge_base}
      assert actions[migrate.id] == {:migrate, nil}
    end

    test "plans an organization without Kaapi as skipped instead of failing", %{} do
      other_org = Fixtures.organization_fixture()
      no_kaapi = assistant(other_org.id)

      assert {:ok, %{orgs: [%{entries: [entry]}]}} =
               M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [other_org.id])

      assert {entry.assistant_id, entry.skip_reason} == {no_kaapi.id, :kaapi_not_active}
    end

    test "names the reason a preview failed", %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      reasons =
        for error <- ["Kaapi is not active", "Kaapi has no config for model x", "timeout"] do
          with_mock Assistants, [:passthrough], preview_copy: fn _, _ -> {:error, error} end do
            {:ok, plan} =
              M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [organization_id])

            hd(plan.orgs).entries
            |> Enum.find(&(&1.assistant_id == migrate.id))
            |> Map.fetch!(:skip_reason)
          end
        end

      assert reasons == [:kaapi_not_active, :model_unavailable, :kaapi_unavailable]
    end

    test "restores the caller's organization and user, even when planning raises",
         %{organization_id: organization_id} do
      assistant(organization_id)
      org_id = Repo.get_organization_id()
      user = Repo.get_current_user()

      with_mock Assistants, [:passthrough], copy_eligibility: fn _, _ -> raise "boom" end do
        assert_raise RuntimeError, fn -> plan!(organization_id) end
      end

      assert {Repo.get_organization_id(), Repo.get_current_user()} == {org_id, user}

      Repo.clear_process_state()
      plan!(organization_id)
      assert Repo.get_current_user() == nil
    end
  end

  describe "rollback/2 stamp records" do
    defp sheet_with(rows), do: mock_apis(sheet_values: [AssistantMigrationSheet.columns() | rows])

    defp row_values(attrs) do
      defaults = %{
        "dry_run" => "false",
        "status" => "stamped",
        "stamped_version_ids" => "",
        "deprecation_reason" => @reason
      }

      Enum.map(
        AssistantMigrationSheet.columns(),
        &to_string(Map.get(Map.merge(defaults, attrs), &1, ""))
      )
    end

    test "clears only the versions this run stamped", %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      earlier =
        draft(migrate, %{deprecated_at: DateTime.utc_now(), deprecation_reason: "earlier run"})

      from_id = migrate.active_config_version_id
      rows = run_and_capture_sheet(organization_id)
      mock_apis(sheet_values: rows)

      assert {:ok, [%{outcome: :rolled_back}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      assert %{deprecated_at: nil} = version(from_id)
      assert %{deprecation_reason: "earlier run"} = version(earlier.id)
    end

    test "rejects rows without the stamp record and rows with unreadable ids",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      base = %{"org_id" => organization_id, "assistant_id" => migrate.id}

      columns = AssistantMigrationSheet.columns() -- ["stamped_version_ids", "failed_version_id"]

      old_row =
        Enum.map(
          columns,
          &to_string(
            Map.get(Map.merge(%{"dry_run" => "false", "status" => "stamped"}, base), &1, "")
          )
        )

      mock_apis(sheet_values: [columns, old_row])

      assert {:error, "The run sheet's header row does not match the run sheet columns"} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      sheet_with([row_values(Map.put(base, "stamped_version_ids", "x"))])

      assert {:ok, [%{outcome: :skipped_invalid_row}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      sheet_with([row_values(Map.merge(base, %{"status" => "migrated"}))])

      assert {:ok, [%{outcome: :skipped_invalid_row}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
    end

    test "ignores unreadable organization ids and rejects unreadable assistant ids",
         %{organization_id: organization_id} do
      sheet_with([
        row_values(%{"org_id" => "x", "assistant_id" => "1"}),
        row_values(%{"org_id" => organization_id, "assistant_id" => "x"})
      ])

      assert {:ok, [%{outcome: :skipped_invalid_row}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
    end

    test "skips rows of unknown organizations and reports a failed repoint",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id

      sheet_with([
        row_values(%{"org_id" => 0, "assistant_id" => migrate.id}),
        row_values(%{
          "org_id" => organization_id,
          "assistant_id" => migrate.id,
          "status" => "migrated",
          "from_version_id" => 999_999_999,
          "to_version_id" => from_id
        })
      ])

      assert {:ok, results} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: :all)

      assert results |> Enum.map(& &1.outcome) |> Enum.sort() ==
               [:failed, :skipped_unknown_organization]
    end
  end

  describe "small branches" do
    test "verify rejects bad organization ids and the sheet ignores empty appends" do
      assert {:error, "org_ids must be :all or a list of ids"} = M.verify(:bogus)
      assert :ok = AssistantMigrationSheet.append(1, @sheet_url, "Sheet1", [])
    end

    test "apply reports skipped assistants and names the PII-only copy",
         %{organization_id: organization_id} do
      skipped = assistant(organization_id, %{kaapi_uuid: nil})
      add_pii = assistant(organization_id, %{model: "gpt-4.1"})

      assert {:ok, %{orgs: [%{results: results}]}} = M.apply(plan!(organization_id), apply_opts())
      by_id = Map.new(results, &{&1.assistant_id, &1})
      assert %{status: :skipped, reason: "kaapi_uuid_missing"} = by_id[skipped.id]
      assert %{status: :migrated} = by_id[add_pii.id]

      assert %{description: "Model migration: enable PII guardrail"} =
               version(reload(add_pii).active_config_version_id)
    end
  end

  describe "fail_abandoned_copies/3" do
    test "lists stale unconfirmed migration copies and marks them failed on request",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      description = "Model migration: gpt-4o -> gpt-6-luna"

      stale_attrs = %{
        status: :in_progress,
        kaapi_version_number: nil,
        description: description,
        bump_type: :major
      }

      stale = draft(migrate, stale_attrs)
      recent = draft(migrate, stale_attrs)
      user_draft = draft(migrate, %{stale_attrs | bump_type: :minor})
      confirmed = draft(migrate, %{stale_attrs | status: :ready})
      old = ~U[2020-01-01 00:00:00Z]

      Repo.update_all(
        from(v in AssistantConfigVersion,
          where: v.id in ^[stale.id, user_draft.id, confirmed.id]
        ),
        set: [inserted_at: old]
      )

      assert {:ok, [%{version_id: stale_id, marked_failed: false}]} =
               M.fail_abandoned_copies([organization_id], 30)

      assert stale_id == stale.id
      assert %{status: :in_progress} = version(stale.id)

      assert {:ok, [%{marked_failed: true}]} =
               M.fail_abandoned_copies([organization_id], 30, dry_run: false)

      assert %{status: :failed, failure_reason: "Abandoned" <> _} = version(stale.id)
      assert %{status: :in_progress} = version(recent.id)
      assert %{status: :in_progress} = version(user_draft.id)

      assert {:error, "unknown organization ids: 0"} = M.fail_abandoned_copies([0], 30)
    end

    test "omits a copy that left the in-progress state before it was locked",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      stale =
        draft(migrate, %{
          status: :in_progress,
          kaapi_version_number: nil,
          bump_type: :major,
          description: "Model migration: gpt-4o -> gpt-6-luna"
        })

      Repo.update_all(from(v in AssistantConfigVersion, where: v.id == ^stale.id),
        set: [inserted_at: ~U[2020-01-01 00:00:00Z]]
      )

      with_mock Assistants, [:passthrough],
        fail_copy_unless_registering: fn _, _ -> :not_in_progress end do
        assert {:ok, []} = M.fail_abandoned_copies([organization_id], 30, dry_run: false)
      end
    end

    test "leaves a copy whose registration still holds its lock",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)

      busy =
        draft(migrate, %{
          status: :in_progress,
          kaapi_version_number: nil,
          bump_type: :major,
          description: "Model migration: gpt-4o -> gpt-6-luna"
        })

      Repo.update_all(from(v in AssistantConfigVersion, where: v.id == ^busy.id),
        set: [inserted_at: ~U[2020-01-01 00:00:00Z]]
      )

      config = Keyword.drop(Repo.config(), [:pool, :pool_size, :name])
      {:ok, other_session} = Postgrex.start_link(config)
      {class, id} = Assistants.copy_registration_lock_key(busy.id)
      Postgrex.query!(other_session, "SELECT pg_advisory_lock($1, $2)", [class, id])

      assert {:ok, [%{marked_failed: false, skipped: :active_registration}]} =
               M.fail_abandoned_copies([organization_id], 30, dry_run: false)

      assert %{status: :in_progress} = version(busy.id)

      Postgrex.query!(other_session, "SELECT pg_advisory_unlock($1, $2)", [class, id])

      assert {:ok, [%{marked_failed: true}]} =
               M.fail_abandoned_copies([organization_id], 30, dry_run: false)

      assert %{status: :failed} = version(busy.id)
    end

    test "a copy it failed stays failed when its paused registration resumes",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      with_mock Kaapi, [:passthrough],
        create_config_version: fn _, _, _ ->
          Repo.update_all(
            from(v in AssistantConfigVersion, where: v.status == :in_progress),
            set: [inserted_at: ~U[2020-01-01 00:00:00Z]]
          )

          assert {:ok, [%{marked_failed: true}]} =
                   M.fail_abandoned_copies([organization_id], 30, dry_run: false)

          {:ok, %{data: %{id: "x", version: 5}}}
        end do
        assert {:ok, %{totals: %{failed: 1}}} = M.apply(plan, apply_opts())
      end

      assert reload(migrate).active_config_version_id == from_id

      assert [%{status: :failed, kaapi_version_number: 5}] =
               Enum.filter(versions_of(migrate), &(&1.id != from_id))
    end
  end

  describe "review follow-ups" do
    test "verify flags a live version still on the planned source model",
         %{organization_id: organization_id} do
      Fixtures.model_assistant_fixture(%{
        organization_id: organization_id,
        model: "gpt-6-luna",
        input_guardrails: [%{"type" => "pii_remover"}]
      })

      assert {:ok, []} = M.verify([organization_id])

      assert {:ok, [%{problems: [:still_on_source_model]}]} =
               M.verify([organization_id], source: "gpt-6-luna")
    end

    test "rollback keeps rows of an earlier run's undo from hiding a later run",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      other = draft(migrate, %{model: "gpt-6-luna"})

      migrated = %{
        "org_id" => organization_id,
        "assistant_id" => migrate.id,
        "status" => "migrated",
        "from_version_id" => from_id,
        "to_version_id" => other.id,
        "run_at" => "run-2"
      }

      undo = Map.merge(migrated, %{"status" => "reconcile_rolled_back", "run_at" => "run-1"})
      sheet_with([row_values(undo), row_values(migrated)])

      assert {:ok, [%{outcome: :skipped_live_version_changed}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      sheet_with([row_values(Map.put(undo, "run_at", "run-2")), row_values(migrated)])
      assert {:ok, []} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
    end

    test "rollback clears only this run's stamps and the version it restores",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      rows = run_and_capture_sheet(organization_id)
      other = assistant(organization_id)
      foreign = draft(other, %{deprecated_at: DateTime.utc_now(), deprecation_reason: "other"})

      forged =
        Enum.map(tl(rows), fn row ->
          List.replace_at(
            row,
            Enum.find_index(hd(rows), &(&1 == "stamped_version_ids")),
            "#{from_id},#{foreign.id}"
          )
        end)

      mock_apis(sheet_values: [hd(rows) | forged])

      assert {:ok, [%{outcome: :rolled_back}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      assert %{deprecated_at: nil} = version(from_id)
      assert %{deprecation_reason: "other"} = version(foreign.id)
    end

    test "rollback restores the pointer and the stamps together", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      rows = run_and_capture_sheet(organization_id)
      to_id = reload(migrate).active_config_version_id
      mock_apis(sheet_values: rows)

      with_mock VersionDeprecation, [:passthrough], clear_ids: fn _, _, _ -> raise "boom" end do
        assert_raise RuntimeError, "boom", fn ->
          M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
        end
      end

      assert reload(migrate).active_config_version_id == to_id
      assert %{deprecated_at: %DateTime{}} = version(from_id)
    end

    test "a stamp never covers a version a manager made live again", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      with_mock Assistants, [:passthrough],
        copy_live_version: fn assistant_id, params ->
          result = passthrough([assistant_id, params])
          {:ok, %{to: to}} = result
          {:ok, _} = Assistants.repoint_live_version(assistant_id, to.id, from_id)
          result
        end do
        assert {:ok, %{orgs: [%{results: [result]}]}} = M.apply(plan, apply_opts())
        assert result.status == :reconcile_live_version_changed
      end

      assert reload(migrate).active_config_version_id == from_id
      assert %{deprecated_at: nil} = version(from_id)
    end

    test "restores the caller's context and logger metadata around sheet and Kaapi lookups",
         %{organization_id: organization_id} do
      assistant(organization_id)
      Repo.clear_process_state()
      Repo.put_organization_id(organization_id)
      user = Repo.get_current_user()

      assert {:ok, %{orgs: _}} = M.apply(plan!(organization_id), apply_opts())
      assert Repo.get_organization_id() == organization_id
      assert Repo.get_current_user() == user
      assert Logger.metadata()[:org_id] == organization_id

      mock_apis(sheet_values: [AssistantMigrationSheet.columns()])
      assert {:ok, _} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
      assert Repo.get_organization_id() == organization_id

      Repo.put_process_state(organization_id)
      Repo.clear_process_state()
      assert Logger.metadata()[:org_id] == nil
      assert Logger.metadata()[:user_id] == nil
    end

    test "rollback reports an unreadable sheet row instead of ignoring it",
         %{organization_id: organization_id} do
      with_mock GoogleSheets, [:passthrough],
        read_sheet_data: fn _, _ -> {:ok, [{:ok, %{}}, {:error, "bad row"}]} end do
        assert {:error, "The run sheet has an unreadable row" <> _} =
                 M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
      end
    end

    test "plan refuses a reason that already stamps a version", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      draft(migrate, %{deprecated_at: DateTime.utc_now(), deprecation_reason: @reason})

      assert {:error, "reason already used; use a unique reason per run"} =
               M.plan("gpt-4o", "gpt-6-luna", reason: @reason, org_ids: [organization_id])

      assert {:ok, _plan} =
               M.plan("gpt-4o", "gpt-6-luna",
                 reason: @reason <> " (2)",
                 org_ids: [organization_id]
               )
    end

    test "rollback refuses a tab whose header is not the run sheet's", %{
      organization_id: organization_id
    } do
      mock_apis(sheet_values: [["name", "status"], ["a", "migrated"]])

      assert {:error, "The run sheet's header row" <> _} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      mock_apis(sheet_values: [AssistantMigrationSheet.columns()])
      assert {:ok, []} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      mock_apis(sheet_values: [])
      assert {:ok, []} = M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])
    end

    test "rollback reports an error, not success, when no stamp can be cleared", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      draft(migrate)
      to_before = migrate.active_config_version_id
      rows = run_and_capture_sheet(organization_id)
      migrated_id = reload(migrate).active_config_version_id

      reason_index = Enum.find_index(hd(rows), &(&1 == "deprecation_reason"))
      changed = Enum.map(tl(rows), &List.replace_at(&1, reason_index, "00123"))
      mock_apis(sheet_values: [hd(rows) | changed])

      assert {:ok, [%{outcome: :failed}]} =
               M.rollback(@sheet_url, sheet_org_id: 1, org_ids: [organization_id])

      assert reload(migrate).active_config_version_id == migrated_id
      assert migrated_id != to_before
    end

    test "a report keeps the migration row when reconciliation did not undo it, until it does",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      plan = plan!(organization_id)

      report =
        with_mock Assistants, [:passthrough],
          copy_live_version: fn assistant_id, params ->
            result = passthrough([assistant_id, params])
            {:ok, %{to: to}} = result
            {:ok, _} = Assistants.repoint_live_version(assistant_id, to.id, from_id)
            result
          end do
          {:ok, report} = M.apply(plan, apply_opts())
          report
        end

      assert %{orgs: [%{results: [%{status: :reconcile_live_version_changed} = result]}]} = report
      assert %{status: :migrated, to_version_id: to_id} = result.rollback_source

      assert {:ok, [%{outcome: :skipped_live_version_changed}]} =
               M.rollback(report, org_ids: [organization_id])

      {:ok, _} = Assistants.repoint_live_version(migrate.id, from_id, to_id)

      assert {:ok, [%{outcome: :rolled_back}]} = M.rollback(report, org_ids: [organization_id])
      assert reload(migrate).active_config_version_id == from_id
    end

    test "verify with a source also flags unstamped source versions of an assistant with no live version",
         %{organization_id: organization_id} do
      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      draft(no_live)

      assert {:ok, []} = M.verify([organization_id])

      assert {:ok, [%{assistant_id: assistant_id, version_id: nil, problems: problems}]} =
               M.verify([organization_id], source: "gpt-4o")

      assert assistant_id == no_live.id
      assert problems == [:source_versions_not_stamped]
    end

    test "restores the logger metadata the caller had, not the repo's", %{
      organization_id: organization_id
    } do
      assistant(organization_id)
      user = Repo.get_current_user()
      Repo.put_organization_id(organization_id)
      Logger.metadata(org_id: 777, user_id: 888)

      plan!(organization_id)

      assert Repo.get_organization_id() == organization_id
      assert Repo.get_current_user() == user
      assert Logger.metadata()[:org_id] == 777
      assert Logger.metadata()[:user_id] == 888
    end

    test "plan leaves a caller in another organization, with a user, unchanged", %{
      organization_id: organization_id
    } do
      assistant(organization_id)
      user = Repo.get_current_user()
      assert user
      other_org_id = organization_id + 10_000
      Repo.put_organization_id(other_org_id)

      assert {:ok, _plan} =
               M.plan("gpt-4o", "gpt-6-luna", reason: "fresh reason", org_ids: [organization_id])

      assert Repo.get_organization_id() == other_org_id
      assert Repo.get_current_user() == user
    end

    test "fail_abandoned_copies leaves a pre-existing major in-progress row without the prefix",
         %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      old = ~U[2020-01-01 00:00:00Z]

      foreign =
        draft(migrate, %{status: :in_progress, kaapi_version_number: nil, bump_type: :major})

      Repo.update_all(from(v in AssistantConfigVersion, where: v.id == ^foreign.id),
        set: [inserted_at: old]
      )

      assert {:ok, []} = M.fail_abandoned_copies([organization_id], 30, dry_run: false)
      assert %{status: :in_progress} = version(foreign.id)
    end
  end
end
