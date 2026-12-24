defmodule Glific.Partners.Credential do
  @moduledoc """
  Organization's credentials
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias __MODULE__

  alias Glific.Partners.{
    Organization,
    Provider
  }

  alias Glific.WebChannel.JwtSecret

  @derive {ExAudit.Tracker, except: [:secrets]}

  @required_fields [:organization_id, :provider_id]
  @optional_fields [:keys, :secrets, :is_active, :is_valid]

  @type t() :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: non_neg_integer | nil,
          keys: map() | nil,
          secrets: map() | nil,
          is_active: boolean(),
          is_valid: boolean(),
          provider_id: non_neg_integer | nil,
          provider: Provider.t() | Ecto.Association.NotLoaded.t() | nil,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: :utc_datetime | nil,
          updated_at: :utc_datetime | nil
        }

  schema "credentials" do
    field :keys, :map, default: %{}
    field :secrets, Glific.Encrypted.Map

    field :is_active, :boolean, default: false
    field :is_valid, :boolean, default: true

    belongs_to :provider, Provider
    belongs_to :organization, Organization

    timestamps(type: :utc_datetime)
  end

  @doc """
  Standard changeset pattern we use for all data types
  """
  @spec changeset(Credential.t(), map()) :: Ecto.Changeset.t()
  def changeset(credential, attrs) do
    credential
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_jwt_secret()
    |> unique_constraint([:provider_id, :organization_id])
    |> foreign_key_constraint(:provider_id)
    |> foreign_key_constraint(:organization_id)
  end

  @doc """
  Masks every secret value, nested ones included, keeping the first and last 4 characters of strings longer than 12.
  """
  @spec mask_secrets(map() | nil) :: map()
  def mask_secrets(nil), do: %{}
  def mask_secrets(secrets) when is_map(secrets), do: mask_value(secrets)

  @doc """
  Replaces any secret sent back still masked with its stored value, so a form saved without re-entering a secret keeps it.
  """
  @spec unmask_secrets(map() | nil, map() | nil) :: map() | nil
  def unmask_secrets(secrets, stored_secrets) when is_map(secrets) and is_map(stored_secrets),
    do: unmask_value(secrets, stored_secrets)

  def unmask_secrets(secrets, _stored_secrets), do: secrets

  @spec mask_value(any()) :: any()
  defp mask_value(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, mask_value(item)} end)

  defp mask_value(value) when is_list(value), do: Enum.map(value, &mask_value/1)

  defp mask_value(value) when is_binary(value) do
    length = String.length(value)

    if length > 12,
      do:
        String.slice(value, 0, 4) <>
          String.duplicate("*", length - 8) <> String.slice(value, -4, 4),
      else: String.duplicate("*", length)
  end

  defp mask_value(value) when is_boolean(value) or is_nil(value), do: value
  defp mask_value(_value), do: "********"

  @spec unmask_value(any(), any()) :: any()
  defp unmask_value(value, stored) do
    cond do
      value == mask_value(stored) ->
        stored

      is_map(value) and is_map(stored) ->
        Map.new(value, fn {key, item} -> {key, unmask_value(item, stored[to_string(key)])} end)

      is_list(value) and is_list(stored) ->
        value
        |> Enum.with_index()
        |> Enum.map(fn {item, index} -> unmask_list_item(item, stored, index) end)

      true ->
        value
    end
  end

  @spec unmask_list_item(any(), list(), non_neg_integer()) :: any()
  defp unmask_list_item(item, stored, index) do
    case Enum.find(stored, &(mask_value(&1) == item)) do
      nil -> unmask_value(item, Enum.at(stored, index))
      stored_item -> stored_item
    end
  end

  # Not validate_change/3: it skips a nil change, which would let `secrets: nil` remove a saved secret.
  @spec validate_jwt_secret(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  defp validate_jwt_secret(%{data: %Credential{secrets: old_secrets}} = changeset) do
    case fetch_change(changeset, :secrets) do
      {:ok, secrets} when is_map(secrets) or is_nil(secrets) ->
        old_secrets
        |> JwtSecret.validate_new_secret(secrets)
        |> Enum.reduce(changeset, &add_error(&2, :secrets, &1))

      _no_change ->
        changeset
    end
  end
end
