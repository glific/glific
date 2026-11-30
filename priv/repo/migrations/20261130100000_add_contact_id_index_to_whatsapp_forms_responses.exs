defmodule Glific.Repo.Migrations.AddContactIdIndexToWhatsappFormsResponses do
  use Ecto.Migration

  # Deleting a contact cascades into whatsapp_forms_responses; without an index on contact_id
  # each delete runs a sequential scan of the table.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index_name "whatsapp_forms_responses_contact_id_index"

  def up do
    # A failed concurrent build leaves an invalid index behind, which create_if_not_exists
    # would accept by name on the retry, so drop it and build again.
    if invalid_index?() do
      execute("DROP INDEX CONCURRENTLY IF EXISTS #{@index_name}")
    end

    create_if_not_exists index(:whatsapp_forms_responses, [:contact_id],
                           name: @index_name,
                           concurrently: true
                         )
  end

  def down do
    drop_if_exists index(:whatsapp_forms_responses, [:contact_id],
                     name: @index_name,
                     concurrently: true
                   )
  end

  defp invalid_index? do
    %{rows: rows} =
      repo().query!(
        """
        SELECT 1 FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname = $1 AND NOT i.indisvalid
        """,
        [@index_name]
      )

    rows != []
  end
end
