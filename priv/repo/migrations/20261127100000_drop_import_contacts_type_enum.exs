defmodule Glific.Repo.Migrations.DropImportContactsTypeEnum do
  use Ecto.Migration

  def up do
    execute("DROP TYPE IF EXISTS import_contacts_type_enum")
  end

  def down do
    execute("CREATE TYPE import_contacts_type_enum AS ENUM ('file_path', 'url', 'data')")
  end
end
