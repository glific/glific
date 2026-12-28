defmodule Glific.Scripts.MigrateAssistantModelTest do
  use Glific.DataCase

  import Ecto.Query
  import ExUnit.CaptureIO
  import Glific.AssistantModelHelpers
  import Mock

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.KnowledgeBaseVersion
  alias Glific.Fixtures
  alias Glific.Partners
  alias Glific.Partners.Saas
  alias Glific.Repo
  alias Glific.Scripts.MigrateAssistantModel, as: M

  @sheet_url "https://docs.google.com/spreadsheets/d/1IeKH9O7rVyKmup3MHm98yh8MFp7VsRpx3r_SEjXNCk0/edit?gid=0"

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
        organization_id: Saas.organization_id()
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

  defp set_live(assistant, version_id),
    do:
      Repo.update_all(from(a in Assistant, where: a.id == ^assistant.id),
        set: [active_config_version_id: version_id]
      )

  defp in_progress_copy(assistant) do
    Repo.one!(
      from(v in AssistantConfigVersion,
        where: v.assistant_id == ^assistant.id and v.status == :in_progress,
        order_by: [desc: v.id],
        limit: 1
      )
    )
  end

  defp versions_of(assistant),
    do: Repo.all(from(v in AssistantConfigVersion, where: v.assistant_id == ^assistant.id))

  defp knowledge_base_version_ids(config_version_id) do
    Repo.all(
      from(l in "assistant_config_version_knowledge_base_versions",
        where: l.assistant_config_version_id == ^config_version_id,
        select: l.knowledge_base_version_id
      )
    )
  end

  defp run!(organization_id, extra \\ []) do
    M.run(
      Keyword.merge([org_ids: [organization_id], dry_run: false, sheet_url: @sheet_url], extra)
    )
  end

  defp journal(rows \\ appended_sheet_rows()), do: [M.columns() | rows]

  defp journal_row(fields) do
    base = %{"run_id" => "run-1", "at" => "2020-01-01T00:00:00Z", "action" => "migrate"}
    Enum.map(M.columns(), &(base |> Map.merge(fields) |> Map.get(&1, "")))
  end

  defp value_input_options do
    receive do
      {:sheet_value_input_option, option} -> [option | value_input_options()]
    after
      0 -> []
    end
  end

  defp statuses(rows), do: Enum.map(rows, &Enum.at(&1, 12))

  describe "run/1 validation" do
    test "refuses bad options", %{organization_id: organization_id} do
      assert {:error, "org_ids must be" <> _} = M.run([])

      assert {:error, "unknown organization ids: 0"} = M.run(org_ids: [0])

      assert {:error, "sheet_url is required" <> _} =
               M.run(org_ids: [organization_id], dry_run: false)

      assert {:error, "target models not available in Kaapi: gpt-9"} =
               M.run(org_ids: [organization_id], models: %{"gpt-4o" => "gpt-9"})
    end

    test "refuses a mapping that is empty or chains models", %{organization_id: organization_id} do
      for models <- [%{}, nil, [{"gpt-4o", "gpt-6-luna"}]] do
        assert {:error, "models must be a non-empty map" <> _} =
                 M.run(org_ids: [organization_id], models: models)
      end

      assert {:error, "target models cannot also be sources: gpt-4o"} =
               M.run(org_ids: [organization_id], models: %{"gpt-4o" => "gpt-4o"})

      assert {:error, "target models cannot also be sources: gpt-4.1"} =
               M.run(
                 org_ids: [organization_id],
                 models: %{"gpt-4o" => "gpt-4.1", "gpt-4.1" => "gpt-6-luna"}
               )
    end

    test "refuses a sleep_ms that is not a non-negative integer", %{
      organization_id: organization_id
    } do
      for sleep_ms <- [0.5, -1, "10", nil] do
        assert {:error, "sleep_ms must be a non-negative integer"} =
                 M.run(org_ids: [organization_id], sleep_ms: sleep_ms)
      end
    end

    test "refuses assistant ids that are malformed or outside the organizations", %{
      organization_id: organization_id
    } do
      for assistant_ids <- [[], ["7"], 7] do
        assert {:error, "assistant_ids must be a list of ids"} =
                 M.run(org_ids: [organization_id], assistant_ids: assistant_ids)
      end

      other_org = Fixtures.organization_fixture()
      outside = assistant(other_org.id)

      assert {:error, "assistants not found in the selected organizations: " <> missing} =
               M.run(org_ids: [organization_id], assistant_ids: [outside.id, 0])

      assert missing == "#{outside.id}, 0"
    end
  end

  describe "run/1 dry run" do
    test "says when the PII guardrail is already on", %{organization_id: organization_id} do
      assistant(organization_id, %{input_guardrails: [%{"type" => "pii_remover"}]})

      output = capture_io(fn -> assert {:ok, [_entry]} = M.run(org_ids: [organization_id]) end)

      assert output =~ "migrate gpt-4o -> gpt-6-luna, PII guardrail already on"
    end

    test "prints the actions and writes nothing", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      draft(migrate)
      before_versions = versions_of(migrate)

      output =
        capture_io(fn ->
          assert {:ok, [%{action: :migrate, to_model: "gpt-6-luna"}]} =
                   M.run(org_ids: [organization_id])
        end)

      assert output =~ "migrate gpt-4o -> gpt-6-luna, PII guardrail added"
      assert appended_sheet_rows() == []
      assert versions_of(migrate) == before_versions
      assert reload(migrate).active_config_version_id == migrate.active_config_version_id
    end
  end

  describe "run/1" do
    test "journals started then succeeded and stamps only the replaced live version", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id, %{settings: %{"temperature" => 0.5}})
      source_draft = draft(migrate)
      older_major = draft(migrate, %{minor_version: 0})
      deprecated_draft = draft(migrate, %{model: "gpt-4.1"})
      other_draft = draft(migrate, %{model: "gpt-5.6-luna"})
      from_id = migrate.active_config_version_id
      Repo.update_all(Assistant, set: [last_evaluation_run_id: nil])

      assert {:ok, [%{status: :succeeded, action: :migrate}]} = run!(organization_id)

      live = version(reload(migrate).active_config_version_id)
      assert live.id != from_id
      assert %{model: "gpt-6-luna", settings: %{"effort" => "low"}, status: :ready} = live
      assert live.input_guardrails == [%{"type" => "pii_remover"}]

      from = version(from_id)

      assert live.description ==
               "Updated by system from Version #{from.major_version}.#{from.minor_version} - " <>
                 "model changed from gpt-4o to gpt-6-luna because gpt-4o is deprecated, " <>
                 "and PII guardrail enabled"

      assert live.description =~ ~r/^Updated by system from Version \d+\.\d+ - /

      assert live.kaapi_version_number == 7
      assert is_nil(reload(migrate).last_evaluation_run_id)

      assert %{deprecated_at: %DateTime{}, deprecation_reason: reason} = version(from_id)

      assert reason == "Replaced by Version #{live.major_version}.#{live.minor_version}"

      for draft <- [source_draft, older_major, deprecated_draft, other_draft],
          do: assert(%{deprecated_at: nil, deprecation_reason: nil} = version(draft.id))

      assert %{deprecated_at: nil} = version(live.id)

      assert [started, succeeded] = appended_sheet_rows()
      assert statuses([started, succeeded]) == ["started", "succeeded"]
      assert Enum.at(started, 10) == to_string(live.id)
      assert live.major_version > version(from_id).major_version
      assert Enum.at(succeeded, 10) == to_string(live.id)

      assert Enum.at(succeeded, 11) == "added"

      assert_received {:sheet_value_input_option, "RAW"}
      assert Enum.all?(value_input_options(), &(&1 == "RAW"))
    end

    test "keeps an existing reasoning effort", %{organization_id: organization_id} do
      first = assistant(organization_id, %{model: "gpt-5", settings: %{"effort" => "medium"}})

      assert {:ok, [%{status: :succeeded, to_model: "gpt-6.1-sol"}]} = run!(organization_id)

      assert_received {:kaapi_body, %{"config_blob" => blob}}
      assert inspect(blob) =~ "medium"

      assert %{model: "gpt-6.1-sol", settings: %{"effort" => "medium"}} =
               version(reload(first).active_config_version_id)
    end

    test "adds the PII guardrail on another model without stamping drafts", %{
      organization_id: organization_id
    } do
      add_pii = assistant(organization_id, %{model: "gpt-5.6-luna"})
      draft = draft(add_pii, %{model: "gpt-5.6-luna"})

      assert {:ok, [%{action: :add_pii, to_model: "gpt-5.6-luna"}]} = run!(organization_id)

      assert %{model: "gpt-5.6-luna", input_guardrails: [%{"type" => "pii_remover"}]} =
               version(reload(add_pii).active_config_version_id)

      from = version(add_pii.active_config_version_id)
      from_label = "#{from.major_version}.#{from.minor_version}"

      assert version(reload(add_pii).active_config_version_id).description ==
               "Updated by system from Version #{from_label} - PII guardrail enabled"

      assert %{deprecated_at: nil} = version(draft.id)
      assert [_, succeeded] = appended_sheet_rows()
      assert Enum.at(succeeded, 11) == "added"
    end

    test "skips silently when done and reports the reasons it cannot copy", %{
      organization_id: organization_id
    } do
      guard = [%{"type" => "pii_remover"}]
      assistant(organization_id, %{model: "gpt-6-luna", input_guardrails: guard})
      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})
      no_uuid = assistant(organization_id, %{kaapi_uuid: nil})
      Repo.update_all(from(a in Assistant, where: a.id == ^no_uuid.id), set: [kaapi_uuid: nil])
      pending = assistant(organization_id, %{knowledge_base_status: :in_progress})

      assert {:ok, report} = run!(organization_id)

      reasons = Map.new(report, &{&1.assistant_id, &1.reason})

      assert reasons == %{
               no_live.id => :no_live_version,
               no_uuid.id => :kaapi_uuid_missing,
               pending.id => :knowledge_base_not_ready
             }

      assert appended_sheet_rows() == []
    end

    test "migrates an assistant on a legacy knowledge base, reusing its vector store", %{
      organization_id: organization_id
    } do
      legacy = assistant(organization_id, %{knowledge_base_status: :completed})
      [kb_id] = knowledge_base_version_ids(legacy.active_config_version_id)

      Repo.update_all(from(k in "knowledge_base_versions", where: k.id == ^kb_id),
        set: [kaapi_job_id: nil]
      )

      %{llm_service_id: vector_store_id} = Repo.get!(KnowledgeBaseVersion, kb_id)

      assert {:ok, [%{status: :succeeded, to_model: "gpt-6-luna"}]} = run!(organization_id)

      assert_received {:kaapi_body, %{"config_blob" => blob}}
      assert inspect(blob) =~ vector_store_id

      assert knowledge_base_version_ids(reload(legacy).active_config_version_id) == [kb_id]
    end

    test "a Kaapi error fails the copy and stops later assistants", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id, %{kaapi_uuid: "uuid-first"})
      second = assistant(organization_id)
      draft = draft(first)
      users = draft(first, %{bump_type: :major, status: :in_progress, kaapi_version_number: nil})
      mock_apis(failing_uuids: ["uuid-first"])

      assert {:stopped,
              %{org_id: ^organization_id, assistant_id: assistant_id, reason: reason, run_id: _}} =
               run!(organization_id)

      assert assistant_id == first.id
      assert reason =~ "kaapi rejected the version"
      assert reload(first).active_config_version_id == first.active_config_version_id
      assert [%{status: :failed}] = Enum.filter(versions_of(first), &(&1.status == :failed))
      assert %{status: :in_progress} = version(users.id)
      assert %{deprecated_at: nil} = version(draft.id)
      assert reload(second).active_config_version_id == second.active_config_version_id
      assert versions_of(second) |> length() == 1
      assert [started, failed] = appended_sheet_rows()
      assert statuses([started, failed]) == ["started", "failed"]
      assert Enum.at(failed, 13) =~ "kaapi rejected"
      assert Enum.at(failed, 10) == to_string(Enum.at(started, 10))
      assert [%{id: failed_id}] = Enum.filter(versions_of(first), &(&1.status == :failed))
      assert Enum.at(failed, 10) == to_string(failed_id)
    end

    test "a Kaapi 5xx stops the run", %{organization_id: organization_id} do
      first = assistant(organization_id)
      mock_apis(post_status: 500)

      assert {:stopped, %{assistant_id: assistant_id}} = run!(organization_id)
      assert assistant_id == first.id
      assert Enum.any?(versions_of(first), &(&1.status == :failed))
      assert reload(first).active_config_version_id == first.active_config_version_id
    end

    test "an exception stops the run and fails the copy", %{organization_id: organization_id} do
      first = assistant(organization_id, %{kaapi_uuid: "uuid-boom"})
      mock_apis(raise_uuids: ["uuid-boom"])

      assert {:stopped, %{assistant_id: assistant_id, reason: reason}} = run!(organization_id)
      assert assistant_id == first.id
      assert reason =~ "kaapi exploded"
      assert Enum.any?(versions_of(first), &(&1.status == :failed))
      assert statuses(appended_sheet_rows()) == ["started", "failed"]
    end

    test "live already on the script's own copy when Kaapi fails is journaled succeeded and rolls back",
         %{
           organization_id: organization_id
         } do
      first = assistant(organization_id, %{kaapi_uuid: "uuid-lost"})
      from_id = first.active_config_version_id

      mock_apis(
        failing_uuids: ["uuid-lost"],
        before_kaapi_post: fn -> set_live(first, in_progress_copy(first).id) end
      )

      assert {:stopped, %{assistant_id: assistant_id, reason: reason}} = run!(organization_id)
      assert assistant_id == first.id
      assert reason =~ "kaapi rejected the version"

      live_id = reload(first).active_config_version_id
      assert live_id != from_id
      assert [started, succeeded] = rows = appended_sheet_rows()
      assert statuses([started, succeeded]) == ["started", "succeeded"]
      assert Enum.at(succeeded, 10) == to_string(live_id)

      mock_apis(sheet_values: journal(rows))

      assert {:ok, [%{status: :rolled_back}]} =
               M.rollback(@sheet_url, org_ids: [organization_id])

      assert reload(first).active_config_version_id == from_id
    end

    test "a go_live that commits and then errors is journaled succeeded and rolls back", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id)
      from_id = first.active_config_version_id

      lose_response = fn fun, opts ->
        result = :meck.passthrough([fun, opts])

        case result do
          {:ok, %Assistant{}} ->
            raise DBConnection.ConnectionError, "lost after commit"

          other ->
            other
        end
      end

      with_mock Repo, [:passthrough],
        transaction: fn fun -> lose_response.(fun, []) end,
        transaction: fn fun, opts -> lose_response.(fun, opts) end do
        assert {:stopped, %{assistant_id: assistant_id, reason: reason}} = run!(organization_id)
        assert assistant_id == first.id
        assert reason =~ "lost after commit"
      end

      live_id = reload(first).active_config_version_id
      assert live_id != from_id
      assert %{status: :ready} = version(live_id)
      assert [started, succeeded] = rows = appended_sheet_rows()
      assert statuses([started, succeeded]) == ["started", "succeeded"]
      assert Enum.at(succeeded, 10) == to_string(live_id)

      mock_apis(sheet_values: journal(rows))

      assert {:ok, [%{status: :rolled_back}]} =
               M.rollback(@sheet_url, org_ids: [organization_id])

      assert reload(first).active_config_version_id == from_id
    end

    test "another target-model version going live is not journaled as ours", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id, %{kaapi_uuid: "uuid-other"})
      other = draft(first, %{model: "gpt-6-luna", minor_version: 0})

      mock_apis(
        failing_uuids: ["uuid-other"],
        before_kaapi_post: fn -> set_live(first, other.id) end
      )

      assert {:stopped, %{assistant_id: assistant_id}} = run!(organization_id)
      assert assistant_id == first.id
      assert statuses(appended_sheet_rows()) == ["started", "failed"]
      assert reload(first).active_config_version_id == other.id
      assert [%{status: :failed}] = Enum.filter(versions_of(first), &(&1.status == :failed))
    end

    test "a target model without a config stops the run", %{organization_id: organization_id} do
      first = assistant(organization_id)

      mock_apis(
        models: [
          %{provider: "openai", model_name: "gpt-6-luna"},
          %{provider: "openai", model_name: "gpt-6.1-sol", config: %{effort: %{}}}
        ]
      )

      assert {:stopped, %{reason: "Kaapi returned no config for model gpt-6-luna"}} =
               run!(organization_id)

      assert reload(first).active_config_version_id == first.active_config_version_id
    end

    test "a failed started write stops before anything changes", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id)
      mock_apis(sheet_fail_status: "started")

      assert {:stopped, %{assistant_id: assistant_id, reason: "journal write failed" <> _}} =
               run!(organization_id)

      assert assistant_id == first.id
      assert versions_of(first) |> length() == 1
      assert reload(first).active_config_version_id == first.active_config_version_id
    end
  end

  describe "run/1 model mapping" do
    test "gives each assistant one version on its mapped model with PII", %{
      organization_id: organization_id
    } do
      gpt_4o = assistant(organization_id)
      gpt_5 = assistant(organization_id, %{model: "gpt-5"})
      gpt_5_6 = assistant(organization_id, %{model: "gpt-5.6-luna"})

      assert {:ok, report} = run!(organization_id)

      assert Enum.map(report, &{&1.assistant_id, &1.action, &1.to_model}) == [
               {gpt_4o.id, :migrate, "gpt-6-luna"},
               {gpt_5.id, :migrate, "gpt-6.1-sol"},
               {gpt_5_6.id, :add_pii, "gpt-5.6-luna"}
             ]

      for {assistant, model} <- [
            {gpt_4o, "gpt-6-luna"},
            {gpt_5, "gpt-6.1-sol"},
            {gpt_5_6, "gpt-5.6-luna"}
          ] do
        assert [_original, _copy] = versions_of(assistant)

        assert %{model: ^model, input_guardrails: [%{"type" => "pii_remover"}]} =
                 version(reload(assistant).active_config_version_id)
      end

      assert {:ok, []} = run!(organization_id)
    end

    test "a version that already has PII only mentions the model", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id, %{input_guardrails: [%{"type" => "pii_remover"}]})
      from = version(migrate.active_config_version_id)

      assert {:ok, [%{status: :succeeded}]} = run!(organization_id)

      live = version(reload(migrate).active_config_version_id)
      assert live.input_guardrails == [%{"type" => "pii_remover"}]

      assert live.description ==
               "Updated by system from Version #{from.major_version}.#{from.minor_version} - " <>
                 "model changed from gpt-4o to gpt-6-luna because gpt-4o is deprecated"

      assert [_started, succeeded] = appended_sheet_rows()
      assert Enum.at(succeeded, 11) == "already_present"
    end

    test "models overrides the default mapping", %{organization_id: organization_id} do
      migrate = assistant(organization_id, %{model: "gpt-5.6-luna"})

      assert {:ok, [%{action: :migrate, to_model: "gpt-6-luna"}]} =
               run!(organization_id, models: %{"gpt-5.6-luna" => "gpt-6-luna"})

      assert %{model: "gpt-6-luna"} = version(reload(migrate).active_config_version_id)
    end

    test "assistant_ids limits the run to those assistants", %{organization_id: organization_id} do
      chosen = assistant(organization_id)
      untouched = assistant(organization_id)

      assert {:ok, [%{assistant_id: chosen_id, status: :succeeded}]} =
               run!(organization_id, assistant_ids: [chosen.id])

      assert chosen_id == chosen.id
      assert reload(untouched).active_config_version_id == untouched.active_config_version_id
      assert [_started, _succeeded] = appended_sheet_rows()

      output =
        capture_io(fn ->
          assert {:ok, [%{assistant_id: untouched_id}]} =
                   M.run(org_ids: :all, assistant_ids: [untouched.id])

          assert untouched_id == untouched.id
        end)

      assert output =~
               "assistant #{untouched.id}: migrate gpt-4o -> gpt-6-luna, PII guardrail added"
    end
  end

  describe "run/1 journal header" do
    test "writes the header to an empty sheet before any row", %{organization_id: organization_id} do
      assistant(organization_id)
      mock_apis(sheet_values: nil)

      assert {:ok, [%{status: :succeeded}]} = run!(organization_id)
      assert [header | rows] = appended_sheet_rows()
      assert header == M.columns()
      assert statuses(rows) == ["started", "succeeded"]
      assert value_input_options() |> Enum.uniq() == ["RAW"]
    end

    test "refuses a sheet whose first row is not the header", %{organization_id: organization_id} do
      first = assistant(organization_id)
      mock_apis(sheet_values: [["something", "else"]])

      assert {:error, "the sheet's first row must be the journal header" <> _} =
               run!(organization_id)

      assert appended_sheet_rows() == []
      assert versions_of(first) |> length() == 1
      assert reload(first).active_config_version_id == first.active_config_version_id
    end

    test "rollback refuses an empty or different header", %{organization_id: organization_id} do
      assistant(organization_id)

      for values <- [nil, [["something", "else"]]] do
        mock_apis(sheet_values: values)

        assert {:error, "the sheet's first row must be the journal header" <> _} =
                 M.rollback(@sheet_url, org_ids: [organization_id])

        assert appended_sheet_rows() == []
      end
    end
  end

  describe "run/1 resume" do
    test "refuses a run id the journal has no rows for", %{organization_id: organization_id} do
      first = assistant(organization_id)
      mock_apis(sheet_values: journal([journal_row(%{"run_id" => "other"})]))

      assert {:error, "no journal rows for run_id run-typo"} =
               run!(organization_id, run_id: "run-typo")

      assert appended_sheet_rows() == []
      assert reload(first).active_config_version_id == first.active_config_version_id
    end

    test "finishes the assistants a stopped run left", %{organization_id: organization_id} do
      first = assistant(organization_id, %{kaapi_uuid: "uuid-first"})
      second = assistant(organization_id)
      mock_apis(failing_uuids: ["uuid-first"])
      assert {:stopped, %{run_id: run_id}} = run!(organization_id)

      mock_apis(sheet_values: journal())
      assert {:ok, report} = run!(organization_id, run_id: run_id)

      assert Enum.map(report, & &1.assistant_id) == [first.id, second.id]

      for assistant <- [first, second],
          do: assert(version(reload(assistant).active_config_version_id).model == "gpt-6-luna")

      assert statuses(appended_sheet_rows()) ==
               ["started", "succeeded", "started", "succeeded"]
    end

    test "fails only the copy reserved in the started row", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      attrs = %{bump_type: :major, status: :in_progress, kaapi_version_number: nil}
      leftover = draft(migrate, attrs)
      users = draft(migrate, attrs)

      started =
        journal_row(%{
          "org_id" => to_string(organization_id),
          "assistant_id" => to_string(migrate.id),
          "from_version_id" => to_string(migrate.active_config_version_id),
          "to_model" => "gpt-6-luna",
          "to_version_id" => to_string(leftover.id),
          "status" => "started"
        })

      mock_apis(sheet_values: journal([started]))
      assert {:ok, [%{status: :succeeded}]} = run!(organization_id, run_id: "run-1")

      assert %{status: :failed} = version(leftover.id)
      assert %{status: :in_progress} = version(users.id)

      assert statuses(appended_sheet_rows()) ==
               ["failed", "started", "succeeded"]
    end

    test "a crash after the copy insert unblocks the assistant", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)

      orphan =
        draft(migrate, %{bump_type: :major, status: :in_progress, kaapi_version_number: nil})

      assert {:error, "Assistant setup is still in progress"} =
               Assistants.update_assistant(migrate.id, %{name: "renamed"})

      started =
        journal_row(%{
          "org_id" => to_string(organization_id),
          "assistant_id" => to_string(migrate.id),
          "from_version_id" => to_string(migrate.active_config_version_id),
          "to_model" => "gpt-6-luna",
          "to_version_id" => to_string(orphan.id),
          "status" => "started"
        })

      mock_apis(sheet_values: journal([started]))
      assert {:ok, [%{status: :succeeded}]} = run!(organization_id, run_id: "run-1")

      assert %{status: :failed} = version(orphan.id)
      assert [failed | _rest] = appended_sheet_rows()
      assert Enum.at(failed, 13) == "interrupted; unfinished copy marked failed"
      assert Enum.at(failed, 10) == to_string(orphan.id)
      assert {:ok, _assistant} = Assistants.update_assistant(migrate.id, %{name: "renamed"})
    end

    test "resume with a started row: live on the copy backfills, another version fails it", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      pii = [%{"type" => "pii_remover"}]

      copy =
        draft(migrate, %{
          bump_type: :major,
          status: :in_progress,
          kaapi_version_number: nil,
          model: "gpt-6-luna",
          input_guardrails: pii
        })

      started =
        journal_row(%{
          "org_id" => to_string(organization_id),
          "assistant_id" => to_string(migrate.id),
          "from_version_id" => to_string(from_id),
          "to_model" => "gpt-6-luna",
          "to_version_id" => to_string(copy.id),
          "status" => "started"
        })

      set_live(migrate, copy.id)
      mock_apis(sheet_values: journal([started]))
      assert {:ok, []} = run!(organization_id, run_id: "run-1")
      assert [succeeded] = appended_sheet_rows()
      assert Enum.at(succeeded, 12) == "succeeded"
      assert Enum.at(succeeded, 10) == to_string(copy.id)
      assert %{status: :in_progress} = version(copy.id)

      other = draft(migrate, %{model: "gpt-6-luna", minor_version: 0, input_guardrails: pii})
      set_live(migrate, other.id)
      mock_apis(sheet_values: journal([started]))
      assert {:ok, []} = run!(organization_id, run_id: "run-1")
      assert [failed | _rest] = appended_sheet_rows()
      assert Enum.at(failed, 12) == "failed"
      assert Enum.at(failed, 10) == to_string(copy.id)
      assert %{status: :failed} = version(copy.id)
      assert reload(migrate).active_config_version_id == other.id
    end

    test "backfills a succeeded row the journal missed", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      mock_apis(sheet_fail_status: "succeeded")

      assert {:stopped, %{run_id: run_id, reason: "journal write failed" <> _}} =
               run!(organization_id)

      live_id = reload(migrate).active_config_version_id
      assert live_id != from_id
      versions_before = length(versions_of(migrate))

      mock_apis(sheet_values: journal([hd(appended_sheet_rows())]))
      assert {:ok, []} = run!(organization_id, run_id: run_id)

      assert length(versions_of(migrate)) == versions_before
      assert [succeeded] = appended_sheet_rows()
      assert Enum.at(succeeded, 12) == "succeeded"
      assert Enum.at(succeeded, 10) == to_string(live_id)
    end
  end

  describe "rollback/2" do
    test "repoints succeeded rows only and a second rollback does nothing", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      assert {:ok, _report} = run!(organization_id)
      rows = appended_sheet_rows()
      assert reload(migrate).active_config_version_id != from_id

      mock_apis(sheet_values: journal(rows))

      assert {:ok, [%{status: :rolled_back}]} =
               M.rollback(@sheet_url, run_id: Enum.at(hd(rows), 0), org_ids: [organization_id])

      assert reload(migrate).active_config_version_id == from_id
      assert [rolled_back] = appended_sheet_rows()
      assert Enum.at(rolled_back, 12) == "rolled_back"

      mock_apis(sheet_values: journal(rows ++ [rolled_back]))
      assert {:ok, []} = M.rollback(@sheet_url, org_ids: [organization_id])
      assert appended_sheet_rows() == []
    end

    test "honours the run and assistant filters and skips a missing from version", %{
      organization_id: organization_id
    } do
      first = assistant(organization_id)
      second = assistant(organization_id)
      assert {:ok, _report} = run!(organization_id)
      rows = appended_sheet_rows()
      live_ids = Map.new([first, second], &{&1.id, reload(&1).active_config_version_id})

      mock_apis(sheet_values: journal(rows))
      assert {:ok, []} = M.rollback(@sheet_url, run_id: "another-run")
      assert {:ok, []} = M.rollback(@sheet_url, assistant_ids: [0])

      Repo.delete_all(
        from(v in AssistantConfigVersion, where: v.id == ^first.active_config_version_id)
      )

      assert {:ok, report} = M.rollback(@sheet_url, assistant_ids: [first.id, second.id])

      assert Map.new(report, &{&1.assistant_id, &1.status}) ==
               %{first.id => :skipped, second.id => :rolled_back}

      assert reload(first).active_config_version_id == live_ids[first.id]
      assert reload(second).active_config_version_id == second.active_config_version_id
    end
  end

  describe "rollback/2 guards" do
    test "reads and writes the first tab whatever the url gid", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      url = String.replace(@sheet_url, "gid=0", "gid=123")

      assert {:ok, _report} = run!(organization_id, sheet_url: url)
      mock_apis(sheet_values: journal())

      assert {:ok, [%{status: :rolled_back}]} = M.rollback(url, org_ids: [organization_id])
      assert reload(migrate).active_config_version_id == from_id
    end

    test "skips an assistant whose live version changed since the migration", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      assert {:ok, _report} = run!(organization_id)
      rows = appended_sheet_rows()
      other = draft(migrate, %{model: "gpt-4.1"})
      Repo.update_all(Assistant, set: [active_config_version_id: other.id])
      mock_apis(sheet_values: journal(rows))

      assert {:ok, [%{status: :skipped, reason: :live_version_changed}]} =
               M.rollback(@sheet_url, org_ids: [organization_id])

      assert reload(migrate).active_config_version_id == other.id
      assert appended_sheet_rows() == []
    end
  end

  describe "rollback/2 stamps" do
    test "the restored live version keeps its stamp", %{organization_id: organization_id} do
      migrate = assistant(organization_id)
      from_id = migrate.active_config_version_id
      assert {:ok, _report} = run!(organization_id)
      mock_apis(sheet_values: journal())

      assert {:ok, [%{status: :rolled_back}]} = M.rollback(@sheet_url, org_ids: [organization_id])
      assert reload(migrate).active_config_version_id == from_id
      assert %{deprecated_at: %DateTime{}} = version(from_id)
    end
  end

  describe "verify/1" do
    test "lists live deprecated model and missing PII, then comes clean", %{
      organization_id: organization_id
    } do
      migrate = assistant(organization_id)
      draft(migrate, %{model: "gpt-4.1"})

      assert [%{assistant_id: assistant_id, problems: problems}] =
               M.verify(org_ids: [organization_id])

      assert assistant_id == migrate.id
      assert problems == [:live_on_deprecated_model, :pii_guardrail_missing]

      assert {:ok, _report} = run!(organization_id)
      assert M.verify(org_ids: [organization_id]) == []
    end

    test "models overrides the default mapping", %{organization_id: organization_id} do
      assistant(organization_id, %{
        model: "gpt-5.6-luna",
        input_guardrails: [%{"type" => "pii_remover"}]
      })

      assert M.verify(org_ids: [organization_id]) == []

      assert [%{problems: [:live_on_deprecated_model]}] =
               M.verify(org_ids: [organization_id], models: %{"gpt-5.6-luna" => "gpt-6-luna"})
    end
  end
end
