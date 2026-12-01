defmodule Glific.Communications.GroupMessage do
  @moduledoc """
  The Message Communication Context, which encapsulates and manages tags and the related join tables.
  """

  require Logger

  alias Glific.{
    Communications,
    Contacts,
    Contacts.Contact,
    Groups.ContactWAGroups,
    Groups.WAGroup,
    Groups.WAGroupPhone,
    Groups.WAGroups,
    Messages,
    Providers.Maytapi.ApiClient,
    Providers.Maytapi.Instrumentation,
    Repo,
    WAGroup.PendingReactionWorker,
    WAGroup.PollVoteRefreshWorker,
    WAGroup.WAMessage,
    WAGroup.WaReaction,
    WAManagedPhones,
    WAMessages
  }

  import Ecto.Query
  @doc false
  defmacro __using__(_opts \\ []) do
    quote do
    end
  end

  @type_to_token %{
    text: :send_text,
    image: :send_image,
    audio: :send_audio,
    video: :send_video,
    document: :send_document,
    sticker: :send_sticker,
    location_request_message: :send_interactive,
    poll: :send_poll
  }

  @doc """
  Send message to receiver using define provider.
  """
  @spec send_message(WAMessage.t(), map()) :: {:ok, WAMessage.t()} | {:error, String.t()}
  def send_message(message, attrs) do
    message = Repo.preload(message, :media)

    Logger.info(
      "Sending message: type: '#{message.type}', contact_id: '#{message.contact_id}', message_id: '#{message.id}'"
    )

    with {:ok, _} <-
           apply(
             Glific.Providers.Maytapi.WAMessages,
             @type_to_token[message.type],
             [message, attrs]
           ) do
      :telemetry.execute(
        [:glific, :wa_message, :sent],
        # currently we are not measuring latency
        %{duration: 1},
        %{
          type: message.type,
          contact_id: message.contact_id,
          organization_id: message.organization_id
        }
      )

      Communications.publish_data(
        message,
        :sent_wa_group_message,
        message.organization_id
      )

      {:ok, message}
    end
  rescue
    _ ->
      log_error(message, "Could not send message to contact: Check maytapi Setting")
  end

  @doc """
  Callback when we receive a message from whatsapp group providers.

  Group inbounds are accepted only on the group's primary managed phone — any
  webhook delivered to a non-primary phone is dropped. DMs, brand-new groups
  (no `wa_group` row yet), groups with no primary set, and webhooks delivered
  to an unknown receiver all fail open and are processed normally.
  """
  @spec receive_message(map(), atom()) :: :ok | {:error, String.t()}
  def receive_message(%{organization_id: organization_id} = message_params, type \\ :text) do
    Logger.info("Received message: type: '#{type}', id: '#{message_params[:bsp_id]}'")

    cond do
      duplicate_inbound?(message_params[:bsp_id]) ->
        Logger.info(
          "Skipping inbound: bsp_id '#{message_params[:bsp_id]}' already stored in org #{organization_id}"
        )

        :ok

      non_primary_receiver?(message_params, organization_id) ->
        :ok

      true ->
        {:ok, contact} =
          message_params.sender
          |> Map.put(:organization_id, organization_id)
          |> Contacts.maybe_create_contact()

        do_receive_message(contact, message_params, type)
    end
  end

  # Should we drop this inbound? Returns true only when we're sure another
  # managed phone is the primary for this group (so this one is a duplicate
  # echo). Returns false — meaning "keep the message" — unknown
  # receivers, brand-new groups we've never seen, and groups that don't have
  # a primary set yet. We'd rather store a message we didn't strictly need
  # than silently lose a real one; the no-primary case is logged loudly so
  # we can spot data drift.
  @spec non_primary_receiver?(map(), non_neg_integer()) :: boolean()
  defp non_primary_receiver?(%{is_dm: true}, _org_id), do: false

  defp non_primary_receiver?(%{receiver: receiver}, _org_id) when receiver in [nil, ""],
    do: false

  defp non_primary_receiver?(
         %{receiver: receiver, wa_group_bsp_id: group_bsp_id},
         org_id
       ) do
    with {:ok, %{id: managed_phone_id}} <- WAManagedPhones.fetch_by_phone(receiver),
         %WAGroup{id: group_id} <- WAGroups.fetch_oldest_wa_group(group_bsp_id) do
      case primary_managed_phone_id(group_id) do
        ^managed_phone_id ->
          false

        nil ->
          Logger.warning(
            "Group #{group_bsp_id} (org #{org_id}) has no primary phone; processing inbound on #{receiver} anyway"
          )

          false

        _other ->
          Logger.info(
            "Dropping inbound on #{receiver}: a different managed phone is primary for group #{group_bsp_id} (org #{org_id})"
          )

          true
      end
    else
      _ -> false
    end
  end

  defp non_primary_receiver?(_message_params, _org_id), do: false

  @spec primary_managed_phone_id(non_neg_integer()) :: non_neg_integer() | nil
  defp primary_managed_phone_id(group_id) do
    WAGroupPhone
    |> where(
      [wa_group_phone],
      wa_group_phone.wa_group_id == ^group_id and wa_group_phone.is_primary == true and
        wa_group_phone.is_active == true
    )
    |> select([wa_group_phone], wa_group_phone.wa_managed_phone_id)
    |> limit(1)
    |> Repo.one()
  end

  # In multi-phone orgs Maytapi can retry the same webhook delivery; the
  # bsp_id is identical across retries, so a fetch_by it catches the duplicate.
  # Missing or nil bsp_id falls through — should not happen in practice but
  # we don't want to dedup on a nil key.
  @spec duplicate_inbound?(String.t() | nil) :: boolean()
  defp duplicate_inbound?(nil), do: false
  defp duplicate_inbound?(""), do: false

  defp duplicate_inbound?(bsp_id) do
    case Repo.fetch_by(WAMessage, %{bsp_id: bsp_id}) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Callback to update the provider status for a message
  """
  @spec update_bsp_status(String.t(), atom(), non_neg_integer(), String.t() | nil) :: any()
  def update_bsp_status(bsp_message_id, bsp_status, org_id, whatsapp_id \\ nil) do
    updates =
      [bsp_status: bsp_status, updated_at: DateTime.utc_now()]
      |> put_whatsapp_key_id(WAMessage.whatsapp_key_id(whatsapp_id))

  @spec update_bsp_status(String.t(), atom(), non_neg_integer(), String.t() | nil) :: any()
  def update_bsp_status(bsp_message_id, bsp_status, org_id, whatsapp_id \\ nil) do
    updates =
      [bsp_status: bsp_status, updated_at: DateTime.utc_now()]
      |> put_whatsapp_key_id(WAMessage.whatsapp_key_id(whatsapp_id))

    WAMessage
    |> where([wa_msg], wa_msg.bsp_id == ^bsp_message_id and wa_msg.organization_id == ^org_id)
    |> Repo.update_all(set: updates)
  end

  @spec put_whatsapp_key_id(keyword(), String.t() | nil) :: keyword()
  defp put_whatsapp_key_id(updates, nil), do: updates
  defp put_whatsapp_key_id(updates, key_id), do: Keyword.put(updates, :whatsapp_key_id, key_id)

  @doc """
  Fetches the group message a Maytapi event refers to by its WhatsApp message id
  """
  @spec fetch_by_whatsapp_id(String.t() | nil, non_neg_integer()) ::
          {:ok, WAMessage.t()} | {:error, :not_found | :missing_parent_id}
  def fetch_by_whatsapp_id(whatsapp_id, org_id)
      when is_binary(whatsapp_id) and whatsapp_id != "" do
    WAMessage
    |> where([wa_msg], wa_msg.organization_id == ^org_id)
    |> match_whatsapp_id(whatsapp_id, WAMessage.whatsapp_key_id(whatsapp_id))
    |> order_by([wa_msg], desc: wa_msg.id)
    |> limit(1)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      wa_message -> {:ok, wa_message}
    end
  end

  def fetch_by_whatsapp_id(_whatsapp_id, _org_id), do: {:error, :missing_parent_id}

  # The participant part of a WhatsApp id can switch between @c.us and @lid, so
  # match on the key id; the bsp_id match covers rows stored before key ids existed.
  @spec match_whatsapp_id(Ecto.Query.t(), String.t(), String.t() | nil) :: Ecto.Query.t()
  defp match_whatsapp_id(query, whatsapp_id, nil),
    do: where(query, [wa_msg], wa_msg.bsp_id == ^whatsapp_id)

  defp match_whatsapp_id(query, whatsapp_id, key_id) do
    where(
      query,
      [wa_msg],
      wa_msg.whatsapp_key_id == ^key_id or wa_msg.bsp_id == ^whatsapp_id
    )
    |> Repo.update_all(set: updates)
  end

  @spec put_whatsapp_key_id(keyword(), String.t() | nil) :: keyword()
  defp put_whatsapp_key_id(updates, nil), do: updates
  defp put_whatsapp_key_id(updates, key_id), do: Keyword.put(updates, :whatsapp_key_id, key_id)

  @doc """
  Fetches the group message a Maytapi event refers to by its WhatsApp message id
  """
  @spec fetch_by_whatsapp_id(String.t() | nil, non_neg_integer()) ::
          {:ok, WAMessage.t()} | {:error, :not_found | :missing_parent_id}
  def fetch_by_whatsapp_id(whatsapp_id, org_id)
      when is_binary(whatsapp_id) and whatsapp_id != "" do
    WAMessage
    |> where([wa_msg], wa_msg.organization_id == ^org_id)
    |> match_whatsapp_id(whatsapp_id, WAMessage.whatsapp_key_id(whatsapp_id))
    |> order_by([wa_msg], desc: wa_msg.id)
    |> limit(1)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      wa_message -> {:ok, wa_message}
    end
  end

  def fetch_by_whatsapp_id(_whatsapp_id, _org_id), do: {:error, :missing_parent_id}

  # The participant part of a WhatsApp id can switch between @c.us and @lid, so
  # match on the key id; the bsp_id match covers rows stored before key ids existed.
  @spec match_whatsapp_id(Ecto.Query.t(), String.t(), String.t() | nil) :: Ecto.Query.t()
  defp match_whatsapp_id(query, whatsapp_id, nil),
    do: where(query, [wa_msg], wa_msg.bsp_id == ^whatsapp_id)

  defp match_whatsapp_id(query, whatsapp_id, key_id) do
    where(
      query,
      [wa_msg],
      wa_msg.whatsapp_key_id == ^key_id or wa_msg.bsp_id == ^whatsapp_id
    )
  end

  @doc """
  Callback to update the provider error status for a message
  """
  @spec update_bsp_error_status(String.t(), map(), non_neg_integer()) :: any()
  def update_bsp_error_status(bsp_message_id, error_details, org_id) do
    WAMessage
    |> where([wa_msg], wa_msg.bsp_id == ^bsp_message_id and wa_msg.organization_id == ^org_id)
    |> Repo.update_all(
      set: [bsp_status: :error, updated_at: DateTime.utc_now(), errors: error_details]
    )
  end

  @spec log_error(WAMessage.t(), String.t()) :: {:error, String.t()}
  defp log_error(message, reason) do
    {:ok, _} = WAMessages.update_message(message, %{status: :error})
    {:error, reason}
  end

  @spec do_receive_message(Contact.t(), map(), atom()) :: :ok | {:error, String.t()}
  defp do_receive_message(contact, message_params, type) do
    {:ok, contact} = Contacts.set_session_status(contact, :session)

    metadata = create_message_metadata(contact, message_params, type)

    message_params =
      message_params
      |> Map.merge(metadata)
      |> Map.put_new(:flow, :inbound)
      |> Map.put_new(:bsp_status, :delivered)
      |> Map.put_new(:status, :received)

    # publish a telemetry event about the message being received
    :telemetry.execute(
      [:glific, :wa_message, :received],
      # currently we are not measuring latency
      %{duration: 1},
      metadata
    )

    case type do
      :text -> receive_text(message_params)
      :location -> receive_location(message_params)
      :poll -> receive_poll(message_params)
      _ -> receive_media(message_params)
    end
  end

  # handler for receiving the text message
  @spec receive_text(map()) :: :ok
  defp receive_text(message_params) do
    message_params
    |> WAMessages.create_message()
    |> Communications.publish_data(
      :received_wa_group_message,
      message_params.organization_id
    )

    :ok
  end

  # handler for receiving the media (image|video|audio|document|sticker)  message
  @spec receive_media(map()) :: :ok
  defp receive_media(message_params) do
    {:ok, message_media} =
      message_params
      |> Map.put_new(:flow, :inbound)
      |> Messages.create_message_media()

    message_params
    |> Map.put(:media_id, message_media.id)
    |> WAMessages.create_message()
    |> Communications.publish_data(
      :received_wa_group_message,
      message_params.organization_id
    )

    :ok
  end

  # handler for receiving the location message
  @spec receive_location(map()) :: :ok
  defp receive_location(message_params) do
    {:ok, message} = WAMessages.create_message(message_params)

    message_params
    |> Map.put(:contact_id, message_params.contact_id)
    |> Map.put(:wa_message_id, message.id)
    |> Contacts.create_location()

    message
    |> Communications.publish_data(:received_wa_group_message, message_params.organization_id)

    :ok
  end

  # handler for receiving the poll response
  @spec receive_poll(map()) :: :ok
  defp receive_poll(message_params) do
    message_params
    |> Map.put_new(:flow, :inbound)
    |> WAMessages.create_message()
    |> Communications.publish_data(
      :received_wa_group_message,
      message_params.organization_id
    )

    :ok
  end

  @spec create_message_metadata(Contact.t(), map(), atom()) :: map()
  defp create_message_metadata(contact, %{is_dm: is_dm} = message_params, type) do
    wa_managed_phone_id = resolve_receiver(message_params)
    wa_group_id = fetch_wa_group_id(wa_managed_phone_id, message_params)

    %{
      type: type,
      contact_id: contact.id,
      is_dm: is_dm,
      organization_id: contact.organization_id,
      wa_group_id: wa_group_id,
      wa_managed_phone_id: wa_managed_phone_id
    }
  end

  # Resolve the `receiver` phone number from the webhook into our managed
  # phone's id. If the receiver doesn't match any wa_managed_phone for the
  # org (rare — typically means the phone was removed since the webhook was
  # queued), log a warning and return nil. The message still gets stored,
  # just without phone attribution.
  @spec resolve_receiver(map()) :: non_neg_integer() | nil
  defp resolve_receiver(%{organization_id: organization_id, receiver: receiver})
       when receiver in [nil, ""] do
    Logger.warning(
      "Inbound webhook arrived without a receiver (org #{organization_id}); storing the message without phone attribution"
    )

    nil
  end

  defp resolve_receiver(%{organization_id: organization_id, receiver: receiver}) do
    case WAManagedPhones.fetch_by_phone(receiver) do
      {:ok, %{id: id}} ->
        id

      {:error, _} ->
        Logger.warning(
          "Inbound webhook receiver '#{receiver}' (org #{organization_id}) doesn't match any of our managed phones; storing the message without phone attribution"
        )

        nil
    end
  end

  @spec fetch_wa_group_id(non_neg_integer() | nil, map()) :: nil | non_neg_integer()
  defp fetch_wa_group_id(_wa_managed_phone_id, %{is_dm: true} = _message_params), do: nil

  defp fetch_wa_group_id(nil, _message_params), do: nil

  defp fetch_wa_group_id(wa_managed_phone_id, message_params) do
    # Some Maytapi webhooks (notably for brand-new groups) arrive with no
    # conversation_name. WAGroup requires a label, so fall back to the
    # bsp_id; the sync job will overwrite it once the real name is known.
    label =
      if message_params.group_name in [nil, ""],
        do: message_params.wa_group_bsp_id,
        else: message_params.group_name

    {:ok, wa_group} =
      WAGroups.maybe_create_group(%{
        organization_id: message_params.organization_id,
        wa_managed_phone_id: wa_managed_phone_id,
        bsp_id: message_params.wa_group_bsp_id,
        label: label
      })

    wa_group.id
  end

  @doc """
  handler for receiving the reaction message
  """
  @spec receive_reaction_msg(map(), non_neg_integer()) ::
          {:ok, WaReaction.t() | :removed | :non_primary_receiver | :managed_phone_reactor}
          | {:error, Ecto.Changeset.t() | atom()}
  @spec receive_reaction_msg(map(), non_neg_integer()) ::
          {:ok, WaReaction.t() | :removed | :non_primary_receiver | :managed_phone_reactor}
          | {:error, Ecto.Changeset.t() | atom()}
  def receive_reaction_msg(params, org_id) do
    cond do
      non_primary_reaction_receiver?(params, org_id) ->
        {:ok, :non_primary_receiver}

      # another managed phone in the same group reports our own phone's reaction with
      # fromMe false, and saving it would add the org's own number as a group member
      managed_phone_reactor?(params["reactorId"]) ->
        Instrumentation.track_receive("reaction_from_managed_phone", org_id)
        {:ok, :managed_phone_reactor}

      true ->
        save_or_retry_reaction(params, org_id)
    end
  end

  @spec non_primary_reaction_receiver?(map(), non_neg_integer()) :: boolean()
  defp non_primary_reaction_receiver?(%{"receiver" => receiver, "chatId" => group_bsp_id}, org_id)
       when is_binary(group_bsp_id),
       do: non_primary_receiver?(%{receiver: receiver, wa_group_bsp_id: group_bsp_id}, org_id)

  defp non_primary_reaction_receiver?(_params, _org_id), do: false

  @spec managed_phone_reactor?(String.t() | nil) :: boolean()
  defp managed_phone_reactor?(reactor_id) do
    with {:ok, phone} <- reactor_phone(reactor_id),
         {:ok, _managed_phone} <- WAManagedPhones.fetch_by_phone(phone) do
      true
    else
      _ -> false
    end
  end

  @spec save_or_retry_reaction(map(), non_neg_integer()) ::
          {:ok, WaReaction.t() | :removed} | {:error, Ecto.Changeset.t() | atom()}
  defp save_or_retry_reaction(params, org_id) do
    case save_reaction(params, org_id) do
      {:ok, _reaction} = result ->
        # this event is newer than any retry still waiting for the same reactor and message
        PendingReactionWorker.cancel_pending(params, org_id)
        result

      # the parent message can be stored after its reaction arrives, so the lookup is retried later
      {:error, :not_found} = error ->
        PendingReactionWorker.enqueue(params, org_id)
        error

      {:error, reason} = error ->
        skip_reaction(reason, org_id)
        error
    end
  end

  @doc """
  Saves a reaction against the group message it refers to, or removes it when the reaction is empty
  """
  @spec save_reaction(map(), non_neg_integer()) ::
          {:ok, WaReaction.t() | :removed} | {:error, Ecto.Changeset.t() | atom()}
  def save_reaction(params, org_id) do
    if params["reaction"] in [nil, ""],
      do: remove_reaction(params, org_id),
      else: add_reaction(params, org_id)
  end

  @spec add_reaction(map(), non_neg_integer()) ::
          {:ok, WaReaction.t()} | {:error, Ecto.Changeset.t() | atom()}
  defp add_reaction(params, org_id) do
    with {:ok, phone} <- reactor_phone(params["reactorId"]),
         {:ok, context_message} <- fetch_by_whatsapp_id(params["msgId"], org_id),
         {:ok, contact} <-
           Contacts.maybe_create_contact(%{
             phone: phone,
             contact_type: "WA",
             organization_id: org_id
           }),
         {:ok, _contact_wa_group} <-
           ContactWAGroups.create_contact_wa_group(%{
             contact_id: contact.id,
             wa_group_id: context_message.wa_group_id,
             organization_id: org_id
           }) do
      WaReaction.create_wa_reaction(%{
        reaction: params["reaction"],
    cond do
      non_primary_reaction_receiver?(params, org_id) ->
        {:ok, :non_primary_receiver}

      # another managed phone in the same group reports our own phone's reaction with
      # fromMe false, and saving it would add the org's own number as a group member
      managed_phone_reactor?(params["reactorId"]) ->
        Instrumentation.track_receive("reaction_from_managed_phone", org_id)
        {:ok, :managed_phone_reactor}

      true ->
        save_or_retry_reaction(params, org_id)
    end
  end

  @spec non_primary_reaction_receiver?(map(), non_neg_integer()) :: boolean()
  defp non_primary_reaction_receiver?(%{"receiver" => receiver, "chatId" => group_bsp_id}, org_id)
       when is_binary(group_bsp_id),
       do: non_primary_receiver?(%{receiver: receiver, wa_group_bsp_id: group_bsp_id}, org_id)

  defp non_primary_reaction_receiver?(_params, _org_id), do: false

  @spec managed_phone_reactor?(String.t() | nil) :: boolean()
  defp managed_phone_reactor?(reactor_id) do
    with {:ok, phone} <- reactor_phone(reactor_id),
         {:ok, _managed_phone} <- WAManagedPhones.fetch_by_phone(phone) do
      true
    else
      _ -> false
    end
  end

  @spec save_or_retry_reaction(map(), non_neg_integer()) ::
          {:ok, WaReaction.t() | :removed} | {:error, Ecto.Changeset.t() | atom()}
  defp save_or_retry_reaction(params, org_id) do
    case save_reaction(params, org_id) do
      {:ok, _reaction} = result ->
        # this event is newer than any retry still waiting for the same reactor and message
        PendingReactionWorker.cancel_pending(params, org_id)
        result

      # the parent message can be stored after its reaction arrives, so the lookup is retried later
      {:error, :not_found} = error ->
        PendingReactionWorker.enqueue(params, org_id)
        error

      {:error, reason} = error ->
        skip_reaction(reason, org_id)
        error
    end
  end

  @doc """
  Saves a reaction against the group message it refers to, or removes it when the reaction is empty
  """
  @spec save_reaction(map(), non_neg_integer()) ::
          {:ok, WaReaction.t() | :removed} | {:error, Ecto.Changeset.t() | atom()}
  def save_reaction(params, org_id) do
    if params["reaction"] in [nil, ""],
      do: remove_reaction(params, org_id),
      else: add_reaction(params, org_id)
  end

  @spec add_reaction(map(), non_neg_integer()) ::
          {:ok, WaReaction.t()} | {:error, Ecto.Changeset.t() | atom()}
  defp add_reaction(params, org_id) do
    with {:ok, phone} <- reactor_phone(params["reactorId"]),
         {:ok, context_message} <- fetch_by_whatsapp_id(params["msgId"], org_id),
         {:ok, contact} <-
           Contacts.maybe_create_contact(%{
             phone: phone,
             contact_type: "WA",
             organization_id: org_id
           }),
         {:ok, _contact_wa_group} <-
           ContactWAGroups.create_contact_wa_group(%{
             contact_id: contact.id,
             wa_group_id: context_message.wa_group_id,
             organization_id: org_id
           }) do
      WaReaction.create_wa_reaction(%{
        reaction: params["reaction"],
        wa_message_id: context_message.id,
        contact_id: contact.id,
        bsp_id: params["reactionId"],
        bsp_id: params["reactionId"],
        organization_id: org_id
      })
    end
  end

  @spec remove_reaction(map(), non_neg_integer()) :: {:ok, :removed} | {:error, atom()}
  defp remove_reaction(params, org_id) do
    with {:ok, phone} <- reactor_phone(params["reactorId"]),
         {:ok, context_message} <- fetch_by_whatsapp_id(params["msgId"], org_id) do
      delete_contact_reaction(context_message.id, phone)
      Instrumentation.track_receive("reaction_removed", org_id)
      {:ok, :removed}
    end
  end

  # a reactor we have never stored cannot have a reaction to delete
  @spec delete_contact_reaction(non_neg_integer(), String.t()) :: {non_neg_integer(), nil}
  defp delete_contact_reaction(wa_message_id, phone) do
    case Contacts.fetch_by_identity(:whatsapp, phone) do
      {:ok, contact} -> WaReaction.delete_wa_reaction(wa_message_id, contact.id)
      {:error, _reason} -> {0, nil}
    end
  end

  @doc """
  Records a reaction that could not be saved
  """
  @spec skip_reaction(any(), non_neg_integer()) :: :ok
  def skip_reaction(reason, org_id) do
    Instrumentation.track_action("receive_reaction", :failure, org_id)

    Logger.info(
      "Skipping Maytapi reaction for org #{org_id}: #{Glific.SafeLog.safe_inspect(reason)}"
    )
  end

  # reactorId arrives as "<phone>@c.us" in ack events and as a bare phone in message events
  @spec reactor_phone(String.t() | nil) :: {:ok, String.t()} | {:error, :unresolved_reactor}
  defp reactor_phone(reactor_id) when is_binary(reactor_id) do
    case String.split(reactor_id, "@") do
      [phone, domain] when phone != "" and domain != "lid" -> {:ok, phone}
      [phone] when phone != "" -> {:ok, phone}
      _ -> {:error, :unresolved_reactor}
    end
  end

  defp reactor_phone(_reactor_id), do: {:error, :unresolved_reactor}

  @doc """
  Sets the vote count a Maytapi poll vote reports, publishes the poll and schedules a full refresh
  """
  @spec receive_poll_vote(map(), non_neg_integer()) ::
          {:ok, WAMessage.t()} | {:error, Ecto.Changeset.t() | atom()}
  def receive_poll_vote(params, org_id) do
    with {:ok, option} <- vote_option(params["option"]),
         {:ok, poll} <- fetch_by_whatsapp_id(params["msgId"], org_id),
         {:ok, _job} <- PollVoteRefreshWorker.enqueue(poll.id, org_id),
         {:ok, poll} <- set_option_votes(poll.id, option) do
      publish_message_status(poll)
      {:ok, poll}
    else
      {:error, reason} = error ->
        Instrumentation.track_action("receive_poll_vote", :failure, org_id)

        Logger.info(
          "Skipping Maytapi poll vote for org #{org_id}: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        error
    end
  end

  @spec vote_option(any()) :: {:ok, map()} | {:error, :missing_vote_option}
  defp vote_option(%{"name" => name, "votes" => votes} = option)
       when is_binary(name) and is_integer(votes),
       do: {:ok, option}

  defp vote_option(_option), do: {:error, :missing_vote_option}

  @spec set_option_votes(non_neg_integer(), map()) ::
          {:ok, WAMessage.t()} | {:error, Ecto.Changeset.t() | atom()}
  defp set_option_votes(poll_id, option),
    do: update_locked_poll(poll_id, &put_option_votes(&1, option))

  # vote events and refreshes for the same poll can run at once, so the row is locked to keep
  # one from overwriting the other's change
  @spec update_locked_poll(non_neg_integer(), (map() | nil -> {:ok, map()} | {:error, atom()})) ::
          {:ok, WAMessage.t()} | {:error, Ecto.Changeset.t() | atom()}
  defp update_locked_poll(poll_id, update_content) do
    Repo.transaction(fn ->
      poll =
        WAMessage
        |> where([wa_msg], wa_msg.id == ^poll_id)
        |> lock("FOR UPDATE")
        |> Repo.one()

      with {:ok, poll_content} <- update_content.(poll.poll_content),
           {:ok, poll} <- WAMessages.update_message(poll, %{poll_content: poll_content}) do
        poll
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Replaces a poll's options with the options, vote counts and voters Maytapi currently reports
  """
  @spec refresh_poll(non_neg_integer(), non_neg_integer()) ::
          {:ok, WAMessage.t()} | {:error, Ecto.Changeset.t() | atom() | String.t()}
  def refresh_poll(poll_id, org_id) do
    with {:ok, poll} <- Repo.fetch_by(WAMessage, %{id: poll_id, organization_id: org_id}),
         {:ok, phone_id} <- poll_phone_id(poll),
         {:ok, message} <- ApiClient.get_message(org_id, phone_id, poll.bsp_id),
         {:ok, options} <- poll_options(message),
         {:ok, poll} <-
           update_locked_poll(poll.id, &{:ok, Map.put(&1 || %{}, "options", options)}) do
      publish_message_status(poll)
      {:ok, poll}
    else
      {:error, reason} = error ->
        Instrumentation.track_action("refresh_poll", :failure, org_id)

        Logger.info(
          "Could not refresh Maytapi poll #{poll_id} for org #{org_id}: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        error
    end
  end

  @spec poll_phone_id(WAMessage.t()) ::
          {:ok, non_neg_integer()} | {:error, :missing_managed_phone}
  defp poll_phone_id(poll) do
    case Repo.preload(poll, :wa_managed_phone).wa_managed_phone do
      %{phone_id: phone_id} when is_integer(phone_id) -> {:ok, phone_id}
      _ -> {:error, :missing_managed_phone}
    end
  end

  # an empty option list would wipe the stored result, so it is treated as a failed fetch
  @spec poll_options(map()) :: {:ok, [map()]} | {:error, :missing_poll_options}
  defp poll_options(%{"options" => [_ | _] = options}) do
    {:ok,
     Enum.map(options, fn option ->
       %{
         "id" => option["id"],
         "name" => option["name"],
         "votes" => option["votes"] || 0,
         "voters" => Enum.map(option["voters"] || [], &voter_phone/1)
       }
     end)}
  end

  defp poll_options(_message), do: {:error, :missing_poll_options}

  # voters arrive as "<phone>@c.us"; a voter WhatsApp did not share a number for keeps its @lid id
  @spec voter_phone(String.t()) :: String.t()
  defp voter_phone(voter) do
    case String.split(voter, "@") do
      [phone, "c.us"] -> phone
      _ -> voter
    end
  end

  # options are matched by name because poll option names are unique within a poll
  @spec put_option_votes(map() | nil, map()) :: {:ok, map()} | {:error, :unknown_poll_option}
  defp put_option_votes(poll_content, %{"name" => name, "votes" => votes}) do
    options = (poll_content || %{})["options"] || []

    if Enum.any?(options, &(&1["name"] == name)) do
      options =
        Enum.map(options, fn
          %{"name" => ^name} = stored_option -> Map.put(stored_option, "votes", votes)
          stored_option -> stored_option
        end)

      {:ok, Map.put(poll_content, "options", options)}
    else
      {:error, :unknown_poll_option}
    end
  end

  @spec publish_message_status(WAMessage.t()) :: any()
  defp publish_message_status(message) do
    Repo.preload(message, [:contact])
    |> Communications.publish_data(
      :update_wa_message_status,
      message.organization_id
    )
  end
end
