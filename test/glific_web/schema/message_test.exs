defmodule GlificWeb.Schema.MessageTest do
  alias Glific.{
    Contacts,
    Contacts.Contact,
    Fixtures,
    GcsFixtures,
    Messages.Message,
    Partners,
    Repo,
    Seeds.SeedsDev,
    Templates.SessionTemplate,
    WhatsappForms.WhatsappFormResponse
  }

  use GlificWeb.ConnCase

  use Wormwood.GQLCase

  setup do
    default_provider = SeedsDev.seed_providers()
    organization = SeedsDev.seed_organizations()
    SeedsDev.hsm_templates(organization)
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_contacts()
    SeedsDev.seed_messages()
    Fixtures.session_template_fixture()
    :ok
  end

  load_gql(
    :create_and_send_message,
    GlificWeb.Schema,
    "assets/gql/messages/create_and_send_message.gql"
  )

  load_gql(
    :create_and_send_message_to_group,
    GlificWeb.Schema,
    "assets/gql/messages/create_and_send_message_to_group.gql"
  )

  load_gql(
    :send_hsm_message,
    GlificWeb.Schema,
    "assets/gql/messages/send_hsm_message.gql"
  )

  load_gql(
    :send_hsm_message_to_group,
    GlificWeb.Schema,
    "assets/gql/messages/send_hsm_message_to_group.gql"
  )

  load_gql(
    :send_session_message,
    GlificWeb.Schema,
    "assets/gql/messages/send_session_message.gql"
  )

  load_gql(:count, GlificWeb.Schema, "assets/gql/messages/count.gql")
  load_gql(:list, GlificWeb.Schema, "assets/gql/messages/list.gql")
  load_gql(:by_id, GlificWeb.Schema, "assets/gql/messages/by_id.gql")
  load_gql(:media_content, GlificWeb.Schema, "assets/gql/messages/media_content.gql")
  load_gql(:create, GlificWeb.Schema, "assets/gql/messages/create.gql")
  load_gql(:update, GlificWeb.Schema, "assets/gql/messages/update.gql")
  load_gql(:delete, GlificWeb.Schema, "assets/gql/messages/delete.gql")
  load_gql(:clear, GlificWeb.Schema, "assets/gql/messages/clear.gql")

  test "messages field returns list of messages", %{staff: user} do
    result = auth_query_gql_by(:list, user)
    assert {:ok, query_data} = result

    messages = get_in(query_data, [:data, "messages"])
    assert [_ | _] = messages

    [message | _] = messages

    # lets ensure that the sender and receiver field exists and has a valid id
    assert get_in(message, ["sender", "id"]) > 0
    assert get_in(message, ["receiver", "id"]) > 0
  end

  test "messages field returns list of messages based on limits in opts", %{staff: user} do
    Enum.each(1..50, fn _x -> Fixtures.message_fixture(%{}) end)
    result = auth_query_gql_by(:list, user, variables: %{"opts" => %{}})
    assert {:ok, query_data} = result
    messages = get_in(query_data, [:data, "messages"])
    assert length(messages) == 25

    # messages field returns list of messages when limit passed is more than 50
    result = auth_query_gql_by(:list, user, variables: %{"opts" => %{"limit" => 60}})
    assert {:ok, query_data} = result
    messages = get_in(query_data, [:data, "messages"])
    assert length(messages) == 50
  end

  test "messages field returns list of messages in various filters", %{staff: user} do
    result =
      auth_query_gql_by(:list, user,
        variables: %{"filter" => %{"body" => "Default message body"}}
      )

    assert {:ok, query_data} = result

    messages = get_in(query_data, [:data, "messages"])
    assert [_ | _] = messages
    [message | _] = messages
    assert get_in(message, ["body"]) == "Default message body"

    result =
      auth_query_gql_by(:list, user,
        variables: %{"filter" => %{"receiver" => "Default receiver"}}
      )

    assert {:ok, query_data} = result

    messages = get_in(query_data, [:data, "messages"])
    assert [_ | _] = messages
    [message | _] = messages
    assert get_in(message, ["receiver", "name"]) == "Default receiver"

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"user" => "John"}})
    assert {:ok, query_data} = result

    messages = get_in(query_data, [:data, "messages"])
    assert messages == []
  end

  test "messages with flow_id filters", %{staff: user} = attrs do
    SeedsDev.seed_test_flows()
    [flow | _tail] = Glific.Flows.list_flows(%{filter: attrs})
    contact = Fixtures.contact_fixture(attrs)
    {:ok, _flow} = Glific.Flows.start_contact_flow(flow, contact)

    message =
      Message
      |> Ecto.Query.last()
      |> Repo.one()

    result =
      auth_query_gql_by(:list, user, variables: %{"filter" => %{"flowId" => message.flow_id}})

    assert {:ok, query_data} = result
    messages = get_in(query_data, [:data, "messages"])
    assert [_ | _] = messages
    [flow_message | _] = messages

    assert String.to_integer(flow_message["id"]) == message.id

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"flowId" => 99_999}})

    assert {:ok, query_data} = result
    messages = get_in(query_data, [:data, "messages"])

    assert messages == []
  end

  test "messages field returns list of messages in desc order", %{staff: user} do
    result = auth_query_gql_by(:list, user, variables: %{"opts" => %{"order" => "DESC"}})
    assert {:ok, query_data} = result

    messages = get_in(query_data, [:data, "messages"])
    assert [_ | _] = messages

    [message | _] = messages

    assert get_in(message, ["body"]) == "ZZZ message body for order test"
  end

  test "messages field obeys limit and offset", %{staff: user} do
    result =
      auth_query_gql_by(:list, user, variables: %{"opts" => %{"limit" => 1, "offset" => 0}})

    assert {:ok, query_data} = result
    assert length(get_in(query_data, [:data, "messages"])) == 1

    result =
      auth_query_gql_by(:list, user, variables: %{"opts" => %{"limit" => 3, "offset" => 1}})

    assert {:ok, query_data} = result

    messages = get_in(query_data, [:data, "messages"])
    assert length(messages) == 3

    # lets make sure we don't get Test as a message
    assert get_in(messages, [Access.at(0), "body"]) != "Test"
    assert get_in(messages, [Access.at(1), "body"]) != "Test"
    assert get_in(messages, [Access.at(2), "body"]) != "Test"
  end

  test "count returns the number of messages", %{staff: user} do
    {:ok, query_data} = auth_query_gql_by(:count, user)
    assert get_in(query_data, [:data, "countMessages"]) > 5

    {:ok, query_data} =
      auth_query_gql_by(:count, user,
        variables: %{"filter" => %{"body" => "This message should never ever exist"}}
      )

    assert get_in(query_data, [:data, "countMessages"]) == 0

    {:ok, query_data} =
      auth_query_gql_by(:count, user,
        variables: %{"filter" => %{"body" => "default message body"}}
      )

    assert get_in(query_data, [:data, "countMessages"]) == 1
  end

  test "message id returns one message or nil", %{staff: user} do
    body = "Default message body"
    {:ok, message} = Repo.fetch_by(Message, %{body: body, organization_id: user.organization_id})

    result = auth_query_gql_by(:by_id, user, variables: %{"id" => message.id})
    assert {:ok, query_data} = result

    message_body = get_in(query_data, [:data, "message", "message", "body"])
    assert message_body == body

    result = auth_query_gql_by(:by_id, user, variables: %{"id" => 123_456})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "message", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "message id returns one message or nil from last flow started", %{staff: user} = attrs do
    SeedsDev.seed_test_flows()
    [flow | _tail] = Glific.Flows.list_flows(%{filter: attrs})
    contact = Fixtures.contact_fixture(attrs)
    {:ok, _flow} = Glific.Flows.start_contact_flow(flow, contact)

    message =
      Message
      |> Ecto.Query.last()
      |> Repo.one()

    result = auth_query_gql_by(:by_id, user, variables: %{"id" => message.id})
    assert {:ok, query_data} = result
    send_by = get_in(query_data, [:data, "message", "message", "sendBy"])
    assert send_by == "Flow: Help Workflow"
  end

  test "create a message and test possible scenarios and errors", %{staff: user} do
    message = Fixtures.message_fixture()

    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "body" => "Message body",
            "flow" => "OUTBOUND",
            "receiverId" => message.receiver_id,
            "senderId" => message.sender_id,
            "type" => "TEXT"
          }
        }
      )

    assert {:ok, query_data} = result
    assert "Message body" = get_in(query_data, [:data, "createMessage", "message", "body"])

    # create message without required attributes
    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "body" => "Message body",
            "flow" => "OUTBOUND",
            "type" => "TEXT"
          }
        }
      )

    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "createMessage", "errors", Access.at(0), "message"]) =~
             "can't be blank"
  end

  test "update a message and test possible scenarios and errors", %{user: user} do
    body = "Default message body"
    {:ok, message} = Repo.fetch_by(Message, %{body: body, organization_id: user.organization_id})

    result =
      auth_query_gql_by(:update, user,
        variables: %{"id" => message.id, "input" => %{"body" => "Updated body"}}
      )

    assert {:ok, query_data} = result
    assert "Updated body" = get_in(query_data, [:data, "updateMessage", "message", "body"])

    result =
      auth_query_gql_by(:update, user,
        variables: %{
          "id" => message.id,
          "input" => %{"sender_id" => ""}
        }
      )

    assert {:ok, query_data} = result
    message = get_in(query_data, [:data, "updateMessage", "errors", Access.at(0), "message"])
    assert message =~ "Sender_id: is invalid"
  end

  test "delete a message", %{user: user} do
    body = "Default message body"
    {:ok, message} = Repo.fetch_by(Message, %{body: body, organization_id: user.organization_id})

    result = auth_query_gql_by(:delete, user, variables: %{"id" => message.id})
    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "deleteMessage", "errors"]) == [nil]

    result = auth_query_gql_by(:delete, user, variables: %{"id" => message.id})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "deleteMessage", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "clear messages of a contact", %{user: user} do
    body = "Default message body"
    {:ok, message} = Repo.fetch_by(Message, %{body: body, organization_id: user.organization_id})

    result = auth_query_gql_by(:clear, user, variables: %{"contactId" => message.contact_id})
    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "clearMessages", "errors"]) == nil
    assert get_in(query_data, [:data, "clearMessages", "success"]) == true

    result = auth_query_gql_by(:clear, user, variables: %{"contactId" => 9_999_999})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "clearMessages", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "clear messages of a contact on one channel", %{user: user} do
    contact = Fixtures.contact_fixture()

    [whatsapp, web] =
      Enum.map([:whatsapp, :web], fn channel ->
        Fixtures.message_fixture(%{
          sender_id: contact.id,
          receiver_id: contact.id,
          contact_id: contact.id,
          channel: channel
        })
      end)

    result =
      auth_query_gql_by(:clear, user, variables: %{"contactId" => contact.id, "channel" => "WEB"})

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "clearMessages", "success"]) == true

    assert {:error, _} = Repo.fetch(Message, web.id)
    assert {:ok, _} = Repo.fetch(Message, whatsapp.id)
  end

  test "clearing a contact's messages without a channel clears only WhatsApp", %{user: user} do
    contact = Fixtures.contact_fixture()

    [whatsapp, web] =
      Enum.map([:whatsapp, :web], fn channel ->
        Fixtures.message_fixture(%{
          sender_id: contact.id,
          receiver_id: contact.id,
          contact_id: contact.id,
          channel: channel
        })
      end)

    result = auth_query_gql_by(:clear, user, variables: %{"contactId" => contact.id})

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "clearMessages", "success"]) == true

    assert {:error, _} = Repo.fetch(Message, whatsapp.id)
    assert {:ok, _} = Repo.fetch(Message, web.id)
  end

  test "send message to a group", %{staff: user} = attrs do
    [cg1 | _] = Fixtures.group_contacts_fixture(attrs)

    result =
      auth_query_gql_by(:create_and_send_message_to_group, user,
        variables: %{
          "input" => %{
            "body" => "Message body",
            "flow" => "OUTBOUND",
            "type" => "TEXT",
            "sender_id" => Partners.organization_contact_id(user.organization_id)
          },
          "group_id" => cg1.group_id
        }
      )

    assert {:ok, query_data} = result
    contact_ids = get_in(query_data, [:data, "createAndSendMessageToGroup", "contactIds"])
    assert length(contact_ids) >= 2
  end

  test "send hsm message to a group", %{staff: user} = attrs do
    [cg1 | _] = Fixtures.group_contacts_fixture(attrs)

    label = "OTP Message"

    {:ok, hsm_template} =
      Repo.fetch_by(SessionTemplate, %{label: label, organization_id: user.organization_id})

    parameters = ["param1", "param2", "param3"]

    result =
      auth_query_gql_by(:send_hsm_message_to_group, user,
        variables: %{
          "template_id" => hsm_template.id,
          "group_id" => cg1.group_id,
          "parameters" => parameters
        }
      )

    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "sendHsmMessageToGroup", "errors"]) == nil
    assert get_in(query_data, [:data, "sendHsmMessageToGroup", "contactIds"]) != []
  end

  test "send hsm message to an opted in contact", %{staff: user} do
    contact = Glific.Fixtures.contact_fixture()

    label = "OTP Message"

    {:ok, hsm_template} =
      Repo.fetch_by(SessionTemplate, %{label: label, organization_id: user.organization_id})

    param_with_extra_spaces = "Param \n   with \n   Extra     Space"
    parameters = ["param1", "param2", param_with_extra_spaces]

    result =
      auth_query_gql_by(:send_hsm_message, user,
        variables: %{
          "template_id" => hsm_template.id,
          "receiver_id" => contact.id,
          "parameters" => parameters
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "sendHsmMessage", "errors"]) == nil
    assert get_in(query_data, [:data, "sendHsmMessage", "message", "is_hsm"]) == true

    # it removes the extra spaces and new lines from the hsm params. (WABA policy)
    message_body = get_in(query_data, [:data, "sendHsmMessage", "message", "body"])
    assert String.contains?(message_body, param_with_extra_spaces) == false
    assert String.contains?(message_body, "Param with Extra Space") == true
  end

  test "create and send a message to valid contact", %{staff: user} do
    contact = Fixtures.contact_fixture()

    {:ok, contact} =
      Contacts.update_contact(contact, %{
        last_message_at: DateTime.utc_now(),
        bsp_status: :session_and_hsm,
        optin_time: DateTime.utc_now()
      })

    result =
      auth_query_gql_by(:create_and_send_message, user,
        variables: %{
          "input" => %{
            "body" => "Message body",
            "flow" => "OUTBOUND",
            "receiverId" => contact.id,
            "senderId" => Partners.organization_contact_id(user.organization_id),
            "type" => "TEXT"
          }
        }
      )

    assert {:ok, query_data} = result
    message = get_in(query_data, [:data, "createAndSendMessage", "message"])
    assert message["body"] == "Message body"
    assert message["sendBy"] == "some name"
  end

  test "create and send a message should parse the message body", %{staff: user} do
    contact = Fixtures.contact_fixture()

    {:ok, contact} =
      Contacts.update_contact(contact, %{
        last_message_at: DateTime.utc_now(),
        bsp_status: :session_and_hsm,
        optin_time: DateTime.utc_now()
      })

    result =
      auth_query_gql_by(:create_and_send_message, user,
        variables: %{
          "input" => %{
            "body" => "A message for @contact.name",
            "flow" => "OUTBOUND",
            "receiverId" => contact.id,
            "senderId" => Partners.organization_contact_id(user.organization_id),
            "type" => "TEXT"
          }
        }
      )

    assert {:ok, query_data} = result
    message = get_in(query_data, [:data, "createAndSendMessage", "message"])
    assert message["body"] == "A message for " <> contact.name
  end

  test "create and send a message to invalid contact will not create a message", %{staff: user} do
    contact = Fixtures.contact_fixture()

    Contacts.contact_opted_out(
      :whatsapp,
      contact.phone,
      contact.organization_id,
      DateTime.utc_now()
    )

    message_body = Faker.Lorem.sentence()

    result =
      auth_query_gql_by(:create_and_send_message, user,
        variables: %{
          "input" => %{
            "body" => message_body,
            "flow" => "OUTBOUND",
            "receiverId" => contact.id,
            "senderId" => Partners.organization_contact_id(user.organization_id),
            "type" => "TEXT"
          }
        }
      )

    assert {:error, ["Elixir.Glific.Messages.Message", "Resource not found"]} ==
             Repo.fetch_by(Message, %{
               contact_id: contact.id,
               body: message_body,
               organization_id: user.organization_id
             })

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "createAndSendMessage"]) == nil

    message = get_in(query_data, [:errors, Access.at(0)])[:message]
    assert message == "Contact status is not valid."
  end

  test "send session message", %{staff: user} do
    body = "Default Template"

    {:ok, session_template} =
      Repo.fetch_by(SessionTemplate, %{body: body, organization_id: user.organization_id})

    name = "Adelle Cavin"
    {:ok, contact} = Repo.fetch_by(Contact, %{name: name, organization_id: user.organization_id})

    result =
      auth_query_gql_by(:send_session_message, user,
        variables: %{"id" => session_template.id, "receiver_id" => contact.id}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "sendSessionMessage", "errors"]) == nil
  end

  test "interactive content and form response media in the organization's bucket are returned signed",
       %{staff: user} do
    organization_id = user.organization_id
    {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()
    bucket = "org-#{organization_id}-media"

    GcsFixtures.create_gcs_credential(
      organization_id,
      bucket,
      "media@example.iam.gserviceaccount.com",
      private_key_pem
    )

    header_url = "https://storage.googleapis.com/#{bucket}/uploads/header.png"
    photo_url = "https://storage.googleapis.com/#{bucket}/whatsapp_forms/photo.jpg"
    {:ok, whatsapp_form} = Fixtures.whatsapp_form_fixture()
    contact = Fixtures.contact_fixture()

    form_response =
      %WhatsappFormResponse{}
      |> WhatsappFormResponse.changeset(%{
        raw_response: %{
          "name" => "Asha",
          "photo" => [
            %{
              "id" => "1",
              "mime_type" => "image/jpeg",
              "file_name" => "photo.jpg",
              "gcs_url" => photo_url
            }
          ]
        },
        submitted_at: DateTime.utc_now(),
        contact_id: contact.id,
        whatsapp_form_id: whatsapp_form.id,
        organization_id: organization_id
      })
      |> Repo.insert!()

    message =
      Fixtures.message_fixture(%{
        type: :whatsapp_form_response,
        interactive_content: %{"type" => "quick_reply", "content" => %{"url" => header_url}},
        whatsapp_form_response_id: form_response.id
      })

    FunWithFlags.enable(:gcs_signed_urls_enabled, for_actor: %{organization_id: organization_id})
    result = auth_query_gql_by(:media_content, user, variables: %{"id" => message.id})
    FunWithFlags.disable(:gcs_signed_urls_enabled, for_actor: %{organization_id: organization_id})

    assert {:ok, query_data} = result
    message_data = get_in(query_data, [:data, "message", "message"])
    interactive_content = Jason.decode!(message_data["interactiveContent"])
    raw_response = Jason.decode!(message_data["whatsappFormResponse"]["rawResponse"])

    signed_header_url = interactive_content["content"]["url"]
    [%{"gcs_url" => signed_photo_url}] = raw_response["photo"]

    for {signed_url, raw_url} <- [{signed_header_url, header_url}, {signed_photo_url, photo_url}] do
      assert String.starts_with?(signed_url, raw_url <> "?")
      assert signed_url =~ "X-Goog-Signature="
      assert signed_url =~ "X-Goog-Expires=86400"
    end

    assert raw_response["name"] == "Asha"

    assert Repo.get!(WhatsappFormResponse, form_response.id).raw_response["photo"]
           |> hd()
           |> Map.get("gcs_url") == photo_url
  end
end
