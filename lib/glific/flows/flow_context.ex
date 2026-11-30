defmodule Glific.Flows.FlowContext do
  @moduledoc """
  When we are running a flow, we are running it in the context of a
  contact and/or a conversation (or other Glific data types). Let encapsulate
  this in a module and isolate the flow from the other aspects of Glific
  """

  use Ecto.Schema
  use Gettext, backend: GlificWeb.Gettext

  import Ecto.Changeset
  import Ecto.Query
  require Logger

  alias __MODULE__
  alias Glific.Contacts
  alias Glific.Contacts.Contact
  alias Glific.Enums.MessageChannel
  alias Glific.Flows
  alias Glific.Flows.Flow
  alias Glific.Flows.FlowResult
  alias Glific.Flows.MessageBroadcast
  alias Glific.Flows.MessageVarParser
  alias Glific.Flows.Node
  alias Glific.Flows.WakeupWorker
  alias Glific.Flows.Webhook
  alias Glific.Flows.WebhookLog
  alias Glific.Flows.Webhooks.{Instrumentation, Registry}
  alias Glific.Groups.WAGroup
  alias Glific.Groups.WAGroups
  alias Glific.Messages
  alias Glific.Messages.Message
  alias Glific.Notifications
  alias Glific.Partners.Organization
  alias Glific.Profiles.Profile
  alias Glific.Repo

  @required_fields [:flow_id, :flow_uuid, :status, :organization_id]
  @optional_fields [
    :contact_id,
    :node_uuid,
    :parent_id,
    :results,
    :wakeup_at,
    :is_background_flow,
    :is_await_result,
    :is_killed,
    :completed_at,
    :delay,
    :uuids_seen,
    :uuid_map,
    :recent_inbound,
    :recent_outbound,
    :message_broadcast_id,
    :profile_id,
    :reason,
    :node,
    :wa_group_id,
    :channel
  ]

  # we store one more than the number of messages specified here
  @max_message_len 11

  @type t :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          uuid_map: map() | nil,
          results: map() | nil,
          contact_id: non_neg_integer | nil,
          contact: Contact.t() | Ecto.Association.NotLoaded.t() | nil,
          last_message: Message.t() | nil,
          flow_id: non_neg_integer | nil,
          flow_uuid: Ecto.UUID.t() | nil,
          flow: Flow.t() | Ecto.Association.NotLoaded.t() | nil,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          status: String.t() | nil,
          channel: atom() | nil,
          parent_id: non_neg_integer | nil,
          parent: FlowContext.t() | Ecto.Association.NotLoaded.t() | nil,
          message_broadcast_id: non_neg_integer | nil,
          message_broadcast: Message.t() | Ecto.Association.NotLoaded.t() | nil,
          profile_id: non_neg_integer | nil,
          profile: Profile.t() | Ecto.Association.NotLoaded.t() | nil,
          wa_group_id: non_neg_integer | nil,
          wa_group: WAGroup.t() | Ecto.Association.NotLoaded.t() | nil,
          node_uuid: Ecto.UUID.t() | nil,
          node: Node.t() | nil,
          delay: integer,
          uuids_seen: map(),
          recent_inbound: [map()] | [],
          recent_outbound: [map()] | [],
          wakeup_at: :utc_datetime | nil,
          is_background_flow: boolean,
          is_await_result: boolean,
          is_killed: boolean,
          completed_at: :utc_datetime | nil,
          inserted_at: :utc_datetime | nil,
          updated_at: :utc_datetime | nil
        }

  schema "flow_contexts" do
    field(:uuid_map, :map, virtual: true)
    field(:node, :map, virtual: true)

    field(:results, :map, default: %{})

    field(:node_uuid, Ecto.UUID)
    field(:flow_uuid, Ecto.UUID)

    field(:status, :string, default: "published")

    # Mapped here rather than in #5660, which added the column but had nothing reading it. The
    # value decides which channel a flow's history events and outbound sends are attributed to,
    # so it has to survive a reload rather than being re-derived per call site.
    field(:channel, MessageChannel, default: :whatsapp)

    field(:wakeup_at, :utc_datetime, default: nil)
    field(:completed_at, :utc_datetime, default: nil)

    field(:is_background_flow, :boolean, default: false)
    field(:is_await_result, :boolean, default: false)
    field(:is_killed, :boolean, default: false)
    field(:reason, :string, default: nil)

    field(:delay, :integer, default: 0, virtual: true)

    # keep a map of all uuids we encounter (start with flows)
    # this allows to to detect infinite loops and abort
    field(:uuids_seen, :map, default: %{}, virtual: true)

    field(:recent_inbound, {:array, :map}, default: [])
    field(:recent_outbound, {:array, :map}, default: [])

    field(:last_message, :map, virtual: true)

    belongs_to(:contact, Contact)
    belongs_to(:flow, Flow)
    belongs_to(:organization, Organization)
    belongs_to(:parent, FlowContext, foreign_key: :parent_id)
    belongs_to(:profile, Profile)
    # the originating group message which kicked off this flow if any
    belongs_to(:message_broadcast, MessageBroadcast)
    belongs_to(:wa_group, WAGroup)
    timestamps(type: :utc_datetime)
  end

  @doc """
  Standard changeset pattern we use for all data types
  """
  @spec changeset(FlowContext.t(), map()) :: Ecto.Changeset.t()
  def changeset(context, attrs) do
    context
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_contact_and_wa_groups(context)
    |> foreign_key_constraint(:contact_id)
    |> foreign_key_constraint(:flow_id)
    |> foreign_key_constraint(:parent_id)
  end

  @doc """
  Create a FlowContext
  """
  @spec create_flow_context(map()) :: {:ok, FlowContext.t()} | {:error, Ecto.Changeset.t()}
  def create_flow_context(attrs \\ %{}) do
    %FlowContext{}
    |> FlowContext.changeset(attrs)
    |> Repo.insert()
  end

  @doc false
  @spec update_flow_context(FlowContext.t(), map()) ::
          {:ok, FlowContext.t()} | {:error, Ecto.Changeset.t()}
  def update_flow_context(context, attrs) do
    context
    |> FlowContext.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Generate a notification having all the flow context data.
  """
  @spec notification(FlowContext.t(), String.t()) :: nil
  def notification(context, message) do
    context = Repo.preload(context, [:flow])
    Logger.info(message)

    {:ok, _} =
      Notifications.create_notification(%{
        category: "Flow",
        message: message,
        severity: Notifications.types().warning,
        organization_id: context.organization_id,
        entity: %{
          contact_id: context.contact_id,
          flow_id: context.flow_id,
          flow_uuid: context.flow.uuid,
          parent_id: context.parent_id,
          name: context.flow.name,
          node_uuid: context.node_uuid
        }
      })

    nil
  end

  @doc """
  Resets all the context for the user when we hit an error. This can potentially
  prevent an infinite loop from happening if flows are connected in a cycle
  """
  @spec reset_all_contexts(FlowContext.t(), String.t()) :: FlowContext.t() | nil
  def reset_all_contexts(context, message) do
    # lets skip logging and notifications for things that occur quite often
    if !Glific.ignore_error?(message) do
      Logger.info(message)
      notification(context, message)
    end

    # lets reset the entire flow tree complete if this context is a child
    # Scoped to this context's channel so a web-flow error doesn't complete the contact's
    # WhatsApp flow tree, or vice versa.
    if context.parent_id,
      do:
        mark_flows_complete(context,
          source: "reset_all_contexts",
          event_meta: %{
            context_id: context.id,
            message: message
          }
        )

    # lets reset the current context and return the reset context
    reset_one_context(context,
      is_killed: true,
      source: "reset_all_contexts",
      event_meta: %{
        message: message
      }
    )
  end

  @doc """
  Reset this context, but don't follow parent context tail. This is used
  for tail call optimization
  """
  @spec reset_one_context(FlowContext.t(), Keyword.t()) :: FlowContext.t()
  def reset_one_context(context, opts \\ []) do
    is_killed = Keyword.get(opts, :is_killed, false)
    message = get_in(opts, [:event_meta, :message])
    parent_id = get_in(opts, [:event_meta, :parent_id])
    source = Keyword.get(opts, :source, "")

    event_label =
      cond do
        !is_nil(message) && source == "reset_all_contexts" ->
          "Flow terminated abruptly"

        !is_nil(parent_id) ->
          "Child Flow Completed"

        true ->
          "Flow Completed"
      end

    {:ok, context} =
      update_flow_context(
        context,
        %{
          completed_at: DateTime.utc_now(),
          is_killed: is_killed,
          reason: if(is_killed == true, do: event_label, else: nil)
        }
      )

    if context.wa_group_id != nil do
      Repo.preload(context, [:flow, :wa_group])
    else
      :telemetry.execute(
        [:glific, :flow, :stop],
        %{},
        %{
          id: context.flow_id,
          context_id: context.id,
          contact_id: context.contact_id,
          organization_id: context.organization_id
        }
      )

      context = Repo.preload(context, [:flow, :contact])

      {:ok, _} =
        Contacts.capture_history(context.contact, :contact_flow_ended, %{
          event_label: event_label,
          channel: context.channel,
          event_meta:
            %{
              context_id: context.id,
              source: Keyword.get(opts, :source, ""),
              flow: %{
                id: context.flow.id,
                name: context.flow.name,
                uuid: context.flow.uuid
              }
            }
            |> Map.merge(Keyword.get(opts, :event_meta, %{}))
        })

      context
    end
  end

  @doc """
  Resets the context and sends control back to the parent context
  if one exists
  """
  @min_delay 2

  @spec reset_context(FlowContext.t()) :: FlowContext.t() | nil
  def reset_context(context) do
    Logger.info("Ending Flow: id: '#{context.flow_id}', contact_id: '#{context.contact_id}'")

    # we first update this entry with the completed at time
    context =
      reset_one_context(context,
        source: "reset_context",
        event_meta: %{
          parent_id: context.parent_id
        }
      )

    # check if context has a parent_id, if so, we need to
    # load that context and keep going
    if context.parent_id do
      # we load the parent context, and resume it with a message of "Completed"
      parent =
        active_context(context.contact_id, channel: context.channel, parent_id: context.parent_id)

      # ensure the parent is still active. If the parent completed (or was terminated)
      # we don't get back a valid parent
      if parent do
        Logger.info(
          "Resuming Parent Flow: id: '#{parent.flow_id}', contact_id: '#{context.contact_id}'"
        )

        ## add delay so that it does not execute the message before sub flows
        ## adding this line separately so that we can easily identify this in different cases.

        parent = Map.put(parent, :delay, max(context.delay + @min_delay, @min_delay))

        parent
        |> load_context(Flow.get_flow(context.organization_id, parent.flow_uuid, context.status))
        |> merge_child_results(context)
        |> step_forward(Messages.create_temp_message(context.organization_id, "completed"))
      end
    end

    # return the original context, which is now completed
    context
  end

  @spec merge_child_results(FlowContext.t(), FlowContext.t()) :: FlowContext.t()
  defp merge_child_results(parent, child) do
    # merge the child results into parent
    # but lets remove the parent result field to keep the map simple
    child_results = Map.delete(child.results, "parent")

    if child_results == %{} do
      parent
    else
      child_results = %{
        # for now commenting this out since folks have complex flows
        # "child #{child.flow_id}" => child_results,
        "child" => child_results
      }

      update_results(parent, child_results)
    end
  end

  @doc """
  Update the recent_* state as we consume or send a message
  """
  @spec update_recent(FlowContext.t(), map(), atom()) ::
          FlowContext.t()
  def update_recent(context, msg, type) do
    now = DateTime.utc_now()

    # since we are storing in DB and want to avoid hassle of atom <-> string conversion
    # we'll always use strings as keys
    messages =
      [
        %{
          "contact" => %{
            uuid: context.contact_id,
            name: context.contact.name
          },
          "message" => msg.body,
          "message_id" => msg.id,
          "message_type" => msg.type,
          "message_media" => get_message_media(msg),
          "date" => now,
          "node_uuid" => context.node_uuid
        }
        | Map.get(context, type)
      ]
      |> Enum.slice(0..@max_message_len)

    # since we have recd a message, we also ensure that we are not going to be woken
    # up by a timer if present.
    {:ok, context} =
      update_flow_context(context, %{type => messages, wakeup_at: nil, is_background_flow: false})

    context
  end

  @doc """
  Update the contact results with each element of the json map
  """
  @spec update_results(FlowContext.t(), map() | nil) :: FlowContext.t()
  def update_results(context, result) do
    results =
      if context.results == %{} || is_nil(context.results),
        do: result,
        else: Map.merge(context.results, result)

    {:ok, context} = update_flow_context(context, %{results: results})

    args = %{
      results: results,
      contact_id: context.contact_id,
      flow_id: context.flow_id,
      flow_version: context.flow.version,
      flow_context_id: context.id,
      flow_uuid: context.flow_uuid,
      organization_id: context.organization_id
    }

    # we try the upsert twice in case the first one conflicts with another
    # simultaneous insert. Happens rarely but a couple of times.
    case FlowResult.upsert_flow_result(args) do
      {:ok, flow_result} -> flow_result
      {:error, _} -> FlowResult.upsert_flow_result(args)
    end

    context
  end

  @spec get_datetime(map()) :: DateTime.t()
  defp get_datetime(item) do
    # sometime we get this from memory, and its not retrieved from DB
    # in which case its already in a valid date format
    if is_binary(item["date"]) do
      {:ok, date, _} = DateTime.from_iso8601(item["date"])
      date
    else
      item["date"]
    end
  end

  @doc """
  Count the number of times we have sent the same message in the recent past
  """
  @spec match_outbound(FlowContext.t(), String.t(), String.t() | nil, integer) :: integer
  def match_outbound(context, body, outbound_media \\ nil, go_back \\ 6)

  def match_outbound(context, body, outbound_media, go_back) do
    since = Glific.go_back_time(go_back)

    Enum.filter(
      context.recent_outbound,
      fn item ->
        date = get_datetime(item)

        same_message?(context, item, body, outbound_media) and
          DateTime.compare(date, since) in [:gt, :eq]
      end
    )
    |> length()
  end

  # comparing node uuids is a lot more powerful than comparing message body
  # but for webhooks, the function can return something different every time
  # so we check for both node uuid and body.

  # If the message is only media (audio, image etc..) then the message body will be empty
  # in that case we check the outbound attachment instead of body
  @spec same_message?(FlowContext.t(), map(), body :: String.t(), String.t()) :: boolean()
  defp same_message?(context, item, "", outbound_media) do
    item["node_uuid"] == context.node_uuid and item["message_media"] == outbound_media
  end

  defp same_message?(context, item, body, _outbound_media) do
    item["node_uuid"] == context.node_uuid and item["message"] == body
  end

  @doc """
  Set the new node for the context
  """
  @spec set_node(FlowContext.t(), Node.t()) :: FlowContext.t()
  def set_node(context, node) do
    {:ok, context} = update_flow_context(context, %{node_uuid: node.uuid})
    %{context | node: node}
  end

  @doc """
  Execute one (or more) steps in a flow based on the message stream
  """
  @spec execute(FlowContext.t(), [Message.t()]) ::
          {:ok | :wait, FlowContext.t(), [Message.t()]} | {:error, String.t()}
  def execute(%FlowContext{node: node} = _context, _messages) when is_nil(node),
    do: {:error, dgettext("errors", "We have finished the flow")}

  def execute(context, messages) do
    case Node.execute(context.node, context, messages) do
      {:ok, context, []} ->
        {:ok, context, []}

      {:wait, context, messages} ->
        {:wait, context, messages}

      # Routers basically break the processing, and return back to the top level
      # and hence we hit this case. Since they can be multiple routers stacked (e.g. when
      # the flow has multiple webhooks in it), we recurse till we no longer change state
      {:ok, context, new_messages} ->
        # if we've consumed some messages, lets continue calling the function,
        # till we consume all messages that we potentially can
        if messages != new_messages do
          execute(context, new_messages)
        else
          # lets discard the message stream and go forward
          {:ok, context, []}
        end

      others ->
        others
    end
  end

  # this marks complete all the context which are newer than date
  # this is used when a background flow  wakes up, and it has no
  # idea what happened it was sleeping
  @spec add_date_clause(Ecto.Query.t(), DateTime.t() | nil) :: Ecto.Query.t()
  defp add_date_clause(query, nil), do: query

  defp add_date_clause(query, after_insert),
    do: query |> where([fc], fc.inserted_at > ^after_insert)

  @doc """
  Set all other flows for the same wa_group as completed on waking up
  """
  @spec mark_wa_flows_complete(non_neg_integer(), boolean(), Keyword.t()) :: nil
  def mark_wa_flows_complete(_wa_group_id, _is_background_flow, _opts \\ [])
  def mark_wa_flows_complete(_wa_group_id, true, _opts), do: nil

  def mark_wa_flows_complete(wa_group_id, false, opts) do
    after_insert_date = Keyword.get(opts, :after_insert_date, nil)
    source = Keyword.get(opts, :source, "")
    event_label = get_event_label(source, after_insert_date)

    now = DateTime.utc_now()

    FlowContext
    |> where([fc], fc.wa_group_id == ^wa_group_id)
    |> where([fc], is_nil(fc.completed_at))
    |> add_date_clause(after_insert_date)
    |> where([fc], fc.is_background_flow == false)
    |> Repo.update_all(
      set: [completed_at: now, updated_at: now, is_killed: true, reason: event_label]
    )

    nil
  end

  @doc """
  Set all the flows for a specific context to be completed given the flow_context
  """
  @spec mark_flows_complete(FlowContext.t() | Flow.t(), Keyword.t()) :: nil
  def mark_flows_complete(%FlowContext{wa_group_id: wa_group_id} = context, opts)
      when wa_group_id != nil do
    mark_wa_flows_complete(wa_group_id, context.is_background_flow, opts)
  end

  def mark_flows_complete(%FlowContext{} = context, opts) do
    mark_flows_complete(context.contact_id, context.is_background_flow, context.channel, opts)
  end

  def mark_flows_complete(%Flow{is_active: false} = flow, _opts) do
    event_label = "Flow terminated because it has been set to inactive."

    now = DateTime.utc_now()

    FlowContext
    |> where([fc], fc.flow_id == ^flow.id)
    |> where([fc], is_nil(fc.completed_at))
    |> Repo.update_all(
      set: [completed_at: now, updated_at: now, is_killed: true, reason: event_label]
    )

    nil
  end

  def mark_flows_complete(%Flow{is_active: true}, _opts), do: nil

  @doc """
  Set a contact's flows on the given channel to be completed
  """
  @spec mark_flows_complete(non_neg_integer, boolean(), atom(), Keyword.t()) :: nil
  def mark_flows_complete(_contact_id, _is_background_flow, _channel, opts \\ [])
  def mark_flows_complete(_contact_id, true, _channel, _opts), do: nil

  def mark_flows_complete(contact_id, false, channel, opts) do
    after_insert_date =
      Keyword.get(opts, :after_insert_date, nil)

    source = Keyword.get(opts, :source, "")

    now = DateTime.utc_now()

    event_label = get_event_label(source, after_insert_date)

    FlowContext
    |> where([fc], fc.contact_id == ^contact_id)
    |> where([fc], is_nil(fc.completed_at))
    |> where([fc], fc.channel == ^channel)
    |> add_date_clause(after_insert_date)
    # lets not touch the contexts which are waiting to be woken up at a specific time
    |> where([fc], fc.is_background_flow == false)
    |> Repo.update_all(
      set: [completed_at: now, updated_at: now, is_killed: true, reason: event_label]
    )

    {:ok, _} =
      Contacts.capture_history(contact_id, :contact_flow_ended_all, %{
        event_label: event_label,
        channel: channel,
        event_meta:
          %{
            after_insert_date: after_insert_date,
            source: Keyword.get(opts, :source, "")
          }
          |> Map.merge(Keyword.get(opts, :event_meta, %{}))
      })

    :telemetry.execute(
      [:glific, :flow, :stop_all],
      %{},
      %{
        contact_id: contact_id,
        organization_id: Repo.get_organization_id()
      }
    )
  end

  @spec get_event_label(String.t(), DateTime.t() | nil) :: String.t()
  defp get_event_label(source, after_insert_date) do
    cond do
      source == "terminate_contact_flows" ->
        "Last Active flow is terminated"

      is_nil(after_insert_date) && source == "init_context" ->
        "Last Active flow is killed as new flow has started"

      source == "wakeup_one" ->
        "Flow waked up, marking all other flows as completed"

      true ->
        "Mark all the flow as completed."
    end
  end

  ## If flow starts with a keyword then add the keyword to the context results
  @spec default_results(Keyword.t()) :: map()
  defp default_results(opts) do
    flow_keyword = Keyword.get(opts, :flow_keyword, "")
    initial_results = Keyword.get(opts, :default_results, %{}) || %{}

    if flow_keyword in [nil, ""] do
      initial_results
    else
      %{
        "flow_keyword" => %{
          "input" => Glific.string_clean(flow_keyword),
          "category" => flow_keyword,
          "inserted_at" => DateTime.utc_now()
        }
      }
      |> Map.merge(initial_results)
    end
  end

  @doc """
  Seed the context and set the wake up time as needed
  """
  @spec seed_context(Flow.t(), Contact.t(), String.t(), Keyword.t()) ::
          {:ok, FlowContext.t()} | {:error, Ecto.Changeset.t()}
  def seed_context(flow, contact, status, opts \\ []) do
    parent_id = Keyword.get(opts, :parent_id)
    message_broadcast_id = Keyword.get(opts, :message_broadcast_id)
    delay = Keyword.get(opts, :delay, 0)
    uuids_seen = Keyword.get(opts, :uuids_seen, %{})
    wakeup_at = Keyword.get(opts, :wakeup_at)
    channel = Keyword.get(opts, :channel, :whatsapp)
    initial_results = Keyword.get(opts, :results, default_results(opts))

    Logger.info(
      "Seeding flow: id: '#{flow.id}', parent_id: '#{parent_id}', contact_id: '#{contact.id}'"
    )

    node = flow.start_node

    {:ok, context} =
      create_flow_context(%{
        contact_id: contact.id,
        parent_id: parent_id,
        message_broadcast_id: message_broadcast_id,
        node_uuid: node.uuid,
        flow_uuid: flow.uuid,
        status: status,
        node: node,
        flow_id: flow.id,
        flow: flow,
        organization_id: flow.organization_id,
        uuid_map: flow.uuid_map,
        delay: delay,
        uuids_seen: uuids_seen,
        wakeup_at: wakeup_at,
        channel: channel
      })

    context =
      if initial_results in [nil, %{}] do
        context
      else
        context
        |> Repo.preload([:flow, :contact])
        |> update_results(initial_results)
      end

    {:ok, context}
  end

  @doc """
  Seed the context and set the wake up time as needed
  """
  @spec seed_wa_group_context(Flow.t(), non_neg_integer(), String.t(), Keyword.t()) ::
          {:ok, FlowContext.t()} | {:error, Ecto.Changeset.t()}
  def seed_wa_group_context(flow, wa_group_id, status, opts \\ []) do
    delay = Keyword.get(opts, :delay, 0)

    Logger.info("Seeding flow: id: '#{flow.id}', wa_group_id: '#{wa_group_id}'")

    node = flow.start_node

    {:ok, context} =
      create_flow_context(%{
        wa_group_id: wa_group_id,
        node_uuid: node.uuid,
        flow_uuid: flow.uuid,
        status: status,
        node: node,
        flow_id: flow.id,
        flow: flow,
        organization_id: flow.organization_id,
        uuid_map: flow.uuid_map,
        delay: delay
      })

    context
    |> Repo.preload([:flow])
    |> then(&{:ok, &1})
  end

  @doc """
  Start a new context, if there is an existing context, blow it away
  """
  @spec init_context(Flow.t(), Contact.t(), String.t(), Keyword.t() | []) ::
          {:ok | :wait, FlowContext.t(), [String.t()]} | {:error, String.t()}

  def init_context(flow, contact, status, opts \\ [])

  def init_context(%{definition: %{"nodes" => []}}, _, _, _),
    do: {:error, dgettext("errors", "Cannot start an empty flow")}

  def init_context(flow, contact, status, opts) do
    Glific.Metrics.increment("Flows Started")
    parent_id = Keyword.get(opts, :parent_id)
    # Scoped by channel: starting a web flow must not complete a WhatsApp flow the contact is
    # mid-way through, and vice versa.
    if is_nil(parent_id) do
      mark_flows_complete(contact.id, flow.is_background, Keyword.get(opts, :channel, :whatsapp),
        source: "init_context",
        event_meta: %{
          flow_id: flow.id,
          parent_id: parent_id,
          status: status
        }
      )
    end

    {:ok, context} = seed_context(flow, contact, status, opts)

    :telemetry.execute(
      [:glific, :flow, :start],
      %{duration: 1},
      %{
        id: flow.id,
        context_id: context.id,
        contact_id: contact.id,
        organization_id: context.organization_id
      }
    )

    {:ok, _} =
      Contacts.capture_history(contact, :contact_flow_started, %{
        event_label: "Flow Started",
        channel: context.channel,
        event_meta: %{
          context_id: context.id,
          flow: %{
            id: flow.id,
            uuid: flow.uuid,
            name: flow.name
          }
        }
      })

    context
    |> load_context(flow)
    # lets do the first steps and start executing it till we need a message
    |> execute([])
  end

  @doc """
  Start a new context, if there is an existing context, blow it away
  """
  @spec init_wa_group_context(Flow.t(), non_neg_integer(), String.t(), Keyword.t() | []) ::
          {:ok | :wait, FlowContext.t(), [String.t()]} | {:error, String.t()}
  def init_wa_group_context(flow, wa_group_id, status, opts \\ []) do
    {:ok, context} = seed_wa_group_context(flow, wa_group_id, status, opts)

    context
    |> Repo.preload(:wa_group)
    |> Map.put(:flow, flow)
    |> execute([])
  end

  @doc """
  Check if there is an active context (i.e. with a non null, node_uuid for this contact)
  """
  @spec active_context(non_neg_integer, Keyword.t()) :: FlowContext.t() | nil
  def active_context(contact_id, opts \\ []) do
    # :channel and :parent_id as opts rather than positional, so a caller can't transpose them
    # (both are terms, so the compiler would not catch active_context(id, parent_id)).
    channel = Keyword.get(opts, :channel, :whatsapp)
    parent_id = Keyword.get(opts, :parent_id)
    # need to fix this instead of assuming the highest id is the most
    # active context (or is that a wrong assumption). Maybe a context number? like
    # we do for other tables
    # We should not wake up those contexts which are waiting on time
    #
    # Scoped by channel so a web message can't resume a contact's WhatsApp context, or vice versa.
    query =
      from(fc in FlowContext,
        where:
          fc.contact_id == ^contact_id and
            fc.channel == ^channel and
            not is_nil(fc.node_uuid) and
            is_nil(fc.completed_at) and
            fc.is_background_flow == false,
        order_by: [desc: fc.id],
        limit: 1
      )

    query =
      if parent_id,
        do: query |> where([fc], fc.id == ^parent_id),
        else: query

    # There are lot of test cases failing because of this change. Will come back to it end of this PR.
    fc =
      query
      |> Repo.one()
      |> Repo.preload([:contact, :flow])

    # if this is a background flow we skip it
    if fc && fc.is_background_flow,
      do: nil,
      else: fc
  end

  @doc """
  Load the context object, given a flow object and a contact. At some point,
  we'll get the genserver to cache this
  """
  @spec load_context(FlowContext.t(), Flow.t()) :: FlowContext.t()
  def load_context(context, flow) do
    case Map.fetch(flow.uuid_map, context.node_uuid) do
      {:ok, {:node, node}} ->
        context
        |> then(fn
          %{wa_group_id: wa_group_id} = context when wa_group_id != nil ->
            Repo.preload(context, :wa_group)

          context ->
            Repo.preload(context, :contact)
        end)
        |> Map.put(:flow, flow)
        |> Map.put(:uuid_map, flow.uuid_map)
        |> Map.put(:node, node)
        ## We will refactor it more and use it whenever we need this.
        ## Currently to restrict the number changes in the context
        |> set_last_message()

      :error ->
        # Seems like the flow changed underneath us
        # so this node no longer exists. Lets reset the context
        # and terminate the flow, which sets the context.node to nil
        # and hence does not execute
        Logger.error(
          "Seems like the flow: #{flow.id} changed underneath us for: #{context.organization_id}"
        )

        reset_all_contexts(context, "A new flow was published, resetting flows for this contact.")
    end
  end

  @doc """
  Given an input string, consume the input and advance the state of the context
  """
  @spec step_forward(FlowContext.t(), Message.t()) :: {:ok, map()} | {:error, String.t()}
  def step_forward(context, message) do
    case execute(context, [message]) do
      {:ok, context, []} ->
        {:ok, context}

      {:wait, context, _messages} ->
        {:ok, context}

      {:error, error} ->
        Glific.log_error(error)
    end
  end

  @spec wakeup_flows :: any
  @doc """
  Find all the contexts which need to be woken up and queue each one as its
  own job. Jobs run in the `:flow_wakeup` queue, which limits execution to one
  job at a time per organization (see `config/config.exs`), so a single
  organization's overdue contexts are drained one at a time while different
  organizations process in parallel.
  """
  def wakeup_flows do
    FlowContext
    |> where([fc], not is_nil(fc.wakeup_at))
    |> where([fc], fc.wakeup_at < ^DateTime.utc_now())
    |> where([fc], is_nil(fc.completed_at))
    |> distinct(true)
    |> select([fc], fc.organization_id)
    |> Repo.all(skip_organization_id: true)
    |> Enum.each(fn organization_id ->
      %{organization_id: organization_id}
      |> WakeupWorker.new()
      |> Oban.insert()
    end)
  end

  @doc """
  Process one context at a time that is ready to be woken
  """
  @spec wakeup_one(FlowContext.t(), Message.t() | nil) ::
          {:ok, FlowContext.t(), [String.t()]} | {:error, String.t()}
  def wakeup_one(context, message \\ nil) do
    {:ok, context} =
      update_flow_context(
        context,
        %{
          wakeup_at: nil,
          is_background_flow: false,
          is_await_result: false
        }
      )

    # Mark newer contexts complete, but only on the waking flow's own channel: a parked web flow
    # resuming must not complete a WhatsApp flow the contact started meanwhile, and vice versa.
    mark_flows_complete(context,
      after_insert_date: context.inserted_at,
      source: "wakeup_one",
      event_meta: %{
        context_id: context.id,
        flow_id: context.flow_id,
        message: "#{Glific.SafeLog.safe_inspect(message)}"
      }
    )

    {:ok, flow} =
      Flows.get_cached_flow(
        context.organization_id,
        {:flow_uuid, context.flow_uuid, context.status}
      )

    message = message || handle_nil_message(flow, context)

    context
    |> FlowContext.load_context(flow)
    |> FlowContext.step_forward(message)
    |> case do
      {:ok, context} -> {:ok, context, []}
      {:error, message} -> {:error, message}
    end
  end

  @spec await_context(non_neg_integer, non_neg_integer) :: FlowContext.t() | nil
  defp await_context(contact_id, flow_id) do
    contact_id
    |> await_context_query(flow_id)
    |> Repo.one()
  end

  @doc "Return the contact's context still parked on the given async webhook call, or nil."
  @spec await_webhook_context(non_neg_integer, non_neg_integer, non_neg_integer) ::
          FlowContext.t() | nil
  def await_webhook_context(contact_id, flow_id, webhook_log_id) do
    contact_id
    |> await_context_query(flow_id)
    |> where([fc], ^webhook_log_id in subquery(latest_webhook_log_query()))
    |> Repo.one()
    |> parked_at_async_webhook()
  end

  @doc "Claim a context read by await_webhook_context/3 for resuming, or nil if it has changed since."
  @spec claim_await_result(FlowContext.t(), non_neg_integer) :: FlowContext.t() | nil
  def claim_await_result(context, webhook_log_id) do
    # Overlapping deliveries of one callback can both read the context. Matching the node and
    # newest log as well as the flag stops a late one claiming it after the first delivery has
    # re-parked it on wait_for_result or a newer call. wakeup_at stays set so the timeout still
    # fails the flow if the resume crashes before wakeup_one.
    FlowContext
    |> from(as: :context)
    |> where([fc], fc.id == ^context.id and fc.node_uuid == ^context.node_uuid)
    |> where([fc], fc.is_await_result == true and is_nil(fc.completed_at))
    |> where([fc], ^webhook_log_id in subquery(latest_webhook_log_query()))
    |> Repo.update_all(set: [is_await_result: false])
    |> case do
      {1, _} -> %{context | is_await_result: false}
      _ -> nil
    end
  end

  @doc "Claim a context loaded for its timeout, or nil if a callback or message moved it on since."
  @spec claim_wakeup(FlowContext.t()) :: FlowContext.t() | nil
  def claim_wakeup(context) do
    # Clearing is_await_result too makes a callback arriving after this claim fail its own.
    FlowContext
    |> where([fc], fc.id == ^context.id and fc.node_uuid == ^context.node_uuid)
    |> where([fc], fc.wakeup_at == ^context.wakeup_at and is_nil(fc.completed_at))
    |> where([fc], fc.is_await_result == ^context.is_await_result)
    |> Repo.update_all(set: [wakeup_at: nil, is_await_result: false])
    |> case do
      {1, _} -> %{context | wakeup_at: nil, is_await_result: false}
      _ -> nil
    end
  end

  @spec latest_webhook_log_query() :: Ecto.Query.t()
  defp latest_webhook_log_query do
    WebhookLog
    |> where([w], w.flow_context_id == parent_as(:context).id)
    |> order_by([w], desc: w.inserted_at, desc: w.id)
    |> limit(1)
    |> select([w], w.id)
  end

  # wait_for_result also sets is_await_result without writing a webhook log, so a context that
  # moved on to one still has the earlier call as its latest log.
  @spec parked_at_async_webhook(FlowContext.t() | nil) :: FlowContext.t() | nil
  defp parked_at_async_webhook(nil), do: nil

  defp parked_at_async_webhook(context) do
    with {:ok, %Flow{} = flow} <-
           Flows.get_cached_flow(
             context.organization_id,
             {:flow_uuid, context.flow_uuid, context.status}
           ),
         true <- current_node_async_webhook?(flow, context) do
      context
    else
      _ -> nil
    end
  end

  @spec await_context_query(non_neg_integer, non_neg_integer) :: Ecto.Query.t()
  defp await_context_query(contact_id, flow_id) do
    FlowContext
    |> from(as: :context)
    |> where([fc], fc.contact_id == ^contact_id)
    |> where([fc], fc.flow_id == ^flow_id)
    |> where([fc], fc.is_await_result == true)
    |> where([fc], is_nil(fc.completed_at))
    |> preload(:flow)
  end

  @doc """
  Resume the flow for a given contact and a given flow id if still active
  """
  @spec resume_contact_flow(
          Contact.t(),
          non_neg_integer | FlowContext.t() | nil,
          map(),
          Message.t() | nil
        ) ::
          {:ok, FlowContext.t() | nil, [String.t()]} | {:error, String.t()} | nil
  def resume_contact_flow(contact, flow_id, result, message \\ nil)

  def resume_contact_flow(contact, flow_id, result, message) when is_integer(flow_id) do
    context = await_context(contact.id, flow_id)
    resume_contact_flow(contact, context, result, message)
  end

  def resume_contact_flow(contact, nil, _result, _message) do
    {:error, "#{contact.id} does not have any active flows awaiting results."}
  end

  def resume_contact_flow(_contact, context, result, message) do
    # first update the flow context with the result
    ## if user don't send any valid map results/params, we will set the result to nil

    result =
      if result in [[], nil],
        do: %{},
        else: result

    context = update_results(context, result)

    # and then proceed as if we are waking the flow up
    wakeup_one(context, message)
  end

  @doc """
  Delete all the contexts which are completed before three days
  """
  @spec delete_completed_flow_contexts(non_neg_integer) :: :ok
  def delete_completed_flow_contexts(back \\ 3) do
    back_date = DateTime.utc_now() |> DateTime.add(-1 * back * 24 * 60 * 60, :second)

    """
    DELETE FROM flow_contexts
    WHERE completed_at < '#{back_date}' AND completed_at IS NOT NULL
    """
    |> Repo.query!([], timeout: 60_000, skip_organization_id: true)

    Logger.info("Deleting flow contexts completed #{back} days back")

    :ok
  end

  @doc """
  Delete all the contexts which are older than 14 days
  """
  @spec delete_old_flow_contexts(non_neg_integer) :: :ok
  def delete_old_flow_contexts(back \\ 14) do
    deletion_date = DateTime.utc_now() |> DateTime.add(-1 * back * 24 * 60 * 60, :second)

    """
    DELETE FROM flow_contexts
    WHERE inserted_at < '#{deletion_date}'
    """
    |> Repo.query!([], timeout: 60_000, skip_organization_id: true)

    Logger.info("Deleting flow contexts older than #{back} days")

    :ok
  end

  @doc """
    A single place to parse the variable in a string related to flows.
  """
  @spec parse_context_string(FlowContext.t(), String.t()) :: String.t()
  def parse_context_string(context, str) do
    vars = get_vars_to_parse(context)
    MessageVarParser.parse(str, vars)
  end

  @doc """
    A single place to parse the variable in a string related to flows.
  """
  @spec get_vars_to_parse(FlowContext.t()) :: map()
  def get_vars_to_parse(%{wa_group_id: wa_group_id} = context) when wa_group_id != nil do
    %{
      "results" => context.results,
      "wa_group" => WAGroups.get_wa_group_map(wa_group_id),
      "flow" => %{name: context.flow.name, id: context.flow.id, uuid: context.flow.uuid}
    }
  end

  def get_vars_to_parse(context) do
    %{
      "results" => context.results,
      "contact" => Contacts.get_contact_field_map(context.contact_id),
      "flow" => %{name: context.flow.name, id: context.flow.id, uuid: context.flow.uuid}
    }
  end

  @spec set_last_message(FlowContext.t()) :: FlowContext.t()
  defp set_last_message(%{last_message: message} = context) when message not in [%{}, nil, ""],
    do: context

  defp set_last_message(context) do
    recent_inbounds = get_recent_inbounds(context)

    cond do
      recent_inbounds in [[], nil, %{}] ->
        context

      hd(recent_inbounds)["message_id"] == nil ->
        context

      true ->
        latest_inbound = hd(recent_inbounds)

        message =
          Messages.get_message!(latest_inbound["message_id"])
          |> Repo.preload(contact: [:language])

        Map.put(context, :last_message, message)
    end
  end

  @spec get_recent_inbounds(FlowContext.t()) :: list()
  defp get_recent_inbounds(context) do
    cond do
      context.recent_inbound not in [[], nil, %{}] ->
        context.recent_inbound

      is_nil(context.parent_id) ->
        context.recent_inbound

      true ->
        context = Repo.preload(context, :parent)
        get_recent_inbounds(context.parent)
    end
  end

  @spec validate_contact_and_wa_groups(Ecto.Changeset.t(), FlowContext.t()) :: Ecto.Changeset.t()
  defp validate_contact_and_wa_groups(changeset, %{id: id} = _flow_context) when is_nil(id) do
    # flow_context having id `nil` means, we are inserting a flow_context.
    # We don't have to validate for update action
    contact_id = changeset.changes[:contact_id]
    wa_group_id = changeset.changes[:wa_group_id]

    cond do
      is_nil(contact_id) and is_nil(wa_group_id) ->
        add_error(
          changeset,
          :contact_id,
          "both contact_id and wa_group_id can't be nil"
        )

      not is_nil(contact_id) and not is_nil(wa_group_id) ->
        add_error(
          changeset,
          :wa_group_id,
          "both contact_id and wa_group_id can't be non-nil"
        )

      true ->
        changeset
    end
  end

  defp validate_contact_and_wa_groups(changeset, _flow_context), do: changeset

  @spec get_message_media(map()) :: String.t() | nil
  defp get_message_media(%{media_id: media_id} = msg) when media_id != nil do
    msg.media.url
  end

  defp get_message_media(_msg), do: nil

  @spec handle_nil_message(Flow.t(), FlowContext.t()) :: Message.t()
  defp handle_nil_message(flow, context) do
    maybe_report_timeout(flow, context)

    if current_node_async_webhook?(flow, context) do
      webhook_log_id = fetch_latest_webhook_log_id(context)

      if webhook_log_id do
        Webhook.mark_timeout(webhook_log_id)
      end

      # Always count the timeout failure, even when no WebhookLog row exists yet.
      track_timeout_metrics(flow, context)

      Messages.create_temp_message(context.organization_id, "Failure")
    else
      Messages.create_temp_message(context.organization_id, "No Response")
    end
  end

  # A timed-out async webhook node never reaches the flow_resume callback, so
  # its failure count is emitted here.
  @spec track_timeout_metrics(Flow.t(), FlowContext.t()) :: :ok
  defp track_timeout_metrics(flow, context) do
    webhook_url = async_webhook_url(flow, context)
    Instrumentation.track_webhook_count(webhook_url, "failure")
  end

  # Async webhook node URLs — derived at compile time from the Registry so this list
  # stays in sync with the registered implementations automatically.
  @async_webhook_urls Registry.async_urls()

  @spec async_webhook_url(Flow.t(), FlowContext.t()) :: String.t() | nil
  defp async_webhook_url(flow, context) do
    with {:ok, {:node, node}} <- Map.fetch(flow.uuid_map, context.node_uuid),
         %{url: url} <-
           Enum.find(node.actions, fn action -> action.url in @async_webhook_urls end) do
      url
    else
      _ -> nil
    end
  end

  @spec current_node_async_webhook?(Flow.t(), FlowContext.t()) :: boolean()
  defp current_node_async_webhook?(flow, context),
    do: not is_nil(async_webhook_url(flow, context))

  # When a flow times out (woken with no callback message), report async
  # webhook nodes to AppSignal via the central Instrumentation module.
  @spec maybe_report_timeout(Flow.t(), FlowContext.t()) :: :ok
  defp maybe_report_timeout(flow, context) do
    case async_webhook_url(flow, context) do
      nil ->
        :ok

      node_url ->
        Instrumentation.report_timeout(%{
          webhook_name: node_url,
          organization_id: context.organization_id,
          flow_id: context.flow_id,
          contact_id: context.contact_id,
          webhook_log_id: fetch_latest_webhook_log_id(context)
        })
    end
  end

  # Fetches the id of the most-recent WebhookLog row for the given context.
  # Returns nil if no log exists yet (e.g. the flow timed out before the log was created).
  @spec fetch_latest_webhook_log_id(FlowContext.t()) :: non_neg_integer() | nil
  defp fetch_latest_webhook_log_id(context) do
    WebhookLog
    |> where([w], w.flow_context_id == ^context.id)
    |> order_by([w], desc: w.inserted_at, desc: w.id)
    |> limit(1)
    |> select([w], w.id)
    |> Repo.one()
  end
end
