defmodule Glific.Repo.Migrations.UpgradeObanProSchemasToV1_8 do
  use Ecto.Migration

  def up, do: Oban.Pro.Migration.up(version: "1.8.0", only: :schemas, prefix: "global")

  def down, do: Oban.Pro.Migration.down(version: "1.7.0", only: :schemas, prefix: "global")
end
