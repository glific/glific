defmodule Glific.Assistants.VersionDeprecationTest do
  use Glific.DataCase

  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Assistants.VersionDeprecation
  alias Glific.Fixtures
  alias Glific.Repo

  test "stamping and clearing leave updated_at alone", %{organization_id: organization_id} do
    assistant = Fixtures.model_assistant_fixture(%{organization_id: organization_id})
    version_id = assistant.active_config_version_id
    before = Repo.get!(AssistantConfigVersion, version_id).updated_at

    assert [^version_id] = VersionDeprecation.deprecate_model(assistant.id, "gpt-4o", "r")
    stamped = Repo.get!(AssistantConfigVersion, version_id)
    assert %{deprecation_reason: "r", updated_at: ^before} = stamped

    assert 1 = VersionDeprecation.clear_ids([version_id])

    assert %{deprecated_at: nil, updated_at: ^before} =
             Repo.get!(AssistantConfigVersion, version_id)

    VersionDeprecation.deprecate_model(assistant.id, "gpt-4o", "r")
    assert 1 = VersionDeprecation.clear_reason(assistant.id, "r")
    assert %{updated_at: ^before} = Repo.get!(AssistantConfigVersion, version_id)
  end
end
