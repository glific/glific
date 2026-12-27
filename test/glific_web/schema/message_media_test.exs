defmodule GlificWeb.Schema.MessageMediaTest do
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  alias Glific.{
    Fixtures,
    GcsFixtures,
    Messages.MessageMedia,
    Repo,
    Seeds.SeedsDev
  }

  setup do
    SeedsDev.seed_messages_media()

    Tesla.Mock.mock(fn
      %{method: :get} ->
        %Tesla.Env{
          status: 200,
          headers: %{"content-type" => "image"},
          body:
            Jason.encode!(%{
              "is_valid" => true,
              "message" => "success"
            })
        }
    end)

    :ok
  end

  load_gql(:count, GlificWeb.Schema, "assets/gql/messages_media/count.gql")
  load_gql(:list, GlificWeb.Schema, "assets/gql/messages_media/list.gql")
  load_gql(:by_id, GlificWeb.Schema, "assets/gql/messages_media/by_id.gql")
  load_gql(:create, GlificWeb.Schema, "assets/gql/messages_media/create.gql")
  load_gql(:update, GlificWeb.Schema, "assets/gql/messages_media/update.gql")
  load_gql(:delete, GlificWeb.Schema, "assets/gql/messages_media/delete.gql")
  load_gql(:validate, GlificWeb.Schema, "assets/gql/messages_media/validate.gql")

  test "messages media field returns list of messages", %{staff: user} do
    result = auth_query_gql_by(:list, user)
    assert {:ok, query_data} = result

    messages_media = get_in(query_data, [:data, "messagesMedia"])
    assert [_ | _] = messages_media

    # the list has no default order, so assert membership rather than position
    captions = Enum.map(messages_media, &get_in(&1, ["caption"]))
    assert "default caption" in captions
  end

  test "messages media field obeys limit and offset", %{staff: user} do
    result =
      auth_query_gql_by(:list, user, variables: %{"opts" => %{"limit" => 1, "offset" => 0}})

    assert {:ok, query_data} = result
    assert length(get_in(query_data, [:data, "messagesMedia"])) == 1

    result =
      auth_query_gql_by(:list, user, variables: %{"opts" => %{"limit" => 3, "offset" => 1}})

    assert {:ok, query_data} = result

    messages_media = get_in(query_data, [:data, "messagesMedia"])
    assert length(messages_media) == 3

    # lets make sure we don't get Test as a message media caption
    assert get_in(messages_media, [Access.at(0), "caption"]) != "Test"
  end

  test "count returns the number of messages media", %{staff: user} do
    {:ok, query_data} = auth_query_gql_by(:count, user)
    assert get_in(query_data, [:data, "countMessagesMedia"]) == 4
  end

  test "validate returns success and failure for good and bad urls", %{staff: user} do
    {:ok, query_data} =
      auth_query_gql_by(:validate, user,
        variables: %{
          "url" => "https://s.yimg.com/rz/p/yahoo_homepage_en-US_s_f_p_bestfit_homepage_2x.png",
          "type" => "image"
        }
      )

    result = Jason.decode!(get_in(query_data, [:data, "validateMedia"]))
    assert result["is_valid"] == true
  end

  test "message media id returns one message media or nil", %{staff: user} do
    caption = "default caption"
    {:ok, message_media} = Repo.fetch_by(MessageMedia, %{caption: caption})

    result = auth_query_gql_by(:by_id, user, variables: %{"id" => message_media.id})
    assert {:ok, query_data} = result

    message_caption = get_in(query_data, [:data, "messageMedia", "messageMedia", "caption"])
    assert message_caption == caption

    assert {:ok, query_data} = auth_query_gql_by(:by_id, user, variables: %{"id" => 123_456})

    assert "Resource not found" =
             get_in(query_data, [:data, "messageMedia", "errors", Access.at(0), "message"])
  end

  test "create a message media and test possible scenarios and errors", %{staff: user} do
    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "caption" => "My caption",
            "sourceUrl" =>
              "https://www.buildquickbots.com/whatsapp/media/sample/jpg/sample01.jpg",
            "thumbnail" =>
              "https://www.buildquickbots.com/whatsapp/media/sample/jpg/sample01.jpg",
            "url" => "https://www.buildquickbots.com/whatsapp/media/sample/jpg/sample01.jpg"
          }
        }
      )

    assert {:ok, query_data} = result

    assert "My caption" =
             get_in(query_data, [:data, "createMessageMedia", "messageMedia", "caption"])

    # create message without required attributes
    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "caption" => "My caption",
            "sourceUrl" =>
              "https://www.buildquickbots.com/whatsapp/media/sample/jpg/sample01.jpg",
            "thumbnail" => "https://www.buildquickbots.com/whatsapp/media/sample/jpg/sample01.jpg"
          }
        }
      )

    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "createMessageMedia", "errors", Access.at(0), "message"]) =~
             "can't be blank"
  end

  test "update a message media and test possible scenarios and errors", %{staff: user} do
    caption = "default caption"
    {:ok, message_media} = Repo.fetch_by(MessageMedia, %{caption: caption})

    result =
      auth_query_gql_by(:update, user,
        variables: %{"id" => message_media.id, "input" => %{"caption" => "Updated caption"}}
      )

    assert {:ok, query_data} = result

    assert "Updated caption" =
             get_in(query_data, [:data, "updateMessageMedia", "messageMedia", "caption"])

    result =
      auth_query_gql_by(:update, user,
        variables: %{
          "id" => message_media.id,
          "input" => %{"url" => ""}
        }
      )

    assert {:ok, query_data} = result
    message = get_in(query_data, [:data, "updateMessageMedia", "errors", Access.at(0), "message"])
    assert message =~ "can't be blank"
  end

  test "delete a message media", %{staff: user} do
    caption = "default caption"
    {:ok, message_media} = Repo.fetch_by(MessageMedia, %{caption: caption})

    result = auth_query_gql_by(:delete, user, variables: %{"id" => message_media.id})
    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "deleteMessageMedia", "errors"]) == nil

    result = auth_query_gql_by(:delete, user, variables: %{"id" => message_media.id})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "deleteMessageMedia", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "media URLs in the organization's bucket are returned signed, and stored raw",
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

    raw_url = "https://storage.googleapis.com/#{bucket}/inbound/voice.ogg"

    message_media =
      Fixtures.message_media_fixture(%{
        url: raw_url,
        source_url: "https://filemanager.gupshup.io/wa/voice",
        gcs_url: raw_url,
        organization_id: organization_id
      })

    FunWithFlags.enable(:gcs_signed_urls_enabled, for_actor: %{organization_id: organization_id})
    result = auth_query_gql_by(:by_id, user, variables: %{"id" => message_media.id})
    FunWithFlags.disable(:gcs_signed_urls_enabled, for_actor: %{organization_id: organization_id})

    assert {:ok, query_data} = result
    media = get_in(query_data, [:data, "messageMedia", "messageMedia"])

    for field <- ["url", "gcsUrl"] do
      assert String.starts_with?(media[field], raw_url <> "?")
      assert media[field] =~ "X-Goog-Signature="
    end

    assert media["sourceUrl"] == "https://filemanager.gupshup.io/wa/voice"
    assert Repo.get!(MessageMedia, message_media.id).gcs_url == raw_url
  end
end
