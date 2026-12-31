defmodule Glific.WAManagedPhones do
  @moduledoc """
  The WAGroup context.
  """

  import Ecto.Query

  require Logger

  alias Glific.{
    Contacts,
    Groups.WAGroup,
    Groups.WAGroupPhone,
    Groups.WAGroups,
    Notifications,
    Partners.Credential,
    Partners.Provider,
    Providers.Maytapi.ApiClient,
    Repo,
    SafeLog,
    WAGroup.WAManagedPhone,
    WAGroup.WAMessage
  }

  @healthy_statuses ["active", "loading"]
  @screen_ttl_seconds 15

  @doc """
  Returns the list of wa_managed_phones.

  ## Examples

      iex> list_wa_managed_phones()
      [%WAManagedPhone{}, ...]

  """
  @spec list_wa_managed_phones(map()) :: [WAManagedPhone.t()]
  def list_wa_managed_phones(args) do
    args
    |> Repo.list_filter_query(WAManagedPhone, &Repo.opts_with_inserted_at/2, &Repo.filter_with/2)
    |> Repo.all()
  end

  @doc """
  Return the count of wa_managed_phones, using the same filter as list_wa_managed_phones
  """
  @spec count_wa_managed_phones(map()) :: integer
  def count_wa_managed_phones(args),
    do: Repo.count_filter(args, WAManagedPhone, &Repo.filter_with/2)

  @doc """
  Gets a single wa_managed_phone.

  Raises `Ecto.NoResultsError` if the Wa managed phone does not exist.

  ## Examples

      iex> get_wa_managed_phone!(123)
      %WAManagedPhone{}

      iex> get_wa_managed_phone!(456)
      ** (Ecto.NoResultsError)

  """
  @spec get_wa_managed_phone!(non_neg_integer()) :: WAManagedPhone.t()
  def get_wa_managed_phone!(id), do: Repo.get!(WAManagedPhone, id)

  @doc """
  Gets a single wa_managed_phone.

  Returns nil if the Wa managed phone does not exist.

  ## Examples

      iex> get_wa_managed_phone(45323)
      %WAManagedPhone{}

      iex> get_wa_managed_phone(156)
      ** nil

  """
  @spec get_wa_managed_phone(non_neg_integer()) :: WAManagedPhone.t() | nil
  def get_wa_managed_phone(phone_id) do
    from(p in WAManagedPhone,
      where: p.phone_id == ^phone_id
    )
    |> Repo.one()
  end

  @doc """
  Fetch a managed phone by phone number.
  Used by the inbound webhook path to resolve Maytapi's `receiver` field
  into the WA managed phone that received the message.
  """
  @spec fetch_by_phone(String.t()) ::
          {:ok, WAManagedPhone.t()} | {:error, [String.t()]}
  def fetch_by_phone(phone) do
    Repo.fetch_by(WAManagedPhone, %{phone: phone})
  end

  @doc """
  Creates a wa_managed_phone.

  ## Examples

      iex> create_wa_managed_phone(%{field: value})
      {:ok, %WAManagedPhone{}}

      iex> create_wa_managed_phone(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  @spec create_wa_managed_phone(map()) :: {:ok, WAManagedPhone.t()} | {:error, Ecto.Changeset.t()}
  def create_wa_managed_phone(attrs \\ %{}) do
    %WAManagedPhone{}
    |> WAManagedPhone.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a wa_managed_phone.

  ## Examples

      iex> update_wa_managed_phone(wa_managed_phone, %{field: new_value})
      {:ok, %WAManagedPhone{}}

      iex> update_wa_managed_phone(wa_managed_phone, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  @spec update_wa_managed_phone(WAManagedPhone.t(), map()) ::
          {:ok, WAManagedPhone.t()} | {:error, Ecto.Changeset.t()}
  def update_wa_managed_phone(%WAManagedPhone{} = wa_managed_phone, attrs) do
    wa_managed_phone
    |> WAManagedPhone.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Deletes a wa_managed_phone.

  ## Examples

      iex> delete_wa_managed_phone(wa_managed_phone)
      {:ok, %WAManagedPhone{}}

      iex> delete_wa_managed_phone(wa_managed_phone)
      {:error, %Ecto.Changeset{}}

  """
  @spec delete_wa_managed_phone(WAManagedPhone.t()) ::
          {:ok, WAManagedPhone.t()} | {:error, Ecto.Changeset.t()}
  def delete_wa_managed_phone(%WAManagedPhone{} = wa_managed_phone) do
    Repo.delete(wa_managed_phone)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking wa_managed_phone changes.

  ## Examples

      iex> change_wa_managed_phone(wa_managed_phone)
      %Ecto.Changeset{data: %WAManagedPhone{}}

  """
  @spec change_wa_managed_phone(WAManagedPhone.t(), map()) :: Ecto.Changeset.t()
  def change_wa_managed_phone(%WAManagedPhone{} = wa_managed_phone, attrs \\ %{}) do
    WAManagedPhone.changeset(wa_managed_phone, attrs)
  end

  @doc """
  Whether a phone belongs to the given Maytapi product. Phones without a
  recorded product are treated as belonging to it.
  """
  @spec product_phone?(WAManagedPhone.t(), String.t() | nil) :: boolean()
  def product_phone?(%WAManagedPhone{product_id: phone_product_id}, product_id),
    do: is_nil(phone_product_id) or phone_product_id == product_id

  @doc """
  Deletes the phones left over from a previous Maytapi product.

  Call this only after a complete sync. Cleanup is skipped if the credential
  switched products since the sync. Deleting a phone cascades to its groups,
  collections and messages, so groups that a remaining phone is also in are
  handed over to that phone first.
  """
  @spec delete_stale_wa_managed_phones(non_neg_integer(), String.t()) ::
          :ok | :superseded | {:error, any()}
  def delete_stale_wa_managed_phones(org_id, product_id) do
    with {:ok, result} <-
           with_current_maytapi_product(
             org_id,
             product_id,
             fn -> org_id |> stale_phone_ids(product_id) |> delete_phones(org_id) end,
             timeout: 600_000
           ) do
      result
    end
  end

  @doc false
  @spec with_current_maytapi_product(non_neg_integer(), String.t() | nil, (-> result), keyword()) ::
          {:ok, result | :superseded} | {:error, term()}
        when result: term()
  def with_current_maytapi_product(org_id, product_id, fun, opts \\ []) do
    Repo.transaction(
      fn ->
        if is_binary(product_id) and product_id != "" and
             locked_maytapi_product(org_id) == product_id do
          fun.()
        else
          :superseded
        end
      end,
      opts
    )
  end

  @spec locked_maytapi_product(non_neg_integer()) :: String.t() | nil
  defp locked_maytapi_product(org_id) do
    provider = from(p in Provider, where: p.shortcode == "maytapi", select: p.id)

    credential =
      Credential
      |> where([c], c.organization_id == ^org_id and c.is_active == true)
      |> where([c], c.provider_id in subquery(provider))
      |> lock("FOR UPDATE")
      |> Repo.one()

    case credential do
      %Credential{keys: keys, secrets: secrets} ->
        Map.merge(secrets || %{}, keys || %{})["product_id"]

      nil ->
        nil
    end
  end

  @spec stale_phone_ids(non_neg_integer(), String.t()) :: [non_neg_integer()]
  defp stale_phone_ids(org_id, product_id) do
    %{organization_id: org_id}
    |> list_wa_managed_phones()
    |> Enum.reject(&product_phone?(&1, product_id))
    |> Enum.map(& &1.id)
  end

  @spec delete_phones([non_neg_integer()], non_neg_integer()) :: :ok
  defp delete_phones([], _org_id), do: :ok

  defp delete_phones(stale_ids, org_id) do
    retained_shared_ids = hand_over_shared_groups(stale_ids, org_id)
    phone_ids = exclude_duplicate_group_owners(stale_ids -- retained_shared_ids, org_id)

    # A phone's messages can also be in groups that belong to a remaining phone.
    WAMessage
    |> join(:inner, [m], g in WAGroup, on: g.id == m.wa_group_id)
    |> where([m, g], m.organization_id == ^org_id and m.wa_managed_phone_id in ^phone_ids)
    |> where([m, g], g.wa_managed_phone_id not in ^phone_ids)
    |> update([m, g],
      set: [wa_managed_phone_id: g.wa_managed_phone_id, updated_at: ^DateTime.utc_now()]
    )
    |> Repo.update_all([], organization_id: org_id, timeout: 600_000)

    WAManagedPhone
    |> where([p], p.organization_id == ^org_id and p.id in ^phone_ids)
    |> Repo.delete_all(organization_id: org_id, timeout: 600_000)

    :ok
  end

  # Sync writes memberships to only the oldest row for each group. Check the
  # group rows after handover so history on any newer duplicate survives too.
  @spec exclude_duplicate_group_owners([non_neg_integer()], non_neg_integer()) ::
          [non_neg_integer()]
  defp exclude_duplicate_group_owners([], _org_id), do: []

  defp exclude_duplicate_group_owners(phone_ids, org_id) do
    retained_ids =
      WAGroup
      |> join(:inner, [g], duplicate in WAGroup,
        on: duplicate.organization_id == g.organization_id and duplicate.bsp_id == g.bsp_id
      )
      |> where([g, _duplicate], g.organization_id == ^org_id)
      |> where([g, _duplicate], g.wa_managed_phone_id in ^phone_ids)
      |> where([_g, duplicate], duplicate.wa_managed_phone_id not in ^phone_ids)
      |> select([g, _duplicate], g.wa_managed_phone_id)
      |> distinct(true)
      |> Repo.all()

    case retained_ids do
      [] -> phone_ids
      # A newly retained phone can protect another duplicate in turn.
      _ -> exclude_duplicate_group_owners(phone_ids -- retained_ids, org_id)
    end
  end

  # Moves each group a remaining phone is an active member of to that phone.
  # Returns the stale phones that still own such a group and so must be kept.
  @spec hand_over_shared_groups([non_neg_integer()], non_neg_integer()) :: [non_neg_integer()]
  defp hand_over_shared_groups(stale_ids, org_id) do
    WAGroup
    |> join(:inner, [g], gp in WAGroupPhone, on: gp.wa_group_id == g.id and gp.is_active == true)
    |> where([g, gp], g.organization_id == ^org_id and g.wa_managed_phone_id in ^stale_ids)
    |> where([g, gp], gp.wa_managed_phone_id not in ^stale_ids)
    |> distinct([g, gp], g.id)
    |> order_by([g, gp], asc: gp.inserted_at, asc: gp.id)
    |> select([g, gp], {g, gp.wa_managed_phone_id})
    |> Repo.all()
    |> Enum.reject(fn {group, phone_id} -> hand_over_group(group, phone_id, stale_ids) end)
    |> Enum.map(fn {group, _phone_id} -> group.wa_managed_phone_id end)
    |> Enum.uniq()
  end

  # Older data can hold the same WhatsApp group once per phone. The remaining
  # phone can't own both rows, so in that case leave the group where it is.
  @spec hand_over_group(WAGroup.t(), non_neg_integer(), [non_neg_integer()]) :: boolean()
  defp hand_over_group(group, phone_id, stale_ids) do
    duplicate? =
      WAGroup
      |> where([g], g.bsp_id == ^group.bsp_id and g.wa_managed_phone_id == ^phone_id)
      |> Repo.exists?()

    if duplicate? do
      Logger.warning(
        "Keeping stale Maytapi phone #{group.wa_managed_phone_id}: WA group #{group.id} has a duplicate on phone #{phone_id}"
      )

      false
    else
      group |> Ecto.Changeset.change(wa_managed_phone_id: phone_id) |> Repo.update!()
      ensure_remaining_primary(group.id, phone_id, stale_ids)
      true
    end
  end

  @spec ensure_remaining_primary(non_neg_integer(), non_neg_integer(), [non_neg_integer()]) :: :ok
  defp ensure_remaining_primary(group_id, phone_id, stale_ids) do
    primary = WAGroups.primary_phone(group_id)

    if is_nil(primary) or primary.id in stale_ids do
      case WAGroups.set_primary_phone(group_id, phone_id) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end

    :ok
  end

  @doc """
  fetches WhatsApp enabled phone added in Maytapi account
  """
  @spec fetch_wa_managed_phones(non_neg_integer()) :: :ok | {:error, String.t()}
  def fetch_wa_managed_phones(org_id) do
    with {:ok, secrets} <- ApiClient.fetch_credentials(org_id),
         {:ok, _unreconciled_phone_ids} <- fetch_wa_managed_phones(org_id, secrets) do
      :ok
    else
      :superseded -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec fetch_wa_managed_phones(non_neg_integer(), map()) ::
          {:ok, [term()]} | :superseded | {:error, String.t()}
  def fetch_wa_managed_phones(org_id, secrets) do
    product_id = secrets["product_id"]

    with {:ok, phones} <- ApiClient.list_wa_managed_phones(secrets),
         {:ok, unreconciled_phone_ids} <- reconcile_listed_phones(phones, org_id, product_id),
         :ok <- ensure_active_phone(phones) do
      {:ok, unreconciled_phone_ids}
    end
  end

  @spec reconcile_listed_phones([map()], non_neg_integer(), String.t()) ::
          {:ok, [term()]} | :superseded
  defp reconcile_listed_phones(phones, org_id, product_id) do
    Enum.reduce_while(phones, {:ok, []}, fn phone, {:ok, unreconciled_ids} ->
      case with_current_maytapi_product(org_id, product_id, fn ->
             reconcile_listed_phone(phone, org_id, product_id)
           end) do
        {:ok, :ok} -> {:cont, {:ok, unreconciled_ids}}
        {:ok, :superseded} -> {:halt, :superseded}
        _failed -> {:cont, {:ok, [phone["id"] | unreconciled_ids]}}
      end
    end)
  end

  @spec reconcile_listed_phone(map(), non_neg_integer(), String.t()) ::
          :ok | :unmatched
  defp reconcile_listed_phone(phone, org_id, product_id) do
    case upsert_wa_managed_phone(phone, org_id, product_id) do
      {:error, reason} -> Repo.rollback(reason)
      result -> result
    end
  end

  @spec upsert_wa_managed_phone(map(), non_neg_integer(), String.t()) ::
          :ok | :unmatched | {:error, term()}
  defp upsert_wa_managed_phone(attrs, org_id, product_id) do
    case attrs["number"] do
      phone when is_binary(phone) and phone != "" ->
        upsert_connected_phone(attrs, phone, org_id, product_id)

      _ ->
        refresh_logged_out_phone(attrs, org_id, product_id)
    end
  end

  @spec upsert_connected_phone(map(), String.t(), non_neg_integer(), String.t()) ::
          :ok | {:error, term()}
  defp upsert_connected_phone(attrs, phone, org_id, product_id) do
    status = attrs["status"]

    params = %{
      label: attrs["name"],
      phone: phone,
      phone_id: attrs["id"],
      product_id: product_id,
      organization_id: org_id,
      contact_type: "WA"
    }

    result =
      with {:ok, contact} <- Contacts.maybe_create_contact(params),
           nil <- Repo.get_by(WAManagedPhone, %{phone: phone, organization_id: org_id}) do
        params
        |> Map.merge(%{contact_id: contact.id, status: status})
        |> create_wa_managed_phone()
      else
        # The same number gets a new phone_id when the org switches Maytapi product.
        %WAManagedPhone{} = existing ->
          reconcile_status(existing, status, Map.take(params, [:phone_id, :product_id]))

        {:error, _reason} = error ->
          error
      end

    log_upsert_error(result, phone, org_id)
  end

  # Logged-out phone: known phone_id, no number (Maytapi returns "idle"). Can't
  # create a contact without a number, so just refresh the existing row's status.
  @spec refresh_logged_out_phone(map(), non_neg_integer(), String.t()) ::
          :ok | :unmatched | {:error, term()}
  defp refresh_logged_out_phone(%{"id" => phone_id, "status" => status}, org_id, product_id) do
    with {:ok, id} when not is_nil(id) <- Ecto.Type.cast(:integer, phone_id),
         %WAManagedPhone{} = existing <-
           Repo.get_by(WAManagedPhone, phone_id: id, organization_id: org_id) do
      existing
      |> reconcile_status(status, %{product_id: product_id})
      |> log_upsert_error(existing.phone, org_id)
    else
      _unmatched -> :unmatched
    end
  end

  defp refresh_logged_out_phone(_attrs, _org_id, _product_id), do: :unmatched

  @spec log_upsert_error({:ok, any()} | {:error, any()}, String.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  defp log_upsert_error({:error, reason} = error, phone, org_id) do
    Glific.log_error(
      "Failed to sync Maytapi phone #{phone} for org #{org_id}: #{SafeLog.safe_inspect(reason)}"
    )

    error
  end

  defp log_upsert_error({:ok, _phone}, _number, _org_id), do: :ok

  @spec ensure_active_phone(list()) :: :ok | {:error, String.t()}
  defp ensure_active_phone(wa_managed_phones) do
    if Enum.any?(wa_managed_phones, &(&1["status"] == "active")),
      do: :ok,
      else: {:error, "No active phones available"}
  end

  @doc """
  Reconciles a single phone's status from Maytapi's real-time status webhook.
  """
  @spec status(String.t(), non_neg_integer()) :: {:ok, WAManagedPhone.t()} | {:error, String.t()}
  def status(new_status, phone_id) do
    with %WAManagedPhone{} = phone <- get_wa_managed_phone(phone_id),
         {:ok, updated} <- reconcile_status(phone, new_status) do
      {:ok, updated}
    else
      nil ->
        {:error, "Phone ID not found"}

      {:error, changeset} ->
        {:error, "Failed to update status: #{SafeLog.safe_inspect(changeset.errors)}"}
    end
  end

  @doc """
  Polls Maytapi for the latest phone statuses and reconciles them against the
  stored `wa_managed_phones` rows, alerting on transitions into unhealthy states.

  Unlike `fetch_wa_managed_phones/1` this never provisions new phones/contacts —
  it only refreshes the health of phones Glific already knows about, so it is
  safe to run on a schedule.
  """
  @spec reconcile_wa_managed_phone_statuses(non_neg_integer()) :: :ok | {:error, String.t()}
  def reconcile_wa_managed_phone_statuses(org_id) do
    with {:ok, phones} <- ApiClient.list_wa_managed_phones(org_id) do
      reconcile_phones(phones, org_id)
      :ok
    end
  end

  @spec reconcile_phones([map()], non_neg_integer()) :: :ok
  defp reconcile_phones(maytapi_phones, org_id) do
    phone_ids = maytapi_phones |> Enum.map(& &1["id"]) |> Enum.reject(&is_nil/1)

    existing =
      WAManagedPhone
      |> where([p], p.phone_id in ^phone_ids and p.organization_id == ^org_id)
      |> Repo.all()
      |> Map.new(&{&1.phone_id, &1})

    Enum.each(maytapi_phones, &reconcile_one(&1, existing, org_id))
  end

  @spec reconcile_one(map(), map(), non_neg_integer()) :: :ok
  defp reconcile_one(%{"id" => phone_id} = attrs, existing, org_id) do
    with %WAManagedPhone{} = phone <- Map.get(existing, phone_id),
         {:ok, _updated} <- reconcile_status(phone, attrs["status"]) do
      :ok
    else
      nil ->
        :ok

      {:error, changeset} ->
        Glific.log_error(
          "Failed to reconcile status for phone_id #{phone_id} (org #{org_id}): #{SafeLog.safe_inspect(changeset.errors)}"
        )

        :ok
    end
  end

  defp reconcile_one(_attrs, _existing, _org_id), do: :ok

  # Updates a known phone's status, stamps the check time, and alerts only when
  # the status *transitions* into a bad state — so a phone that stays
  # disconnected doesn't re-notify on every webhook/poll.
  @spec reconcile_status(WAManagedPhone.t(), String.t() | nil, map()) ::
          {:ok, WAManagedPhone.t()} | {:error, Ecto.Changeset.t()}
  defp reconcile_status(%WAManagedPhone{} = phone, new_status, attrs \\ %{}) do
    previous_status = phone.status

    attrs =
      Map.merge(attrs, %{status: new_status, last_status_checked_at: DateTime.utc_now()})

    with {:ok, updated} <- update_wa_managed_phone(phone, attrs) do
      maybe_alert_status_transition(previous_status, updated)
      {:ok, updated}
    end
  end

  @doc """
  Whether a Maytapi status means the phone can still send/receive messages.
  """
  @spec healthy_status?(String.t() | nil) :: boolean()
  def healthy_status?(status), do: status in @healthy_statuses

  @spec maybe_alert_status_transition(String.t() | nil, WAManagedPhone.t()) :: :ok
  defp maybe_alert_status_transition(previous_status, %WAManagedPhone{status: new_status} = phone) do
    if became_unhealthy?(previous_status, new_status) do
      Notifications.create_notification(%{
        category: "WhatsApp Groups",
        message: status_alert_message(phone),
        severity: Notifications.types().critical,
        organization_id: phone.organization_id,
        entity: %{phone: phone.phone, status: new_status}
      })
    end

    :ok
  end

  @spec became_unhealthy?(String.t() | nil, String.t() | nil) :: boolean()
  defp became_unhealthy?(previous_status, new_status),
    do: healthy_status?(previous_status) and not healthy_status?(new_status)

  @spec status_alert_message(WAManagedPhone.t()) :: String.t()
  defp status_alert_message(%WAManagedPhone{phone: phone, status: status}) do
    "WhatsApp phone #{phone} is not working (status: #{status}). Messaging is blocked — reconnect it from the WhatsApp Phones page."
  end

  @doc """
  Fetches the QR / login screen for a managed phone so an admin can reconnect it
  without logging into the Maytapi console. Returns the QR payload plus a refresh
  hint (`expires_at`).
  """
  @spec fetch_phone_screen(non_neg_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, String.t()}
  def fetch_phone_screen(org_id, wa_managed_phone_id) do
    with {:ok, %WAManagedPhone{} = phone} <-
           Repo.fetch_by(WAManagedPhone, %{id: wa_managed_phone_id, organization_id: org_id}),
         {:ok, code} <- ApiClient.fetch_phone_screen(org_id, phone.phone_id) do
      {:ok,
       %{
         code: code,
         status: phone.status,
         expires_at: DateTime.add(DateTime.utc_now(), @screen_ttl_seconds, :second)
       }}
    else
      {:error, [_ | _] = messages} -> {:error, Enum.join(messages, ", ")}
      {:error, error} when is_binary(error) -> {:error, error}
      _ -> {:error, "Could not fetch the WhatsApp login screen. Please try again."}
    end
  end

  @doc """
  Logs a managed phone out of WhatsApp so Maytapi issues a fresh QR/login screen.
  The frontend then polls `fetch_phone_screen/2` and shows the QR to rescan.
  """
  @spec reconnect_wa_managed_phone(non_neg_integer(), non_neg_integer()) ::
          {:ok, WAManagedPhone.t()} | {:error, String.t()}
  def reconnect_wa_managed_phone(org_id, wa_managed_phone_id) do
    with {:ok, %WAManagedPhone{} = phone} <-
           Repo.fetch_by(WAManagedPhone, %{id: wa_managed_phone_id, organization_id: org_id}),
         false <- healthy_status?(phone.status),
         :ok <- ApiClient.logout_phone(org_id, phone.phone_id) do
      {:ok, phone}
    else
      true -> {:error, "This WhatsApp phone is already connected."}
      {:error, [_ | _] = messages} -> {:error, Enum.join(messages, ", ")}
      {:error, error} when is_binary(error) -> {:error, error}
      _ -> {:error, "Could not start reconnect. Please try again."}
    end
  end
end
