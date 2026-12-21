defmodule Glific.Repo.Migrations.AddMonitorFieldsToLlmCalls do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    alter table(:llm_calls) do
      add :assistant_id, references(:assistants, on_delete: :nilify_all),
        comment: "Assistant that served the call, captured when the call was sent"

      add :assistant_config_version_id,
          references(:assistant_config_versions, on_delete: :nilify_all),
          comment: "Assistant config version that was active when the call was sent"

      add :latency, :integer,
        comment: "Milliseconds from sending the call to Kaapi to its callback"

      add :input_guardrail_triggered, :boolean,
        default: false,
        null: false,
        comment: "Whether any input guardrail validator returned FAIL"

      add :output_guardrail_triggered, :boolean,
        default: false,
        null: false,
        comment: "Whether any output guardrail validator returned FAIL"

      modify :inserted_at, :utc_datetime_usec, from: :utc_datetime
      modify :updated_at, :utc_datetime_usec, from: :utc_datetime
    end

    create index(:llm_calls, [:organization_id, :assistant_id, :inserted_at], concurrently: true)

    create index(:llm_calls, [:organization_id, :assistant_id, :conversation_id],
             concurrently: true
           )
  end
end
