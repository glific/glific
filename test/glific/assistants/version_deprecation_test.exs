defmodule Glific.Assistants.VersionDeprecationTest do
  use Glific.DataCase

  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.VersionDeprecation
  alias Glific.Fixtures
  alias Glific.Repo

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

  test "stamping and clearing leave updated_at alone", %{organization_id: organization_id} do
    assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
    live_id = assistant.active_config_version_id
    version_id = draft(assistant).id
    before = Repo.get!(AssistantConfigVersion, version_id).updated_at

    assert [^version_id] = VersionDeprecation.deprecate_model(assistant.id, "gpt-4o", "r")
    stamped = Repo.get!(AssistantConfigVersion, version_id)
    assert %{deprecation_reason: "r", updated_at: ^before} = stamped
    assert %{deprecated_at: nil} = Repo.get!(AssistantConfigVersion, live_id)

    assert 1 = VersionDeprecation.clear_ids(assistant.id, [version_id], "r")

    assert %{deprecated_at: nil, updated_at: ^before} =
             Repo.get!(AssistantConfigVersion, version_id)

    other = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
    VersionDeprecation.deprecate_model(assistant.id, "gpt-4o", "r")
    assert 0 = VersionDeprecation.clear_ids(other.id, [version_id], "r")
  end

  test "clears only versions stamped with the given reason", %{organization_id: organization_id} do
    assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
    version_id = draft(assistant).id
    VersionDeprecation.deprecate_model(assistant.id, "gpt-4o", "r")

    assert 0 = VersionDeprecation.clear_ids(assistant.id, [version_id], "another run")
    assert 1 = VersionDeprecation.clear_ids(assistant.id, [version_id], "r")
  end
end
