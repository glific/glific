defmodule Glific.Templates.InteractiveTemplate do
  @moduledoc """
  The schema for an interactive message template (quick reply, list, or location
  request) — its `type`, the provider-specific `interactive_content` payload, and
  translations.
  """
  use Ecto.Schema
  import Ecto.Changeset
  alias __MODULE__

  alias Glific.{
    Partners.Organization,
    Tags.Tag
  }

  alias Glific.{
    Enums.InteractiveMessageType,
    GCS.MediaUrl,
    Settings.Language
  }

  @required_fields [
    :label,
    :type,
    :interactive_content,
    :organization_id,
    :language_id
  ]

  @optional_fields [
    :translations,
    :tag_id,
    :send_with_title
  ]

  @type t() :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: non_neg_integer | nil,
          label: String.t() | nil,
          type: String.t() | nil,
          interactive_content: map() | nil,
          tag_id: non_neg_integer | nil,
          tag: Tag.t() | Ecto.Association.NotLoaded.t() | nil,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          language_id: non_neg_integer | nil,
          language: Language.t() | Ecto.Association.NotLoaded.t() | nil,
          translations: map() | nil,
          send_with_title: boolean(),
          inserted_at: :utc_datetime | nil,
          updated_at: :utc_datetime | nil
        }

  schema "interactive_templates" do
    field :label, :string
    field :type, InteractiveMessageType
    field :interactive_content, :map, default: %{}
    field :translations, :map, default: %{}
    field :send_with_title, :boolean, default: true

    belongs_to :tag, Tag
    belongs_to :language, Language
    belongs_to :organization, Organization

    timestamps(type: :utc_datetime)
  end

  @doc """
  Standard changeset pattern we use for all data types
  """
  @spec changeset(InteractiveTemplate.t(), map()) :: Ecto.Changeset.t()
  def changeset(interactive, attrs) do
    interactive
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> unsign_media_urls()
    |> unique_constraint([:label, :type, :organization_id],
      name: :interactive_templates_label_language_id_organization_id_index
    )
    |> unique_constraint([:label, :language_id, :organisation_id],
      name: :interactive_templates_label_type_organization_id_index
    )
    |> foreign_key_constraint(:tag_id)
    |> foreign_key_constraint(:language_id)
    |> foreign_key_constraint(:organization_id)
  end

  # The editor is shown signed media URLs; one sent back on save must not be stored.
  @spec unsign_media_urls(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  defp unsign_media_urls(changeset) do
    organization_id = get_field(changeset, :organization_id)

    Enum.reduce([:interactive_content, :translations], changeset, fn field, changeset ->
      update_change(changeset, field, &MediaUrl.unsign_all(&1, organization_id))
    end)
  end
end
