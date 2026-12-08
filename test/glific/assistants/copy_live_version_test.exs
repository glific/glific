defmodule Glific.Assistants.CopyLiveVersionTest do
  use Glific.DataCase

  import Ecto.Query
  import Glific.AssistantModelHelpers
  import Mock

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.KnowledgeBaseVersion
  alias Glific.Fixtures
  alias Glific.Repo
  alias Glific.ThirdParty.Kaapi

  setup %{organization_id: organization_id} do
    Fixtures.kaapi_credential_fixture(%{organization_id: organization_id})
    :ok
  end

  defp live_version_id(assistant), do: Repo.get!(Assistant, assistant.id).active_config_version_id

  defp versions(assistant),
    do: Repo.all(from(v in AssistantConfigVersion, where: v.assistant_id == ^assistant.id))

  defp copy(assistant, model) do
    live_id = Repo.get!(Assistant, assistant.id).active_config_version_id

    Assistants.copy_live_version(assistant.id, %{
      model: model,
      expected_live_version_id: live_id
    })
  end

  describe "copy_live_version/2" do
    test "copies the live version to the target model without a knowledge base",
         %{organization_id: organization_id} do
      mock_apis()

      assistant =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          settings: %{"temperature" => 0.4, "top_p" => 0.9},
          input_guardrails: [%{"type" => "topic_relevance"}]
        })

      from_id = assistant.active_config_version_id

      assert {:ok, %{from: from, to: to, pii_added: true, dropped_settings: dropped}} =
               copy(assistant, "gpt-6-luna")

      assert from.id == from_id
      assert dropped == ["temperature", "top_p"]
      assert to.model == "gpt-6-luna"
      assert to.status == :ready
      assert to.kaapi_version_number == 7
      assert to.major_version == from.major_version + 1
      assert to.minor_version == 0
      assert to.settings == %{"effort" => "low"}
      assert to.prompt == from.prompt
      assert to.input_guardrails == [%{"type" => "topic_relevance"}, %{"type" => "pii_remover"}]
      assert live_version_id(assistant) == to.id
      assert Repo.get!(AssistantConfigVersion, from_id).model == "gpt-4o"

      assert_received {:kaapi_body, %{"config_blob" => %{"completion" => %{"params" => params}}}}
      assert params["model"] == "gpt-6-luna"
      assert params["effort"] == "low"
      refute Map.has_key?(params, "temperature")
    end

    test "carries the knowledge base over", %{organization_id: organization_id} do
      mock_apis()

      assistant =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          knowledge_base_status: :completed
        })

      live =
        Repo.preload(
          Repo.get!(AssistantConfigVersion, assistant.active_config_version_id),
          :knowledge_base_versions
        )

      [knowledge_base_version] = live.knowledge_base_versions

      assert {:ok, %{to: to}} = copy(assistant, "gpt-6-luna")

      assert [linked] = Repo.preload(to, :knowledge_base_versions).knowledge_base_versions
      assert linked.id == knowledge_base_version.id

      assert_received {:kaapi_body, %{"config_blob" => %{"completion" => %{"params" => params}}}}
      assert params["knowledge_base_ids"] == [knowledge_base_version.llm_service_id]
    end

    test "adds the PII guardrail once", %{organization_id: organization_id} do
      mock_apis()

      assistant =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          input_guardrails: [%{"type" => "pii_remover"}]
        })

      assert {:ok, %{to: to, pii_added: false}} =
               copy(assistant, "gpt-6-luna")

      assert to.input_guardrails == [%{"type" => "pii_remover"}]

      assert {:skip, :already_current} =
               copy(assistant, "gpt-6-luna")

      assert length(versions(assistant)) == 2
    end

    test "keeps settings when only the PII guardrail is added", %{
      organization_id: organization_id
    } do
      mock_apis()

      assistant =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          settings: %{"temperature" => 0.4}
        })

      assert {:ok, %{to: to, pii_added: true, dropped_settings: []}} =
               copy(assistant, "gpt-4o")

      assert to.settings == %{"temperature" => 0.4}
    end

    test "leaves the new version failed and live untouched when Kaapi rejects it",
         %{organization_id: organization_id} do
      mock_apis(post_status: 400)
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      assert {:error, %{reason: reason, failed_version_id: failed_id}} =
               copy(assistant, "gpt-6-luna")

      assert is_binary(reason)
      failed = Repo.get!(AssistantConfigVersion, failed_id)
      assert failed.status == :failed
      assert failed.failure_reason =~ "Kaapi config version creation failed"
      assert live_version_id(assistant) == from_id
    end

    test "errors without creating a version when the target model has no Kaapi config",
         %{organization_id: organization_id} do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})

      assert {:error, %{reason: "Kaapi has no config for model gpt-9", failed_version_id: nil}} =
               copy(assistant, "gpt-9")

      assert length(versions(assistant)) == 1
    end

    test "refuses when live is no longer the planned version", %{organization_id: organization_id} do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})

      assert {:skip, :live_version_changed} =
               Assistants.copy_live_version(assistant.id, %{
                 model: "gpt-6-luna",
                 expected_live_version_id: assistant.active_config_version_id + 1
               })

      assert length(versions(assistant)) == 1
    end

    test "marks the copy failed and keeps live when Kaapi raises",
         %{organization_id: organization_id} do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      with_mock Kaapi, [:passthrough], create_config_version: fn _, _, _ -> raise "boom" end do
        assert {:error, %{reason: "boom", failed_version_id: failed_id}} =
                 copy(assistant, "gpt-6-luna")

        assert %{status: :failed} = Repo.get!(AssistantConfigVersion, failed_id)
      end

      assert live_version_id(assistant) == from_id
    end

    test "does not make live a copy that abandoned-copy recovery already failed",
         %{organization_id: organization_id} do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      with_mock Kaapi, [:passthrough],
        create_config_version: fn _, _, _ ->
          Repo.update_all(
            from(v in AssistantConfigVersion, where: v.status == :in_progress),
            set: [status: :failed]
          )

          {:ok, %{data: %{id: "x", version: 5}}}
        end do
        assert {:error, %{reason: "The copy was failed by abandoned-copy recovery" <> _}} =
                 copy(assistant, "gpt-6-luna")
      end

      assert live_version_id(assistant) == from_id

      assert [%{status: :failed, kaapi_version_number: 5}] =
               Enum.filter(versions(assistant), &(&1.id != from_id))
    end

    test "reports an insert failure without creating a version", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})

      with_mock AssistantConfigVersion, [:passthrough],
        changeset: fn version, attrs ->
          changeset = passthrough([version, attrs])

          if version.__meta__.state == :built,
            do: Ecto.Changeset.add_error(changeset, :model, "rejected"),
            else: changeset
        end do
        assert {:error, %{failed_version_id: nil}} = copy(assistant, "gpt-6-luna")
      end

      assert length(versions(assistant)) == 1
    end

    test "fails the copy when Kaapi returns no version number", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      with_mock Kaapi, [:passthrough],
        create_config_version: fn _, _, _ -> {:ok, %{data: %{id: "x", version: nil}}} end do
        assert {:error,
                %{reason: "Kaapi returned no version number", failed_version_id: failed_id}} =
                 copy(assistant, "gpt-6-luna")

        assert %{status: :failed, kaapi_version_number: nil} =
                 Repo.get!(AssistantConfigVersion, failed_id)
      end

      assert live_version_id(assistant) == from_id
    end

    test "leaves a concurrent live change alone and keeps the new copy", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})

      moved =
        Fixtures.assistant_config_version_fixture(%{
          assistant_id: assistant.id,
          organization_id: organization_id,
          kaapi_version_number: 4
        })

      with_mock Kaapi, [:passthrough],
        create_config_version: fn _, _, _ ->
          Repo.update_all(from(a in Assistant, where: a.id == ^assistant.id),
            set: [active_config_version_id: moved.id]
          )

          {:ok, %{data: %{id: "x", version: 5}}}
        end do
        assert {:skip, :live_version_changed, copy_id} = copy(assistant, "gpt-6-luna")
        assert %{status: :ready} = Repo.get!(AssistantConfigVersion, copy_id)
      end

      assert live_version_id(assistant) == moved.id
    end

    test "carries only the first knowledge base in both the link and Kaapi",
         %{organization_id: organization_id} do
      mock_apis()

      assistant =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          knowledge_base_status: :completed
        })

      second =
        Fixtures.knowledge_base_version_fixture(%{
          organization_id: organization_id,
          kaapi_job_id: "job-second"
        })

      now = DateTime.truncate(DateTime.utc_now(), :second)

      Repo.insert_all("assistant_config_version_knowledge_base_versions", [
        %{
          assistant_config_version_id: assistant.active_config_version_id,
          knowledge_base_version_id: second.id,
          organization_id: organization_id,
          inserted_at: now,
          updated_at: now
        }
      ])

      assert {:ok, %{to: to}} = copy(assistant, "gpt-6-luna")
      assert_received {:kaapi_body, %{"config_blob" => %{"completion" => %{"params" => params}}}}
      linked = hd(Repo.preload(to, :knowledge_base_versions).knowledge_base_versions)
      assert params["knowledge_base_ids"] == [linked.llm_service_id]
      assert length(Repo.preload(to, :knowledge_base_versions).knowledge_base_versions) == 1
    end

    test "skips an assistant that cannot be copied", %{organization_id: organization_id} do
      mock_apis()

      no_live = Fixtures.assistant_fixture(%{organization_id: organization_id})

      in_progress = Fixtures.model_assistant_fixture(%{organization_id: organization_id})

      Fixtures.assistant_config_version_fixture(%{
        assistant_id: in_progress.id,
        organization_id: organization_id,
        status: :in_progress
      })

      no_uuid =
        Fixtures.model_assistant_fixture(%{organization_id: organization_id, kaapi_uuid: nil})

      kb_pending =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          knowledge_base_status: :in_progress
        })

      assert {:skip, :no_live_version} =
               copy(no_live, "gpt-6-luna")

      assert {:skip, :version_in_progress} =
               copy(in_progress, "gpt-6-luna")

      assert {:skip, :kaapi_uuid_missing} =
               copy(no_uuid, "gpt-6-luna")

      assert {:skip, :knowledge_base_not_ready} =
               copy(kb_pending, "gpt-6-luna")

      refute_received {:kaapi_body, _}
    end

    test "skips an assistant whose knowledge base is legacy", %{organization_id: organization_id} do
      mock_apis()

      legacy =
        Fixtures.model_assistant_fixture(%{
          organization_id: organization_id,
          knowledge_base_status: :completed
        })

      Repo.update_all(KnowledgeBaseVersion, set: [kaapi_job_id: nil])
      assert {:skip, :legacy_knowledge_base} = copy(legacy, "gpt-6-luna")
    end
  end

  describe "preview_copy/2" do
    test "reports pii and dropped settings without writing", %{organization_id: organization_id} do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})

      preloaded =
        Repo.preload(assistant, [
          :config_versions,
          active_config_version: :knowledge_base_versions
        ])

      assert {:ok, %{pii_added: true, dropped_settings: ["temperature"]}} =
               Assistants.preview_copy(preloaded, "gpt-6-luna")

      assert {:ok, %{pii_added: true, dropped_settings: []}} =
               Assistants.preview_copy(preloaded, "gpt-4o")

      assert {:error, "Kaapi has no config for model gpt-9"} =
               Assistants.preview_copy(preloaded, "gpt-9")

      assert length(versions(assistant)) == 1
    end
  end

  describe "repoint_live_version/3" do
    test "only moves the pointer while live is the expected version",
         %{organization_id: organization_id} do
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      other =
        Fixtures.assistant_config_version_fixture(%{
          assistant_id: assistant.id,
          organization_id: organization_id,
          kaapi_version_number: 9
        })

      assert {:error, :live_version_changed} =
               Assistants.repoint_live_version(assistant.id, other.id, from_id)

      assert {:ok, _assistant} = Assistants.repoint_live_version(assistant.id, from_id, other.id)
      assert live_version_id(assistant) == other.id
    end

    test "refuses a target that is not a ready Kaapi version of the assistant",
         %{organization_id: organization_id} do
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      other_assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      unready =
        Fixtures.assistant_config_version_fixture(%{
          assistant_id: assistant.id,
          organization_id: organization_id,
          status: :in_progress
        })

      no_number =
        Fixtures.assistant_config_version_fixture(%{
          assistant_id: assistant.id,
          organization_id: organization_id
        })

      assert {:error, "Target version is not ready in Kaapi"} =
               Assistants.repoint_live_version(assistant.id, from_id, unready.id)

      assert {:error, "Target version is not ready in Kaapi"} =
               Assistants.repoint_live_version(assistant.id, from_id, no_number.id)

      assert {:error, _} =
               Assistants.repoint_live_version(
                 assistant.id,
                 from_id,
                 other_assistant.active_config_version_id
               )

      assert live_version_id(assistant) == from_id
    end
  end

  describe "registration connection" do
    test "holds the registration checkout past the default timeout", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      test_pid = self()

      with_mock Repo, [:passthrough],
        checkout: fn fun, opts ->
          send(test_pid, {:checkout_opts, opts})
          passthrough([fun, opts])
        end do
        assert {:ok, _} = copy(assistant, "gpt-6-luna")
        assert_received {:checkout_opts, opts}
        assert {:ok, timeout} = Keyword.fetch(opts, :timeout)
        assert is_integer(timeout) and timeout > 15_000

        busy =
          Fixtures.assistant_config_version_fixture(%{
            assistant_id: assistant.id,
            organization_id: organization_id,
            status: :in_progress
          })

        assert :failed = Assistants.fail_copy_unless_registering(busy.id, "x")
        assert_received {:checkout_opts, opts}
        assert {:ok, timeout} = Keyword.fetch(opts, :timeout)
        assert is_integer(timeout) and timeout > 15_000
      end
    end

    test "fails the copy on a fresh connection when the checkout is lost", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      with_mock Repo, [:passthrough],
        checkout: fn _fun, _opts -> raise DBConnection.ConnectionError, "connection is closed" end do
        assert {:error, %{reason: "connection is closed", failed_version_id: failed_id}} =
                 copy(assistant, "gpt-6-luna")

        assert failed_id
      end

      assert %{status: :failed} =
               Repo.get!(AssistantConfigVersion, Enum.max_by(versions(assistant), & &1.id).id)

      assert live_version_id(assistant) == from_id
    end
  end

  describe "registration under the lock" do
    test "does not call Kaapi for a copy that left the in-progress state before the lock", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      with_mock Repo, [:passthrough],
        checkout: fn fun, opts ->
          # Run in another process: a mocked module cannot be re-entered before passthrough/1.
          Task.await(
            Task.async(fn ->
              from(v in AssistantConfigVersion,
                where: v.assistant_id == ^assistant.id and v.status == :in_progress
              )
              |> Repo.update_all([set: [status: :failed, failure_reason: "abandoned"]],
                skip_organization_id: true
              )
            end)
          )

          passthrough([fun, opts])
        end do
        assert {:error, %{reason: "The copied version is no longer in progress"}} =
                 copy(assistant, "gpt-6-luna")
      end

      refute_received {:kaapi_body, _body}
      assert live_version_id(assistant) == from_id
    end

    test "reports a copy that went live as migrated when the lock release fails", %{
      organization_id: organization_id
    } do
      mock_apis()
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      with_mock Repo, [:passthrough],
        checkout: fn fun, opts ->
          passthrough([fun, opts])
          raise DBConnection.ConnectionError, "connection is closed"
        end do
        assert {:ok, %{from: from, to: to}} = copy(assistant, "gpt-6-luna")
        assert from.id == from_id
        assert to.status == :ready
        assert live_version_id(assistant) == to.id
      end
    end
  end

  describe "repoint_live_version/3 evaluation summary and target checks" do
    defp ready_version(assistant, attrs \\ %{}) do
      Fixtures.assistant_config_version_fixture(
        Map.merge(
          %{
            assistant_id: assistant.id,
            organization_id: assistant.organization_id,
            model: "gpt-6-luna",
            kaapi_version_number: 5
          },
          attrs
        )
      )
    end

    defp completed_evaluation(version) do
      Fixtures.ai_evaluation_fixture(%{
        organization_id: version.organization_id,
        assistant_config_version_id: version.id,
        status: :completed
      })
    end

    test "returns the updated row and picks up an evaluation that completed before the move", %{
      organization_id: organization_id
    } do
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      target = ready_version(assistant)
      evaluation = completed_evaluation(target)

      assert {:ok, %Assistant{} = updated} =
               Assistants.repoint_live_version(
                 assistant.id,
                 assistant.active_config_version_id,
                 target.id
               )

      assert updated.active_config_version_id == target.id
      assert updated.last_evaluation_run_id == evaluation.id
    end

    test "an evaluation that completes after the move still updates the summary", %{
      organization_id: organization_id
    } do
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      target = ready_version(assistant)

      assert {:ok, %Assistant{last_evaluation_run_id: nil}} =
               Assistants.repoint_live_version(
                 assistant.id,
                 assistant.active_config_version_id,
                 target.id
               )

      evaluation = completed_evaluation(target)
      Assistants.set_last_evaluation_run(target.id, evaluation.id)

      assert Repo.get!(Assistant, assistant.id).last_evaluation_run_id == evaluation.id
    end

    test "refuses a deprecated target and a moved pointer", %{organization_id: organization_id} do
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      stamped =
        ready_version(assistant, %{deprecated_at: DateTime.utc_now(), deprecation_reason: "r"})

      target = ready_version(assistant)

      assert {:error, "A deprecated version cannot be set as live"} =
               Assistants.repoint_live_version(assistant.id, from_id, stamped.id)

      assert {:error, :live_version_changed} =
               Assistants.repoint_live_version(assistant.id, target.id, target.id)

      assert live_version_id(assistant) == from_id
    end
  end
end
