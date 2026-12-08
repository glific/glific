defmodule Glific.Assistants.CopyLiveVersionTest do
  use Glific.DataCase

  import Ecto.Query
  import Glific.AssistantModelHelpers

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Fixtures
  alias Glific.Repo

  setup %{organization_id: organization_id} do
    Fixtures.kaapi_credential_fixture(%{organization_id: organization_id})
    :ok
  end

  defp live_version_id(assistant), do: Repo.get!(Assistant, assistant.id).active_config_version_id

  defp versions(assistant),
    do: Repo.all(from(v in AssistantConfigVersion, where: v.assistant_id == ^assistant.id))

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
               Assistants.copy_live_version(assistant.id, %{model: "gpt-6-luna"})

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

      assert {:ok, %{to: to}} = Assistants.copy_live_version(assistant.id, %{model: "gpt-6-luna"})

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
               Assistants.copy_live_version(assistant.id, %{model: "gpt-6-luna"})

      assert to.input_guardrails == [%{"type" => "pii_remover"}]

      assert {:skip, :already_current} =
               Assistants.copy_live_version(assistant.id, %{model: "gpt-6-luna"})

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
               Assistants.copy_live_version(assistant.id, %{model: "gpt-4o"})

      assert to.settings == %{"temperature" => 0.4}
    end

    test "leaves the new version failed and live untouched when Kaapi rejects it",
         %{organization_id: organization_id} do
      mock_apis(post_status: 400)
      assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
      from_id = assistant.active_config_version_id

      assert {:error, %{reason: reason, failed_version_id: failed_id}} =
               Assistants.copy_live_version(assistant.id, %{model: "gpt-6-luna"})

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
               Assistants.copy_live_version(assistant.id, %{model: "gpt-9"})

      assert length(versions(assistant)) == 1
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
               Assistants.copy_live_version(no_live.id, %{model: "gpt-6-luna"})

      assert {:skip, :version_in_progress} =
               Assistants.copy_live_version(in_progress.id, %{model: "gpt-6-luna"})

      assert {:skip, :kaapi_uuid_missing} =
               Assistants.copy_live_version(no_uuid.id, %{model: "gpt-6-luna"})

      assert {:skip, :knowledge_base_not_ready} =
               Assistants.copy_live_version(kb_pending.id, %{model: "gpt-6-luna"})

      refute_received {:kaapi_body, _}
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
          organization_id: organization_id
        })

      assert {:error, :live_version_changed} =
               Assistants.repoint_live_version(assistant.id, other.id, from_id)

      assert {:ok, _assistant} = Assistants.repoint_live_version(assistant.id, from_id, other.id)
      assert live_version_id(assistant) == other.id
    end
  end
end
