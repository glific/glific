defmodule Glific.Repo.Migrations.AddMonitorIndexesToLlmCalls do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists index(:llm_calls, [:organization_id, :assistant_id, :inserted_at],
                           concurrently: true
                         )

    create_if_not_exists index(:llm_calls, [:organization_id, :assistant_id, :conversation_id],
                           concurrently: true
                         )
  end
end
