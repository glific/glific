defmodule Glific.Providers.Gupshup.MessageTest do
  use Glific.DataCase

  alias Glific.{
    Contacts.Contact,
    Messages.Message,
    Providers.Gupshup,
    Providers.Gupshup.V3.SessionPayload
  }

  test "send_text/2 refuses a receiver without a phone instead of calling the BSP",
       %{organization_id: organization_id} do
    message = %Message{
      body: "hello",
      is_hsm: false,
      uuid: Ecto.UUID.generate(),
      organization_id: organization_id,
      receiver: %Contact{phone: nil}
    }

    assert {:error, :no_phone} == Gupshup.Message.send_text(message)
  end

  describe "receive_interactive/1" do
    defp button_reply(reply_id),
      do: %{
        "payload" => %{
          "id" => "inbound-id",
          "payload" => %{"id" => reply_id, "title" => "Good", "reply" => "Good 1"},
          "sender" => %{"phone" => "917834811115", "name" => "Asha"},
          "type" => "button_reply"
        }
      }

    test "returns the msgid of an option sent through V3 with a generated reply id" do
      msgid = Ecto.UUID.generate()
      reply_id = SessionPayload.option_reply_id(%{"title" => "Good"}, msgid, 1)

      assert %{interactive_content: %{"id" => ^msgid}} =
               Gupshup.Message.receive_interactive(button_reply(reply_id))
    end

    test "keeps a postback text or plain msgid as it is" do
      msgid = Ecto.UUID.generate()
      uuid_like_postback_text = "#{Ecto.UUID.generate()}_1"

      assert %{interactive_content: %{"id" => ^msgid}} =
               Gupshup.Message.receive_interactive(button_reply(msgid))

      assert %{interactive_content: %{"id" => ^uuid_like_postback_text}} =
               Gupshup.Message.receive_interactive(button_reply(uuid_like_postback_text))

      assert %{interactive_content: %{"id" => "option_1"}} =
               Gupshup.Message.receive_interactive(button_reply("option_1"))
    end
  end
end
