defmodule Glific.Flows.ContactAction do
  @moduledoc """
  Since many of the functions, also do a few actions like send a message etc
  centralizing it here
  """

  alias Glific.{
    Contacts,
    Flows,
    Flows.Node,
    Messages,
    Messages.Message,
    Repo,
    Templates.InteractiveTemplate,
    Templates.InteractiveTemplates,
    Templates.SessionTemplate
  }

  alias Glific.Flows.{Action, FlowContext, Localization, MessageVarParser}

  require Logger
  @min_delay 2
  @max_loop_limit 3
  @abort_loop_limit 4

  @doc """
  This is just a think wrapper for send_message, since its basically the same,
  but instead of sending the message to the contact, sends it to another contact
  that is identified in the action. You can send the same notification to multiple
  contacts. A recipient that no longer exists is logged and skipped.
  """
  @spec send_broadcast(FlowContext.t(), Action.t(), [Message.t()]) :: {:ok, map(), any()}
  def send_broadcast(context, action, messages) do
    # note that we return the result of the last recipient we could send to
    # all the ones in between are ignored
    action.contacts
    |> Enum.reduce(
      {:ok, context, messages},
      fn contact, result ->
        {:ok, cid} = Glific.parse_maybe_integer(contact["uuid"])
        cid = Glific.Clients.broadcast(action, context.contact, cid)

        # send_message/4 treats a nil id as the flow's own contact, so only a real id can be missing
        if contact["uuid"] != nil and is_nil(Contacts.get_contact(cid)) do
          Glific.log_error(
            "Skipped send_broadcast to a missing contact: contact_id #{cid} flow_id #{context.flow_id} org_id #{context.organization_id}"
          )

          result
        else
          send_message(context, action, messages, cid)
        end
      end
    )
  end

  @doc """
  Send interactive messages
  """
  @spec send_interactive_message(FlowContext.t(), Action.t(), [Message.t()]) ::
          {:ok, map(), any()}
  def send_interactive_message(context, action, messages) do
    ## We might need to think how to send the interactive message to a group
    {context, action} = process_labels(context, action)

    interactive_template_id = get_interactive_template_id(action, context)

    result =
      Repo.fetch_by(
        InteractiveTemplate,
        %{id: interactive_template_id, organization_id: context.organization_id}
      )

    case result do
      {:ok, interactive_template} ->
        do_send_interactive_message(context, action, messages, interactive_template)

      {:error, error} ->
        error(context, error, %{}, "Could not find interactive template")
    end
  end

  defp do_send_interactive_message(context, action, messages, interactive_template) do
    {cid, message_vars} = resolve_cid(context, nil)

    {interactive_content, body, media_id} =
      interactive_template
      |> InteractiveTemplates.formatted_data(context.contact.language_id)

    params_count = get_params_count(action.params_count, message_vars)

    interactive_content =
      if params_count > 0 do
        params =
          Enum.map(action.params, fn
            param when is_map(param) -> MessageVarParser.parse_map(param, message_vars)
            param -> MessageVarParser.parse(param, message_vars)
          end)

        InteractiveTemplates.process_dynamic_interactive_content(
          interactive_content,
          Enum.take(params, params_count),
          %{
            type: MessageVarParser.parse(action.attachment_type, message_vars),
            url: MessageVarParser.parse(action.attachment_url, message_vars)
          }
        )
      else
        interactive_content
      end

    ## since we have flow context here, we have to replace parse the results as well.
    interactive_content = MessageVarParser.parse_map(interactive_content, message_vars)

    with {false, context} <- has_loops?(context, body, messages) do
      attrs = %{
        body: MessageVarParser.parse(body, message_vars),
        uuid: action.node_uuid,
        type: interactive_content["type"],
        receiver_id: cid,
        flow_label: action.labels,
        organization_id: context.organization_id,
        flow_id: context.flow_id,
        message_broadcast_id: context.message_broadcast_id,
        send_at: DateTime.add(DateTime.utc_now(), max(context.delay, action.delay)),
        is_optin_flow: Flows.optin_flow?(context.flow),
        interactive_template_id: interactive_template.id,
        interactive_content: interactive_content,
        media_id: media_id,
        channel: context.channel
      }

      attrs
      |> Messages.create_and_send_message()
      |> handle_message_result(context, messages, attrs)
    end
  end

  @spec has_loops?(FlowContext.t(), String.t(), [Message.t()]) ::
          {:ok, map(), any()} | {false, FlowContext.t()}
  defp has_loops?(context, body, messages, outbound_media \\ nil) do
    {context, count} = check_recent_outbound_count(context, body, outbound_media)

    if count <= @max_loop_limit,
      do: {false, context},
      else: process_loops(context, count, messages, body)
  end

  # handle the case if we are sending a notification to another contact who is
  # staff, so we need info for both
  # the nil case is the regular case of sending a message
  @spec resolve_cid(FlowContext.t(), non_neg_integer | nil) :: tuple()
  defp resolve_cid(context, nil = _cid) do
    # Since we are saving the data after loading the flow
    # so we have to fetch the latest contact fields
    {
      context.contact_id,
      FlowContext.get_vars_to_parse(context)
    }
  end

  defp resolve_cid(context, cid),
    do: {
      cid,
      %{
        "contact" => Contacts.get_contact_field_map(context.contact_id),
        "staff" => Contacts.get_contact_field_map(cid),
        "results" => context.results
      }
    }

  @spec check_recent_outbound_count(FlowContext.t(), String.t(), String.t() | nil) ::
          {FlowContext.t(), non_neg_integer}
  defp check_recent_outbound_count(context, body, outbound_media) do
    # we'll mark that we came here and are planning to send it, even if
    # we don't end up sending it. This allows us to detect and abort infinite loops

    # count the number of times we sent the same message in the recent list
    # in the past 6 hours
    count = FlowContext.match_outbound(context, body, outbound_media)
    {context, count}
  end

  @spec get_body(SessionTemplate.t()) :: String.t()
  defp get_body(%{body: body} = session_template) when is_nil(body) or body == "" do
    "Session Template: " <> session_template.label
  end

  defp get_body(%{body: body}), do: body

  @doc """
  If the template is not defined for the message send text messages.
  Given a shortcode and a context, send the right session template message
  to the contact.

  We also need to handle translations for template messages, since whatsapp
  gives them unique uuids
  """
  @spec send_message(FlowContext.t(), Action.t(), [Message.t()], non_neg_integer | nil) ::
          {:ok, map(), any()}
  def send_message(context, action, messages, cid \\ nil)

  def send_message(context, %Action{templating: nil} = action, messages, cid) do
    {context, action} = process_labels(context, action)
    {cid, message_vars} = resolve_cid(context, cid)

    # get the text translation if needed
    text = Localization.get_translation(context, action, :text)

    body =
      text
      |> MessageVarParser.parse(message_vars)

    attachment = Localization.get_translation(context, action, :attachments)

    # This will resolve expressions also to corresponding url value
    {type, url} = get_attachment_details(attachment, context)

    with {false, context} <- has_loops?(context, body, messages, url) do
      do_send_message(context, action, messages, %{
        cid: cid,
        body: body,
        text: text,
        flow_label: action.labels,
        attachment_details: {attachment, type, url}
      })
    end
  end

  def send_message(
        context,
        %Action{templating: templating} = action,
        messages,
        cid
      ) do
    {context, action} = process_labels(context, action)
    {cid, message_vars} = resolve_cid(context, cid)

    variables = Localization.get_translated_template_vars(context, templating)
    vars = Enum.map(variables, &MessageVarParser.parse(&1, message_vars))

    session_template = Messages.parse_template_vars(templating.template, vars)

    body = get_body(session_template)

    with {false, context} <- has_loops?(context, body, messages) do
      do_send_template_message(context, action, messages, %{
        cid: cid,
        session_template: session_template,
        params: vars,
        flow_label: action.labels
      })
    end
  end

  @doc false
  @spec get_media_from_attachment(
          any(),
          any(),
          FlowContext.t(),
          non_neg_integer() | nil,
          tuple() | nil
        ) :: tuple()
  def get_media_from_attachment(attachment, caption, context, cid, attachment_type \\ nil)

  def get_media_from_attachment(attachment, _, _, _, _)
      when attachment == %{} or is_nil(attachment),
      do: {:text, nil}

  def get_media_from_attachment(attachment, caption, context, cid, attachment_type) do
    {type, url} =
      if is_nil(attachment_type) do
        get_attachment_details(attachment, context)
      else
        attachment_type
      end

    type = Glific.safe_string_to_atom(type)

    {_cid, message_vars} = resolve_cid(context, cid)

    if is_nil(url) do
      FlowContext.notification(context, "Could not send message to contact: Empty media URL")
      {type, nil}
    else
      {:ok, message_media} =
        %{
          type: type,
          url: url,
          source_url: url,
          thumbnail: url,
          flow: :outbound,
          caption: MessageVarParser.parse(caption, message_vars),
          organization_id: context.organization_id
        }
        |> Messages.create_message_media()

      {type, message_media.id}
    end
  end

  @spec do_send_template_message(FlowContext.t(), Action.t(), [Message.t()], map()) ::
          {:ok, map(), any()}
  defp do_send_template_message(context, action, messages, %{
         cid: cid,
         session_template: session_template,
         params: params,
         flow_label: flow_label
       }) do
    attachments = Localization.get_translation(context, action, :attachments)

    {type, media_id} =
      if is_nil(attachments) or attachments == %{},
        do: {session_template.type, session_template.message_media_id},
        else: get_media_from_attachment(attachments, "", context, cid)

    session_template =
      session_template
      |> Map.merge(%{message_media_id: media_id, type: type})

    ## This is bit expansive and we will optimize it bit more
    # session_template =
    if Flows.media_type?(type) and media_id != nil do
      message_media = Messages.get_message_media!(media_id)

      Messages.update_message_media(message_media, %{
        caption: get_caption(type, message_media.url, session_template.body)
      })
    end

    attrs = %{
      receiver_id: cid,
      uuid: action.node_uuid,
      flow_id: context.flow_id,
      message_broadcast_id: context.message_broadcast_id,
      is_hsm: true,
      flow_label: flow_label,
      send_at: DateTime.add(DateTime.utc_now(), max(context.delay, action.delay)),
      # Carry the channel so the web clause of check_for_hsm_message/2 fires: templates need a BSP,
      # so a web flow refuses them here rather than leaking the rendered body over WhatsApp.
      channel: channel_for(context, cid),
      params: params
    }

    Messages.create_and_send_session_template(session_template, attrs)
    |> handle_message_result(context, messages, attrs)
  end

  @spec process_labels(FlowContext.t(), Action.t()) :: {FlowContext.t(), Action.t()}
  defp process_labels(context, %{labels: nil} = action), do: {context, action}

  defp process_labels(context, %{labels: labels} = action) do
    flow_label =
      labels
      |> Enum.map_join(", ", fn label ->
        FlowContext.parse_context_string(context, label["name"])
      end)

    {context, Map.put(action, :labels, flow_label)}
  end

  @spec process_loops(FlowContext.t(), non_neg_integer, [Message.t()], String.t()) ::
          {:ok, map(), any()}
  defp process_loops(context, count, messages, body) do
    if count > @abort_loop_limit do
      # this might happen when there is no Exit pathway out of the loop
      Node.infinite_loop(context, body)
    else
      # :loop_detected
      FlowContext.notification(context, "Infinite loop detected, body: #{body}. Aborting flow.")
      exit_loop(context, messages)
    end
  end

  @spec exit_loop(FlowContext.t(), [Message.t()]) ::
          {:ok, map(), any()}
  defp exit_loop(context, messages) do
    {:ok, context,
     [Messages.create_temp_message(context.organization_id, "Exit Loop") | messages]}
  end

  @spec do_send_message(FlowContext.t(), Action.t(), [Message.t()], map()) ::
          {:ok, map(), any()}
  defp do_send_message(
         context,
         action,
         messages,
         %{
           body: body,
           text: text,
           cid: cid,
           flow_label: flow_label,
           attachment_details: attachment_details
         }
       ) do
    organization_id = context.organization_id
    {attachment, type, url} = attachment_details

    {type, media_id} =
      get_media_from_attachment(attachment, text, context, cid, {type, url})

    attrs = %{
      uuid: action.node_uuid,
      body: body,
      type: type,
      media_id: media_id,
      receiver_id: cid,
      organization_id: organization_id,
      flow_label: flow_label,
      flow_id: context.flow_id,
      message_broadcast_id: context.message_broadcast_id,
      send_at: DateTime.add(DateTime.utc_now(), max(context.delay, action.delay)),
      is_optin_flow: Flows.optin_flow?(context.flow),
      channel: channel_for(context, cid)
    }

    attrs
    |> Messages.create_and_send_message()
    |> handle_message_result(context, messages, attrs)
  end

  # The reply's channel follows the recipient: the flow's own channel when replying to the flow's
  # contact, but :whatsapp for a broadcast to a *different* contact (e.g. a notify-staff node) —
  # the web channel is a live per-contact socket that can only reach the widget's owner.
  @spec channel_for(FlowContext.t(), non_neg_integer()) :: atom()
  defp channel_for(context, cid) do
    if cid == context.contact_id, do: context.channel, else: :whatsapp
  end

  defp handle_message_result(result, context, messages, attrs) do
    case result do
      {:ok, message} ->
        context = FlowContext.update_recent(context, message, :recent_outbound)
        {:ok, %{context | delay: context.delay + @min_delay}, messages}

      {:error, error} ->
        error(context, error, attrs)
    end
  end

  @spec error(FlowContext.t(), any(), map(), String.t() | nil) :: {:ok, map(), any()}
  defp error(context, error, attrs, prefix \\ nil) do
    prefix =
      if is_nil(prefix),
        do: "Error sending message",
        else: prefix

    message =
      "#{prefix}, resetting context: #{Glific.SafeLog.safe_inspect(error)}, #{Glific.SafeLog.safe_inspect(attrs)}"

    # returning for now, but resetting the context
    context = FlowContext.reset_all_contexts(context, message)
    {:ok, context, []}
  end

  @spec handle_attachment_expression(FlowContext.t(), String.t(), String.t()) :: tuple()
  defp handle_attachment_expression(context, "expression", expression),
    do:
      FlowContext.parse_context_string(context, expression)
      |> Glific.execute_eex()
      |> Messages.get_media_type_from_url()

  defp handle_attachment_expression(_context, type, url),
    do: {type, url}

  @doc """
  Contact opts in via a flow
  """
  @spec optin(FlowContext.t(), Keyword.t()) :: FlowContext.t()
  def optin(context, opts \\ [])

  def optin(%FlowContext{channel: :web} = context, _opts) do
    contact = context.contact

    with {:error, error} <-
           Contacts.contact_opted_in(:web, contact, %{organization_id: contact.organization_id},
             method: "flow"
           ) do
      Glific.log_error(
        "Could not record a web flow opt-in for contact #{contact.id}: " <>
          Glific.SafeLog.safe_inspect(error)
      )
    end

    context
  end

  def optin(context, opts) do
    # We need to update the contact with optout_time and status
    context.contact
    |> Map.from_struct()
    |> Map.merge(Enum.into(opts, %{}))
    |> Contacts.optin_contact()

    context
  end

  @doc """
  Contact opts out
  """
  @spec optout(FlowContext.t()) :: FlowContext.t()
  def optout(context) do
    # Web opt-out is not recorded yet, so a web flow's opt-out node still withdraws WhatsApp consent.
    Contacts.contact_opted_out(
      :whatsapp,
      context.contact.phone,
      context.contact.organization_id,
      DateTime.utc_now(),
      # at some point we might want to add flow name
      "Glific Flows"
    )

    context
  end

  @spec get_interactive_template_id(Action.t(), FlowContext.t()) :: integer | nil
  defp get_interactive_template_id(action, context) do
    if is_nil(action.interactive_template_expression) do
      action.interactive_template_id
    else
      FlowContext.parse_context_string(context, action.interactive_template_expression)
      |> Glific.execute_eex()
      # We will only allow id to be dynamic for now.
      |> Glific.parse_maybe_integer!()
    end
  end

  @spec get_params_count(String.t(), map()) :: integer
  defp get_params_count(params_count, message_vars) do
    params_count
    |> MessageVarParser.parse(message_vars)
    |> Glific.parse_maybe_integer()
    |> case do
      {:ok, nil} -> 0
      {:ok, value} -> value
      _ -> 0
    end
  end

  @spec get_attachment_details(String.t() | nil | map(), FlowContext.t()) :: {atom(), any()}
  defp get_attachment_details(attachment, context) do
    if attachment == %{} or is_nil(attachment) do
      {:text, nil}
    else
      [type | _tail] = Map.keys(attachment)
      url = String.trim(attachment[type])

      handle_attachment_expression(context, type, url)
    end
  end

  @spec get_caption(atom(), String.t(), String.t()) :: String.t()
  defp get_caption(:document, url, _template_body) do
    Path.basename(url)
  end

  defp get_caption(_, _, template_body), do: template_body
end
