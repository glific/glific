defmodule GlificWeb.UserSocket do
  @moduledoc false

  use Absinthe.GraphqlWS.Socket,
    schema: GlificWeb.Schema,
    pipeline: {GlificWeb.Schema.Phase.OperationName, :socket_pipeline}

  require Logger

  alias GlificWeb.APIAuthPlug

  # create pow_config for authentication
  @pow_config otp_app: :glific

  @impl true
  def handle_init(%{"authToken" => token}, socket) do
    %Plug.Conn{secret_key_base: socket.endpoint.config(:secret_key_base)}
    |> APIAuthPlug.get_credentials(token, @pow_config)
    |> case do
      nil ->
        Logger.error("UserSocket connection failed due to authentication failure")
        {:error, %{}, socket}

      {user, metadata} ->
        Logger.info("Verifying tokens: user_id: '#{user.id}'")
        fingerprint = Keyword.fetch!(metadata, :fingerprint)

        socket =
          socket
          |> assign(:assigns, fingerprint)
          |> assign(:assigns, user)
          |> assign_context(current_user: user)

        Glific.Repo.put_current_user(user)
        Glific.Repo.put_organization_id(user.organization_id)
        Glific.PostHog.put_distinct_id(to_string(user.id))

        :ok = socket.endpoint.subscribe(APIAuthPlug.session_socket_topic(fingerprint))
        :ok = socket.endpoint.subscribe(APIAuthPlug.user_socket_topic(user.id))

        {:ok, %{name: user.name}, socket}
    end
  end

  # This function will be called when there was no authentication information
  def handle_init(_params, socket), do: {:error, %{}, socket}

  @impl true
  def handle_message(%Phoenix.Socket.Broadcast{event: "disconnect"}, socket),
    do: {:stop, :normal, socket}

  def handle_message(_message, socket), do: {:ok, socket}
end
