defmodule Glific.WAGroup.WAMessage do
  @moduledoc """
  The schema for a message sent or received within a WhatsApp group (as opposed to
  `Glific.Messages.Message`, which covers 1:1 conversations) — content, poll/reaction
  data, delivery status, and links to the `WAGroup`, contact, and managed phone involved.
  """
  use Ecto.Schema
  alias Glific.Contacts.Location
  alias __MODULE__

  alias Glific.{
    Contacts.Contact,
    Flows.MessageBroadcast,
    Groups.Group,
    Groups.WAGroup,
    Messages.MessageMedia,
    Partners.Organization,
    WAGroup.WAManagedPhone,
    WAGroup.WAMessage,
    WAGroup.WaPoll,
    WAGroup.WaReaction
  }

  alias Glific.Enums.{MessageFlow, MessageStatus, MessageType}

  import Ecto.Changeset

  @type t() :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: non_neg_integer | nil,
          uuid: Ecto.UUID.t() | nil,
          type: String.t() | atom() | nil,
          flow: String.t() | nil,
          status: String.t() | nil,
          body: String.t() | nil,
          bsp_status: String.t() | nil,
          bsp_id: String.t() | nil,
          whatsapp_key_id: String.t() | nil,
          errors: map() | nil,
          message_number: integer(),
          contact_id: non_neg_integer | nil,
          contact: Contact.t() | Ecto.Association.NotLoaded.t() | nil,
          group_id: non_neg_integer | nil,
          group: Group.t() | Ecto.Association.NotLoaded.t() | nil,
          wa_group_id: non_neg_integer | nil,
          wa_group: WAGroup.t() | Ecto.Association.NotLoaded.t() | nil,
          media_id: non_neg_integer | nil,
          media: MessageMedia.t() | Ecto.Association.NotLoaded.t() | nil,
          location: Location.t() | Ecto.Association.NotLoaded.t() | nil,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          context_id: String.t() | nil,
          context_message_id: non_neg_integer | nil,
          context_message: WAMessage.t() | Ecto.Association.NotLoaded.t() | nil,
          message_broadcast_id: non_neg_integer | nil,
          message_broadcast: MessageBroadcast.t() | Ecto.Association.NotLoaded.t() | nil,
          wa_managed_phone_id: non_neg_integer | nil,
          wa_managed_phone: WAManagedPhone.t() | Ecto.Association.NotLoaded.t() | nil,
          poll_content: map() | nil,
          poll_id: non_neg_integer() | nil,
          poll: WaPoll.t() | Ecto.Association.NotLoaded.t() | nil,
          send_at: :utc_datetime | nil,
          sent_at: :utc_datetime | nil,
          is_dm: :boolean | nil,
          flow_label: String.t() | nil,
          inserted_at: :utc_datetime_usec | nil,
          updated_at: :utc_datetime_usec | nil
        }

  @required_fields [
    :type,
    :flow,
    :contact_id,
    :organization_id,
    :bsp_status
  ]
  @optional_fields [
    :body,
    :bsp_id,
    :wa_managed_phone_id,
    :group_id,
    :wa_group_id,
    :uuid,
    :status,
    :context_id,
    :context_message_id,
    :message_broadcast_id,
    :errors,
    :media_id,
    :send_at,
    :sent_at,
    :is_dm,
    :flow_label,
    :poll_content,
    :poll_id,
    :whatsapp_key_id
  ]

  schema "wa_messages" do
    field(:uuid, Ecto.UUID)
    field(:body, :string)
    field(:type, MessageType)
    field(:flow, MessageFlow)
    field(:status, MessageStatus)
    field(:bsp_status, MessageStatus)
    field(:errors, :map)
    field(:message_number, :integer, default: 0, read_after_writes: true)
    field(:send_at, :utc_datetime)
    field(:sent_at, :utc_datetime)
    field(:context_id, :string)
    field(:bsp_id, :string)
    field(:whatsapp_key_id, :string)
    field(:is_dm, :boolean)
    field(:flow_label, :string)
    field(:poll_content, :map, default: %{})
    belongs_to(:contact, Contact)
    belongs_to(:wa_managed_phone, WAManagedPhone)
    belongs_to(:media, MessageMedia)
    belongs_to(:group, Group)
    belongs_to(:wa_group, WAGroup)
    belongs_to(:organization, Organization)
    belongs_to(:message_broadcast, MessageBroadcast, foreign_key: :message_broadcast_id)
    belongs_to(:context_message, WAMessage, foreign_key: :context_message_id)
    belongs_to(:poll, WaPoll)
    has_one(:location, Location)
    has_many(:reactions, WaReaction)
    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Convert message structure to map
  """
  @spec to_minimal_map(WAMessage.t()) :: map()
  def to_minimal_map(message) do
    message
    |> Map.take([:id | @required_fields ++ @optional_fields])
    |> Map.put(:source_url, source_url(message))
  end

  @spec source_url(WAMessage.t()) :: String.t()
  defp source_url(message),
    do:
      if(!message.media || match?(%Ecto.Association.NotLoaded{}, message.media),
        do: nil,
        else: message.media.source_url
      )

  @doc """
  Standard changeset pattern we use for all data types
  """
  @spec changeset(WAMessage.t(), map()) :: Ecto.Changeset.t()
  def changeset(message, attrs) do
    message
    |> cast(attrs, @required_fields ++ @optional_fields, empty_values: [[], nil])
    |> validate_required(@required_fields)
    |> validate_media(message)
    |> put_whatsapp_key_id()
  end

  @doc """
  Masks the phone numbers of the voters stored in a poll's content.

  ## Examples

      iex> Glific.WAGroup.WAMessage.mask_poll_voters(%{"options" => [%{"name" => "Yes", "voters" => ["919876543210"]}]})
      %{"options" => [%{"name" => "Yes", "voters" => ["9198765*****"]}]}

      iex> Glific.WAGroup.WAMessage.mask_poll_voters(%{})
      %{}
  """
  @spec mask_poll_voters(map() | nil) :: map() | nil
  def mask_poll_voters(%{"options" => options} = poll_content) when is_list(options),
    do: Map.put(poll_content, "options", Enum.map(options, &mask_option_voters/1))

  def mask_poll_voters(poll_content), do: poll_content

  @spec mask_option_voters(any()) :: any()
  defp mask_option_voters(%{"voters" => voters} = option) when is_list(voters),
    do: Map.put(option, "voters", Enum.map(voters, &mask_voter/1))

  defp mask_option_voters(option), do: option

  # voters saved before the refresh stored bare numbers may still carry a "@c.us" suffix
  @spec mask_voter(any()) :: String.t() | nil
  defp mask_voter(voter) when is_binary(voter) do
    [phone | domain] = String.split(voter, "@", parts: 2)
    Enum.join([Glific.mask_phone_number(phone) | domain], "@")
  end

  defp mask_voter(_voter), do: nil

  @doc """
  Extracts the key id from a WhatsApp message id, or nil when the id is not in WhatsApp form.

  ## Examples

      iex> Glific.WAGroup.WAMessage.whatsapp_key_id("false_120363@g.us_3EB0A1B2_919876543210@c.us")
      "3EB0A1B2"

      iex> Glific.WAGroup.WAMessage.whatsapp_key_id("false_120363@g.us_3EB0A1B2_143851234@lid")
      "3EB0A1B2"

      iex> Glific.WAGroup.WAMessage.whatsapp_key_id("a3ff8460-c710-11ee-a8e7-5fbaaf152c1d")
      nil
  """
  @spec whatsapp_key_id(String.t() | nil) :: String.t() | nil
  def whatsapp_key_id(whatsapp_id) when is_binary(whatsapp_id) do
    case String.split(whatsapp_id, "_") do
      [from_me, _chat_id, key_id | _participant] when from_me in ["true", "false"] -> key_id
      _ -> nil
    end
  end

  def whatsapp_key_id(_whatsapp_id), do: nil

  # Inbound messages are stored with their WhatsApp id as bsp_id, so the key id is
  # known on insert. Outbound messages get it later from the delivery ack's rxid.
  @spec put_whatsapp_key_id(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  defp put_whatsapp_key_id(changeset) do
    with nil <- get_field(changeset, :whatsapp_key_id),
         key_id when is_binary(key_id) <- whatsapp_key_id(get_change(changeset, :bsp_id)) do
      put_change(changeset, :whatsapp_key_id, key_id)
    else
      _ -> changeset
    end
  end

  @doc false
  # if message type is not text then it should have media id
  @spec changeset(Ecto.Changeset.t(), WAMessage.t()) :: Ecto.Changeset.t()
  defp validate_media(changeset, message) do
    type = changeset.changes[:type]
    media_id = changeset.changes[:media_id] || message.media_id

    cond do
      type in [nil, :text, :location, :list, :quick_reply, :location_request_message, :poll] ->
        changeset

      media_id == nil ->
        add_error(changeset, :type, "#{Atom.to_string(type)} message type should have a media id")

      true ->
        changeset
    end
  end
end
