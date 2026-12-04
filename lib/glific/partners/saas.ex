defmodule Glific.Partners.Saas do
  @moduledoc """
  Saas is the DB table that holds the various parameters we need to run the service.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query
  alias __MODULE__

  alias Glific.{Partners.Organization, Repo}

  # define all the required fields for saas
  @required_fields [
    :name,
    :organization_id,
    :phone
  ]

  # define all the optional fields for saas
  @optional_fields [:email, :stripe_ids, :tax_rates, :isv_credentials]

  @type t() :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: non_neg_integer | nil,
          name: String.t() | nil,
          email: String.t() | nil,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          phone: String.t() | nil,
          inserted_at: :utc_datetime | nil,
          updated_at: :utc_datetime | nil,
          isv_credentials: map() | nil
        }

  schema "saas" do
    field :name, :string
    field :phone, :string
    field :email, :string

    field :stripe_ids, :map
    field :tax_rates, :map
    field :isv_credentials, :map, default: %{}

    belongs_to :organization, Organization

    timestamps(type: :utc_datetime)
  end

  @doc """
  Standard changeset pattern we use for all data types
  """
  @spec changeset(Saas.t(), map()) :: Ecto.Changeset.t()
  def changeset(saas, attrs) do
    saas
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> unique_constraint([:name])
  end

  @doc """
  SaaS Phone to create admin accounts
  """
  @spec phone(String.t()) :: String.t()
  def phone(name \\ "Tides"),
    do: saas_field(name, :phone)

  @doc """
  SaaS organization id to store BQ data under the context
  of the SaaS org credentials (specifically global stats data)
  """
  @spec organization_id(String.t()) :: non_neg_integer
  def organization_id(name \\ "Tides"),
    do: saas_field(name, :organization_id)

  @doc """
  SaaS stripe ids for billing purpose, convert the string keys to atoms
  """
  @spec stripe_ids(String.t()) :: map()
  def stripe_ids(name \\ "Tides"),
    do: saas_field(name, :stripe_ids)

  @doc """
  SaaS primary email for the service and notifications

  """
  @spec primary_email(String.t()) :: map()
  def primary_email(name \\ "Tides"),
    do: saas_field(name, :email)

  @doc """
  SaaS tax rates for adding tax to subscription and invoices, convert the string keys to atoms
  """
  @spec tax_rates(String.t()) :: list()
  def tax_rates(name \\ "Tides"),
    do: saas_field(name, :tax_rates) |> Map.values()

  @doc """
  Partner API credentials for Gupshup
  """
  @spec isv_credentials(String.t()) :: map()
  def isv_credentials(name \\ "Tides"),
    do: saas_field(name, :isv_credentials)

  @doc """
  Replaces the SaaS Gupshup partner credentials with the result of `update_fn` applied to them.
  """
  @spec update_isv_credentials((map() -> map()), String.t()) ::
          {:ok, Saas.t()} | {:error, Ecto.Changeset.t()}
  def update_isv_credentials(update_fn, name \\ "Tides") do
    saas = Repo.get_by!(Saas, [name: name], skip_organization_id: true)

    saas
    |> changeset(%{isv_credentials: update_fn.(saas.isv_credentials || %{})})
    |> Repo.update(skip_organization_id: true)
  end

  @spec saas_field(String.t(), atom()) :: any()
  defp saas_field(name, field) do
    Saas
    |> where([s], s.name == ^name)
    |> select([s], field(s, ^field))
    |> Repo.one!(skip_organization_id: true)
  end
end
