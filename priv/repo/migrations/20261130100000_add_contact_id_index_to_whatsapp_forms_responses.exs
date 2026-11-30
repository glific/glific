defmodule Glific.Repo.Migrations.AddContactIdIndexToWhatsappFormsResponses do
  use Ecto.Migration

  # Deleting a contact cascades into whatsapp_forms_responses; without an index on contact_id
  # each delete runs a sequential scan of the table.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create_if_not_exists index(:whatsapp_forms_responses, [:contact_id], concurrently: true)
  end

  def down do
    drop_if_exists index(:whatsapp_forms_responses, [:contact_id], concurrently: true)
  end
end
