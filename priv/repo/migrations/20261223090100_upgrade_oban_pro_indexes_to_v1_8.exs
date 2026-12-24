defmodule Glific.Repo.Migrations.UpgradeObanProIndexesToV1_8 do
  use Ecto.Migration

  # Indexes on the large oban_jobs table are built concurrently, which can't run in a transaction.
  @disable_migration_lock true
  @disable_ddl_transaction true

  def up, do: Oban.Pro.Migration.up(version: "1.8.0", only: :indexes, prefix: "global")

  def down, do: Oban.Pro.Migration.down(version: "1.7.0", only: :indexes, prefix: "global")
end
