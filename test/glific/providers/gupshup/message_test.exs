defmodule Glific.Providers.Gupshup.MessageTest do
  use Glific.DataCase

  alias Glific.{
    Contacts.Contact,
    Messages.Message,
    Providers.Gupshup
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

  test "post_text/2 and post_template/3 refuse a contact without a phone",
       %{organization_id: organization_id} do
    contact = %Contact{phone: nil, organization_id: organization_id}

    assert {:error, :no_phone} == Gupshup.Message.post_text(contact, "hello")

    assert {:error, :no_phone} ==
             Gupshup.Message.post_template(contact, %{uuid: Ecto.UUID.generate()}, ["1"])
  end
end
