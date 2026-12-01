defmodule GlificWeb.Providers.Maytapi.Controllers.MessageEventController do
  @moduledoc """
  Dedicated controller to handle all the message status requests like sent, delivered etc..
  """
  use GlificWeb, :controller
  use Publicist

  alias Glific.{
    Communications,
    Providers.Maytapi,
    Providers.Maytapi,
    Providers.Maytapi.Instrumentation,
    Repo
  }

  @message_event_type %{
    "delivered" => :delivered,
    "reached" => :reached,
    "seen" => :seen,
    # for sound messages
    "played" => :played,
    "deleted" => :deleted
  }

  @doc """
  Default handle for all message event callbacks
  """
  @spec handler(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def handler(conn, params) do
    Glific.Task.Supervisor.start_child(fn ->
      Repo.put_process_state(conn.assigns.organization_id)
      update_statuses(params, conn.assigns.organization_id)
    end)

    json(conn, nil)
  end

  @doc """
  Handles reactions delivered as message events
  """
  @spec reaction(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def reaction(conn, %{"message" => %{"fromMe" => true}}) do
    # the managed phone is the organization itself, not a group member,
    # so its reactions must not create a contact or a group membership
    Instrumentation.track_receive("reaction_from_me", conn.assigns.organization_id)
    json(conn, nil)
  end

  def reaction(conn, params) do
    organization_id = conn.assigns.organization_id

    Glific.Task.Supervisor.start_child(fn ->
      Repo.put_process_state(organization_id)

      params
      |> Maytapi.Message.receive_reaction()
      |> handle_reactions(organization_id)
    end)

    json(conn, nil)
  end

  @doc """
  Handles poll votes delivered as message events
  """
  @spec poll_vote(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def poll_vote(conn, params) do
    organization_id = conn.assigns.organization_id

    Glific.Task.Supervisor.start_child(fn ->
      Repo.put_process_state(organization_id)
      Instrumentation.track_receive("poll_vote", organization_id)

      params
      |> Maytapi.Message.receive_poll_vote()
      |> Communications.GroupMessage.receive_poll_vote(organization_id)
    end)

    json(conn, nil)
  end

  @spec update_statuses(map(), non_neg_integer()) :: any()
  defp update_statuses(%{"type" => "error"} = params, org_id) do
    do_update_error_status(params, org_id)
  end

  defp update_statuses(%{"data" => responses} = _params, org_id) do
    responses
    |> Enum.each(fn response ->
      case response do
        # the ack copy of a poll vote has counts but no voters, so saving it would wipe the
        # voters the message-format refresh stored
        %{"options" => _options} ->
          Instrumentation.track_receive("poll_response_ack_skipped", org_id)

        # Maytapi sends every reaction both here and as a message event; saving both copies
        # lets a late copy overwrite a newer reaction, so only the message event is saved
        # Maytapi sends every reaction both here and as a message event; saving both copies
        # lets a late copy overwrite a newer reaction, so only the message event is saved
        %{"reaction" => _reaction} ->
          Instrumentation.track_receive("reaction_ack_skipped", org_id)
          Instrumentation.track_receive("reaction_ack_skipped", org_id)

        %{"ackType" => ack_type} ->
          do_update_status(response, ack_type, org_id)

        _ ->
          Instrumentation.track_receive("unhandled_event", org_id)
      end
    end)
  end

  defp update_statuses(_payload, _org_id) do
    # catch-all for payloads we dont want to handle
    nil
  end

  # Updates the provider message statuses based on provider message id
  @spec do_update_status(map(), String.t(), non_neg_integer()) :: any()
  defp do_update_status(params, ack_type, org_id) do
    status = Map.get(@message_event_type, ack_type)
    bsp_message_id = Map.get(params, "msgId")

    Communications.GroupMessage.update_bsp_status(
      bsp_message_id,
      status,
      org_id,
      params["rxid"]
    )

    Communications.GroupMessage.update_bsp_status(
      bsp_message_id,
      status,
      org_id,
      params["rxid"]
    )

    Instrumentation.track_status(status || :unknown, org_id)
  end

  @spec do_update_error_status(map(), non_neg_integer()) :: any()
  defp do_update_error_status(params, org_id) do
    bsp_message_id = Map.get(params["data"], "id")
    Communications.GroupMessage.update_bsp_error_status(bsp_message_id, params, org_id)
    Instrumentation.track_status(:error, org_id)
  end

  @spec handle_reactions(map(), non_neg_integer()) :: any()
  defp handle_reactions(params, org_id) do
    Instrumentation.track_receive("reaction", org_id)

    params
    |> Communications.GroupMessage.receive_reaction_msg(org_id)
  end
end
