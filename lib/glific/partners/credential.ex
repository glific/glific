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

  @mask "********"

  # Secret fields that only identify the account, shown in full so admins can check what an org is connected to.
  @plain_fields %{
    "exotel" => ["phone"],
    "google_cloud_storage" => ["bucket"],
    "gupshup" => ["app_id", "app_name"],
    "gupshup_enterprise" => ["hsm_user_id", "two_way_user_id"],
    "maytapi" => ["product_id"]
  }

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
  Masks every secret value, nested ones included, except the provider's fields that are not secret.
  """
  @spec mask_secrets(map() | nil, String.t() | nil) :: map()
  def mask_secrets(secrets, shortcode \\ nil)
  def mask_secrets(nil, _shortcode), do: %{}

  def mask_secrets(secrets, shortcode) when is_map(secrets) do
    plain_fields = Map.get(@plain_fields, shortcode, [])

    Map.new(secrets, fn {key, value} ->
      if to_string(key) in plain_fields, do: {key, value}, else: {key, mask_value(value)}
    end)
  end

  @doc """
  Replaces each secret sent back masked with its stored value; refuses a mask that no longer matches one.
  """
  @spec unmask_secrets(map() | nil, map() | nil) :: {:ok, map() | nil} | {:error, String.t()}
  def unmask_secrets(secrets, stored_secrets) when is_map(secrets) and is_map(stored_secrets) do
    secrets = unmask_value(secrets, stored_secrets)

    if masked?(secrets),
      do:
        {:error, "A secret changed after this page was loaded. Reload the page and save again."},
      else: {:ok, secrets}
  end

  def unmask_secrets(secrets, _stored_secrets), do: {:ok, secrets}

  @spec mask_value(any()) :: any()
  defp mask_value(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, mask_value(item)} end)

  defp mask_value(value) when is_list(value), do: Enum.map(value, &mask_value/1)

  defp mask_value(value) when is_binary(value) do
    if String.length(value) > 16, do: @mask <> String.slice(value, -4, 4), else: @mask
  end

  defp mask_value(value) when is_boolean(value) or is_nil(value), do: value
  defp mask_value(_value), do: @mask

  @spec unmask_value(any(), any()) :: any()
  defp unmask_value(value, stored) do
    cond do
      value == mask_value(stored) ->
        stored

      is_map(value) and is_map(stored) ->
        Map.new(value, fn {key, item} -> {key, unmask_value(item, stored[to_string(key)])} end)

      is_list(value) and is_list(stored) ->
        unmask_list(value, stored)

      true ->
        value
    end
  end

  # Masks are not unique, so each stored item is used at most once and an item matching several
  # unused ones stays masked, which `unmask_secrets/2` then refuses.
  @spec unmask_list(list(), list()) :: list()
  defp unmask_list(items, stored) do
    stored = Enum.with_index(stored)

    {items, _used} =
      items
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {item, index}, used ->
        unused = Enum.reject(stored, fn {_stored_item, position} -> position in used end)

        case Enum.filter(unused, fn {stored_item, _position} ->
               mask_value(stored_item) == item
             end) do
          [{stored_item, position}] -> {stored_item, MapSet.put(used, position)}
          [_ | _] = matches -> unmask_ambiguous(item, matches, index, used)
          [] -> unmask_edited(item, unused, index, used)
        end
      end)

    items
  end

  @spec unmask_ambiguous(any(), list(), non_neg_integer(), MapSet.t()) :: {any(), MapSet.t()}
  defp unmask_ambiguous(item, matches, index, used) do
    case List.keyfind(matches, index, 1) do
      {stored_item, ^index} -> {stored_item, MapSet.put(used, index)}
      nil -> {item, used}
    end
  end

  @spec unmask_edited(any(), list(), non_neg_integer(), MapSet.t()) :: {any(), MapSet.t()}
  defp unmask_edited(item, unused, index, used) do
    case List.keyfind(unused, index, 1) do
      {stored_item, ^index} -> {unmask_value(item, stored_item), MapSet.put(used, index)}
      nil -> {item, used}
    end
  end

  @spec masked?(any()) :: boolean()
  defp masked?(value) when is_binary(value), do: String.starts_with?(value, @mask)

  defp masked?(value) when is_map(value),
    do: Enum.any?(value, fn {_key, item} -> masked?(item) end)

  defp masked?(value) when is_list(value), do: Enum.any?(value, &masked?/1)
  defp masked?(_value), do: false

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
