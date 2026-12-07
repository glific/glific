defmodule Glific.Repo.Migrations.AddDeprecationToAssistantConfigVersions do
  use Ecto.Migration

  def change do
    alter table(:assistant_config_versions) do
      add :deprecated_at, :utc_datetime_usec,
        comment: "When this version was marked deprecated, e.g. because its model is retiring"

      add :deprecation_reason, :text, comment: "Why this version was marked deprecated"
    end
  end
end
