defmodule GlificWeb.UserSocketTest do
  use GlificWeb.ConnCase

  alias Absinthe.GraphqlWS.Socket
  alias Glific.{Fixtures, Repo, Users.User}
  alias GlificWeb.{APIAuthPlug, Endpoint, UserSocket}
  alias Phoenix.Socket.Broadcast

  @pow_config [otp_app: :glific]

  setup %{conn: conn} do
    contact = Fixtures.contact_fixture()

    user =
      Repo.insert!(%User{
        phone: "+919820198767",
        contact_id: contact.id,
        organization_id: contact.organization_id,
        language_id: 1
      })

    conn = %{conn | secret_key_base: Endpoint.config(:secret_key_base)}

    {%{private: %{api_access_token: access_token}} = conn, _user} =
      APIAuthPlug.create(conn, user, @pow_config)

    socket = %Socket{
      absinthe: %{opts: [context: %{}]},
      connect_info: %{},
      endpoint: Endpoint,
      handler: UserSocket,
      keepalive: 0,
      pubsub: Glific.PubSub
    }

    {:ok, conn: conn, user: user, access_token: access_token, socket: socket}
  end

  defp assert_socket_closes(socket) do
    assert_receive %Broadcast{event: "disconnect"} = message
    assert {:stop, :normal, _socket} = UserSocket.handle_message(message, socket)
  end

  test "a socket is refused without a valid token", %{socket: socket} do
    assert {:error, %{}, _socket} = UserSocket.handle_init(%{"authToken" => "bad"}, socket)
    assert {:error, %{}, _socket} = UserSocket.handle_init(%{}, socket)
  end

  test "logging out closes the socket opened with that session", %{
    conn: conn,
    access_token: access_token,
    socket: socket
  } do
    assert {:ok, _payload, socket} =
             UserSocket.handle_init(%{"authToken" => access_token}, socket)

    conn
    |> Plug.Conn.put_req_header("authorization", access_token)
    |> APIAuthPlug.delete(@pow_config)

    assert_socket_closes(socket)
  end

  test "ending every session of the user closes the user's sockets", %{
    user: user,
    access_token: access_token,
    socket: socket
  } do
    assert {:ok, _payload, socket} =
             UserSocket.handle_init(%{"authToken" => access_token}, socket)

    APIAuthPlug.delete_all_user_sessions(@pow_config, user)

    assert_socket_closes(socket)
  end

  test "other messages leave the socket open", %{socket: socket} do
    assert {:ok, ^socket} = UserSocket.handle_message(:unknown, socket)
  end
end
