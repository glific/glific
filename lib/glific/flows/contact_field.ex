defmodule Glific.Flows.ContactField do
  @moduledoc """
  Since many of the functions set/update fields in contact and related tables, lets
  centralize all the code here for now
  """
  import Ecto.Query
  import Ecto.Changeset

  alias Glific.{
    Contacts,
    Contacts.Contact,
    Contacts.ContactHistory,
    Contacts.ContactsField,
    Flows.FlowContext,
    Flows.MessageVarParser,
    Groups.WAGroup,
    Groups.WAGroups,
    Profiles,
    Repo
  }

  @doc """
  Add a field {key, value} to a contact. For now, all preferences are stored under the
  settings map, with a sub-map of preferences. We expect to get more clarity on this soon
  """
  @spec add_contact_field(FlowContext.t(), String.t(), String.t(), String.t(), String.t()) ::
          FlowContext.t()
  def add_contact_field(context, field, label, value, type) do
    contact = do_add_contact_field(context.contact, field, label, value, type, context.channel)

    Map.put(context, :contact, contact)
  end

  @doc """
  Add new field to wa_group
  """
  @spec add_wa_group_field(FlowContext.t(), String.t(), String.t(), String.t(), String.t()) ::
          FlowContext.t()
  def add_wa_group_field(context, field, label, value, type) do
    wa_group = do_add_wa_group_field(context.wa_group, field, label, value, type)

    Map.put(context, :wa_group, wa_group)
  end

  @doc """
  Add contact field taking contact as parameter. We should change the name of this function for the consistency
  """
  @spec do_add_contact_field(Contact.t(), String.t(), String.t(), any(), String.t(), atom()) ::
          Contact.t()
  def do_add_contact_field(contact, field, label, value, type \\ "string", channel \\ :whatsapp) do
    contact_fields =
      if is_nil(contact.fields),
        do: %{},
        else: contact.fields

    fields =
      contact_fields
      |> Map.put(String.trim(field), %{
        value: value,
        label: label,
        type: type,
        inserted_at: DateTime.utc_now()
      })

    {:ok, contact} =
      Contacts.update_contact(
        contact,
        %{fields: fields}
      )

    # update profile fields if active profile is set for a contact
    maybe_update_profile_field(contact, fields)

    insert_contacts_field_if_missing(%{
      shortcode: field,
      name: label,
      organization_id: contact.organization_id,
      scope: :contact
    })

    {:ok, _} =
      Contacts.capture_history(contact, :contact_fields_updated, %{
        channel: channel,
        event_meta: %{
          field: %{
            data: field,
            label: label,
            value: value,
            old_value: get_in(contact_fields, [field]),
            new_value: value
          }
        },
        event_label: "Value for #{label} is updated to #{value}"
      })

    contact
  end

  @doc """
  Add several fields to a contact in one pass.
  """
  @spec add_contact_fields(FlowContext.t(), [map()]) :: FlowContext.t()
  def add_contact_fields(context, entries) do
    contact = do_add_contact_fields(context.contact, entries, context.channel)

    Map.put(context, :contact, contact)
  end

  @doc """
  Bulk counterpart of do_add_contact_field/6, taking a list of
  `%{key: _, label: _, value: _}` entries.
  """
  @spec do_add_contact_fields(Contact.t(), [map()], atom()) :: Contact.t()
  def do_add_contact_fields(contact, entries, channel \\ :whatsapp)

  def do_add_contact_fields(contact, [], _channel), do: contact

  def do_add_contact_fields(contact, entries, channel) do
    now = DateTime.utc_now()
    previous_fields = contact.fields || %{}
    entries = dedupe_entries(entries)

    fields = Map.merge(previous_fields, build_fields(entries, now))

    {:ok, contact} = Contacts.update_contact(contact, %{fields: fields})

    maybe_update_profile_field(contact, fields)
    upsert_field_registry(entries, contact.organization_id, now)
    insert_field_histories(entries, previous_fields, contact, channel, now)

    contact
  end

  @spec dedupe_entries([map()]) :: [map()]
  defp dedupe_entries(entries) do
    entries
    |> Enum.map(&Map.put(&1, :key, String.trim(&1.key)))
    |> Enum.reverse()
    |> Enum.uniq_by(& &1.key)
    |> Enum.reverse()
  end

  @spec build_fields([map()], DateTime.t()) :: map()
  defp build_fields(entries, now) do
    Map.new(entries, fn entry ->
      {entry.key,
       %{
         value: entry.value,
         label: entry.label,
         type: Map.get(entry, :type, "string"),
         inserted_at: now
       }}
    end)
  end

  # on_conflict: :nothing covers both unique indexes on contacts_fields, so an
  # existing definition is left alone rather than being relabelled - a label change
  # here would rewrite that field's label on every contact in the org.
  @spec upsert_field_registry([map()], non_neg_integer(), DateTime.t()) :: :ok
  defp upsert_field_registry(entries, organization_id, now) do
    now = DateTime.truncate(now, :second)

    rows =
      Enum.map(
        entries,
        &%{
          name: &1.label,
          shortcode: Glific.string_snake_case(&1.key),
          value_type: :text,
          scope: :contact,
          organization_id: organization_id,
          inserted_at: now,
          updated_at: now
        }
      )

    Repo.insert_all(ContactsField, rows, on_conflict: :nothing)
    :ok
  end

  @spec insert_field_histories([map()], map(), Contact.t(), atom(), DateTime.t()) :: :ok
  defp insert_field_histories(entries, previous_fields, contact, channel, now) do
    rows =
      Enum.map(
        entries,
        &%{
          contact_id: contact.id,
          organization_id: contact.organization_id,
          event_type: "contact_fields_updated",
          event_label: "Value for #{&1.label} is updated to #{&1.value}",
          event_datetime: DateTime.truncate(now, :second),
          channel: channel,
          event_meta: %{
            field: %{
              data: &1.key,
              label: &1.label,
              value: &1.value,
              old_value: Map.get(previous_fields, &1.key),
              new_value: &1.value
            }
          },
          inserted_at: now,
          updated_at: now
        }
      )

    Repo.insert_all(ContactHistory, rows)
    :ok
  end

  @doc """
  Reset the fields for a contact.
  """
  @spec reset_contact_fields(FlowContext.t()) :: FlowContext.t()
  def reset_contact_fields(context) do
    {:ok, contact} =
      Contacts.update_contact(
        context.contact,
        %{fields: %{}}
      )

    {:ok, _} =
      Contacts.capture_history(contact, :contact_fields_reset, %{
        channel: context.channel,
        event_label: "All contact fields are reset"
      })

    Map.put(context, :contact, contact)
  end

  @doc """
    parse contact fields values with check if it has
  """
  @spec parse_contact_field_value(FlowContext.t(), String.t()) :: String.t()
  def parse_contact_field_value(context, value) do
    message_vars = FlowContext.get_vars_to_parse(context)

    value
    |> MessageVarParser.parse(message_vars)
    |> Glific.execute_eex()
  end

  @doc """
  list contacts fields.
  """
  @spec list_contacts_fields(map()) :: [ContactsField.t()]
  def list_contacts_fields(args) do
    Repo.list_filter(args, ContactsField, &Repo.opts_with_inserted_at/2, &filter_with/2)
    |> Enum.map(fn contacts_field ->
      add_variable_field(contacts_field)
    end)
  end

  @spec add_variable_field(ContactsField.t()) :: map()
  defp add_variable_field(%{scope: :wa_group} = contacts_field) do
    contacts_field
    |> Map.put(:variable, "@wa_group.fields.#{contacts_field.shortcode}")
  end

  defp add_variable_field(contacts_field) do
    contacts_field
    |> Map.put(:variable, "@contact.fields.#{contacts_field.shortcode}")
  end

  @doc """
  Return the count of contacts_fields, using the same filter as list_contacts_fields
  """
  @spec count_contacts_fields(map()) :: integer
  def count_contacts_fields(args),
    do: Repo.count_filter(args, ContactsField, &filter_with/2)

  @doc """
  Create contact field
  """
  @spec create_contact_field(map()) :: {:ok, ContactsField.t()} | {:error, Ecto.Changeset.t()}
  def create_contact_field(attrs) do
    with {:ok, contacts_field} <-
           %ContactsField{}
           |> ContactsField.changeset(attrs)
           |> Repo.insert() do
      contacts_field = add_variable_field(contacts_field)
      {:ok, contacts_field}
    end
  end

  @doc """
  Create or update contact field
  """
  @spec maybe_create_contact_field(map()) ::
          {:ok, ContactsField.t()} | {:error, Ecto.Changeset.t()}
  def maybe_create_contact_field(attrs) do
    case Repo.get_by(ContactsField, %{shortcode: attrs.shortcode, scope: attrs.scope},
           organization_id: attrs.organization_id
         ) do
      nil ->
        create_contact_field(attrs)

      contact_field ->
        update_contacts_field(contact_field, attrs)
    end
  end

  # Flow runs only register a missing field. A label change on an existing field is an
  # admin rename (update_contacts_field/2), which rewrites the label on every record.
  @spec insert_contacts_field_if_missing(map()) :: :ok
  defp insert_contacts_field_if_missing(attrs) do
    %ContactsField{}
    |> ContactsField.changeset(attrs)
    |> Repo.insert(on_conflict: :nothing)

    :ok
  end

  @doc """
  Update profile field if there is an active profile id set
  """
  @spec maybe_update_profile_field(Contact.t(), map()) ::
          Contact.t()
  def maybe_update_profile_field(%{active_profile_id: active_profile_id} = contact, fields)
      when is_integer(active_profile_id) do
    with {:ok, profile} <- Repo.fetch_by(Profiles.Profile, %{id: active_profile_id}) do
      Profiles.update_profile(profile, %{fields: fields})
    end

    contact
  end

  @spec maybe_update_profile_field(Contact.t(), map()) ::
          Contact.t()
  def maybe_update_profile_field(contact, _fields), do: contact

  @doc """
  Updates a contact field.

  ## Examples

      iex> update_contacts_field(contacts_field, %{field: new_value})
      {:ok, %ContactsField{}}

      iex> update_contacts_field(contacts_field, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  @spec update_contacts_field(ContactsField.t(), map()) ::
          {:ok, ContactsField.t()} | {:error, Ecto.Changeset.t()}
  def update_contacts_field(%ContactsField{} = contacts_field, attrs) do
    changeset =
      contacts_field
      |> ContactsField.changeset(attrs)

    # first updating in contacts field to verify that it has unique shortcode
    with {:ok, updated_field} <- Repo.update(changeset) do
      shortcode = get_change(changeset, :shortcode)
      label = get_change(changeset, :name)

      update_field_label_shortcode(
        contacts_field,
        shortcode,
        label,
        attrs.organization_id
      )

      {:ok, updated_field}
    end
  end

  @doc """
  Merges two Contact fields by updating the old field with new field
  """
  @spec merge_contacts_fields(ContactsField.t(), map()) ::
          {:ok, ContactsField.t()} | {:error, Ecto.Changeset.t()}
  def merge_contacts_fields(%ContactsField{} = contacts_field, attrs) do
    changeset =
      contacts_field
      |> ContactsField.changeset(attrs)

    shortcode = get_change(changeset, :shortcode)
    label = get_change(changeset, :name)

    # replacing old field with new field where new field is not present
    update_field_label_shortcode(
      contacts_field,
      shortcode,
      label,
      attrs.organization_id
    )

    # delete the old field if both old and new field is there
    delete_prev_field(contacts_field, shortcode, attrs.organization_id)
    # delete the old field from the contacts_fields table
    delete_contacts_field(contacts_field)
  end

  @doc """
  Deletes a contact field, optionally deletes the associated with the contact field

  ## Examples

      iex> delete_contacts_field(contacts_field)
      {:ok, %ContactsField{}}

      iex> delete_contacts_field(contacts_field)
      {:error, %Ecto.Changeset{}}

  """
  @spec delete_contacts_field(ContactsField.t(), boolean()) ::
          {:ok, ContactsField.t()} | {:error, Ecto.Changeset.t()}
  def delete_contacts_field(%ContactsField{} = contacts_field, delete_assoc \\ false) do
    if delete_assoc,
      do: delete_associated_contacts_field(contacts_field, contacts_field.organization_id)

    contacts_field
    |> ContactsField.changeset(%{})
    |> Repo.delete()
  end

  @doc """
  Delete data associated with the given field in the contacts table
  """
  @spec delete_associated_contacts_field(ContactsField.t(), non_neg_integer()) :: tuple()
  def delete_associated_contacts_field(contacts_field, organization_id) do
    schema = get_schema_by_scope(contacts_field.scope)

    query =
      from(c in schema,
        where: c.organization_id == ^organization_id,
        update: [set: [fields: fragment("fields - ?", ^contacts_field.shortcode)]]
      )

    Repo.update_all(query, [])
  end

  @doc """
  Update contacts_field label or shortcode in the contacts table
  """
  @spec update_field_label_shortcode(ContactsField.t(), String.t(), String.t(), non_neg_integer()) ::
          :error | tuple()
  def update_field_label_shortcode(_, nil, nil, _), do: :error

  def update_field_label_shortcode(
        %{shortcode: prev_shortcode} = contacts_field,
        nil,
        label,
        organization_id
      ) do
    schema = get_schema_by_scope(contacts_field.scope)

    # only update the label
    query =
      from(c in schema,
        where:
          c.organization_id == ^organization_id and
            not is_nil(fragment("fields->?", type(^prev_shortcode, :string))),
        update: [
          set: [
            fields:
              fragment(
                "jsonb_set(fields, array[?::text, 'label'], to_jsonb(?))",
                ^prev_shortcode,
                type(^label, :string)
              )
          ]
        ]
      )

    Repo.update_all(query, [])
  end

  def update_field_label_shortcode(
        %{shortcode: prev_shortcode} = contacts_field,
        shortcode,
        nil,
        organization_id
      ) do
    # only update the shortcode
    shortcode = Glific.string_snake_case(shortcode)

    schema = get_schema_by_scope(contacts_field.scope)

    query =
      from(c in schema,
        where:
          c.organization_id == ^organization_id and
            not is_nil(fragment("fields->?", type(^prev_shortcode, :string))) and
            is_nil(fragment("fields->?", type(^shortcode, :string))),
        update: [
          set: [
            fields:
              fragment(
                "(fields || jsonb_build_object(?, fields->?)) - ?",
                type(^shortcode, :string),
                type(^prev_shortcode, :string),
                type(^prev_shortcode, :string)
              )
          ]
        ]
      )

    Repo.update_all(query, [])
  end

  def update_field_label_shortcode(
        %{shortcode: prev_shortcode} = contacts_field,
        shortcode,
        label,
        organization_id
      ) do
    # update shortcode and label
    shortcode = Glific.string_snake_case(shortcode)

    schema = get_schema_by_scope(contacts_field.scope)

    query =
      from(c in schema,
        where:
          c.organization_id == ^organization_id and
            not is_nil(fragment("fields->?", type(^prev_shortcode, :string))) and
            is_nil(fragment("fields->?", type(^shortcode, :string))),
        update: [
          set: [
            fields:
              fragment(
                "(fields || jsonb_build_object(?, fields->? || jsonb_build_object('label', ?))) - ?",
                type(^shortcode, :string),
                type(^prev_shortcode, :string),
                type(^label, :string),
                type(^prev_shortcode, :string)
              )
          ]
        ]
      )

    Repo.update_all(query, [])
  end

  @doc """
  When merging two contact fields, delete the previous field
  """
  @spec delete_prev_field(ContactsField.t(), String.t(), non_neg_integer()) :: any
  def delete_prev_field(%{shortcode: prev_shortcode} = contacts_field, shortcode, organization_id) do
    shortcode = Glific.string_snake_case(shortcode)

    schema = get_schema_by_scope(contacts_field.scope)

    query =
      from(c in schema,
        where:
          c.organization_id == ^organization_id and
            not is_nil(fragment("fields->?", type(^prev_shortcode, :string))) and
            not is_nil(fragment("fields->?", type(^shortcode, :string))),
        update: [
          set: [
            fields:
              fragment(
                "fields - ?",
                type(^prev_shortcode, :string)
              )
          ]
        ]
      )

    Repo.update_all(query, [])
  end

  @doc """
  Add wa_group field taking WAGroup as parameter
  """
  @spec do_add_wa_group_field(WAGroup.t(), String.t(), String.t(), any(), String.t()) ::
          WAGroup.t()
  def do_add_wa_group_field(wa_group, field, label, value, type \\ "string") do
    wa_group_fields =
      if is_nil(wa_group.fields),
        do: %{},
        else: wa_group.fields

    fields =
      wa_group_fields
      |> Map.put(String.trim(field), %{
        value: value,
        label: label,
        type: type,
        inserted_at: DateTime.utc_now()
      })

    {:ok, wa_group} =
      WAGroups.update_wa_group(
        wa_group,
        %{fields: fields}
      )

    insert_contacts_field_if_missing(%{
      shortcode: field,
      name: label,
      organization_id: wa_group.organization_id,
      scope: :wa_group
    })

    wa_group
  end

  @spec filter_with(Ecto.Queryable.t(), %{optional(atom()) => any}) :: Ecto.Queryable.t()
  defp filter_with(query, filter) do
    query = Repo.filter_with(query, filter)

    Enum.reduce(filter, query, fn
      {:scope, scope}, query ->
        from(q in query, where: q.scope == ^scope)

      _, query ->
        query
    end)
  end

  defp get_schema_by_scope(:wa_group), do: WAGroup
  defp get_schema_by_scope(:contact), do: Contact
end
