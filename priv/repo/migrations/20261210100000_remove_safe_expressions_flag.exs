defmodule Glific.Repo.Migrations.RemoveSafeExpressionsFlag do
  use Ecto.Migration

  def up do
    execute("DELETE FROM global.fun_with_flags_toggles WHERE flag_name = 'safe_expressions'")
  end

  def down, do: :ok
end
