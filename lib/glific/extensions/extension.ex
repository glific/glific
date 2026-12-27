defmodule Glific.Extensions.Extension do
  @moduledoc """
  Read-only schema for stored extensions. Their code is never compiled or run.
  """

  use Ecto.Schema

  alias Glific.Partners.Organization

  @type t() :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: non_neg_integer | nil,
          name: String.t() | nil,
          code: String.t() | nil,
          module: String.t() | nil,
          is_valid: boolean | false,
          is_active: boolean() | true,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: :utc_datetime | nil,
          updated_at: :utc_datetime | nil
        }

  schema "extensions" do
    field(:name, :string)
    field(:code, :string)
    field(:module, :string)

    field(:is_valid, :boolean, default: false)
    field(:is_active, :boolean, default: true)

    belongs_to(:organization, Organization)

    timestamps(type: :utc_datetime)
  end
end
