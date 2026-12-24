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
  Replaces each secret sent back masked with its stored value; refuses a mask that matches no stored secret.
  """
  @spec unmask_secrets(map() | nil, map() | nil) :: {:ok, map() | nil} | {:error, String.t()}
  def unmask_secrets(secrets, stored_secrets) when is_map(secrets) do
    case restore(secrets, stored_secrets || %{}) do
      {secrets, false} ->
        {:ok, secrets}

      {_secrets, true} ->
        {:error,
         "A secret still has the ******** mask in it. To change it, clear the field and type the whole new value. If you didn't edit it, reload the page and save again."}
    end
  end

  def unmask_secrets(secrets, _stored_secrets), do: {:ok, secrets}

  @spec mask_value(any()) :: any()
  defp mask_value(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, mask_value(item)} end)

  defp mask_value(value) when is_list(value), do: Enum.map(value, &mask_value/1)

  defp mask_value(value) when is_binary(value) do
    cond do
      json?(value) -> @mask
      String.length(value) > 16 -> @mask <> String.slice(value, -4, 4)
      true -> @mask
    end
  end

  defp mask_value(value) when is_boolean(value) or is_nil(value), do: value
  defp mask_value(_value), do: @mask

  # Returns the restored value and whether a mask in it, edited or stale, matched no stored secret.
  @spec restore(any(), any()) :: {any(), boolean()}
  defp restore(value, stored) do
    cond do
      mask?(value) and value == mask_value(stored) ->
        {stored, false}

      mask?(value) ->
        {value, true}

      is_map(value) ->
        restore_map(value, if(is_map(stored), do: stored, else: %{}))

      is_list(value) ->
        restore_list(value, if(is_list(stored), do: stored, else: []))

      true ->
        {value, false}
    end
  end

  @spec restore_map(map(), map()) :: {map(), boolean()}
  defp restore_map(value, stored) do
    Enum.reduce(value, {%{}, false}, fn {key, item}, {restored, unmatched} ->
      {item, item_unmatched} = restore(item, stored[to_string(key)])
      {Map.put(restored, key, item), unmatched or item_unmatched}
    end)
  end

  # Masks are not unique and items can be added, removed or moved, so position is never used:
  # masks are matched to stored items first, a mask shared by as many sent items as stored items
  # restores them in stored order, and any other count stays unmatched. An edited item, such as a
  # renamed one, then restores its nested masks only from the one unused stored item they all fit.
  @spec restore_list(list(), list()) :: {list(), boolean()}
  defp restore_list(items, stored) do
    {restored, used, unmatched} = match_masks(items, stored)

    {items, {_restored, _used, unmatched}} =
      Enum.map_reduce(items, {restored, used, unmatched}, fn item, {restored, used, unmatched} ->
        case restored do
          %{^item => [stored_item | rest]} ->
            {stored_item, {Map.put(restored, item, rest), used, unmatched}}

          _not_restored ->
            restore_edited(item, stored, {restored, used, unmatched})
        end
      end)

    {items, unmatched}
  end

  @spec restore_edited(any(), list(), {map(), MapSet.t(), boolean()}) ::
          {any(), {map(), MapSet.t(), boolean()}}
  defp restore_edited(item, stored, {restored, used, unmatched}) do
    if contains_mask?(item) do
      fits =
        for {stored_item, index} <- Enum.with_index(stored),
            index not in used,
            {restored_item, false} <- [restore(item, stored_item)],
            do: {restored_item, index}

      case fits do
        [{restored_item, index}] ->
          {restored_item, {restored, MapSet.put(used, index), unmatched}}

        _none_or_several ->
          {item, {restored, used, true}}
      end
    else
      {item, {restored, used, unmatched}}
    end
  end

  @spec match_masks(list(), list()) :: {map(), MapSet.t(), boolean()}
  defp match_masks(items, stored) do
    indexed_stored = stored |> Enum.map(&{&1, mask_value(&1)}) |> Enum.with_index()

    items
    |> Enum.filter(&contains_mask?/1)
    |> Enum.uniq()
    |> Enum.reduce({%{}, MapSet.new(), false}, fn item, {restored, used, unmatched} ->
      matches = for {{stored_item, ^item}, index} <- indexed_stored, do: {stored_item, index}
      sent = Enum.count(items, &(&1 == item))

      cond do
        matches == [] ->
          {restored, used, unmatched}

        sent == length(matches) ->
          used =
            Enum.reduce(matches, used, fn {_stored_item, index}, used ->
              MapSet.put(used, index)
            end)

          {Map.put(restored, item, Enum.map(matches, &elem(&1, 0))), used, unmatched}

        true ->
          {restored, used, true}
      end
    end)
  end

  @spec mask?(any()) :: boolean()
  # A mask is at most 12 characters, so a longer value is a new secret that happens to start with
  # asterisks, while a short one is a mask someone typed into.
  defp mask?(value) when is_binary(value),
    do: String.starts_with?(value, @mask) and String.length(value) <= 12

  defp mask?(_value), do: false

  @spec contains_mask?(any()) :: boolean()
  defp contains_mask?(value) when is_map(value),
    do: Enum.any?(value, fn {_key, item} -> contains_mask?(item) end)

  defp contains_mask?(value) when is_list(value), do: Enum.any?(value, &contains_mask?/1)
  defp contains_mask?(value), do: mask?(value)

  # The end of a JSON key file is punctuation, so it would not help anyone recognise the key.
  @spec json?(String.t()) :: boolean()
  defp json?(value), do: value |> String.trim_leading() |> String.starts_with?(["{", "["])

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
