defmodule GlificWeb.WebChannel.MessageSerializerTest do
  @moduledoc false
  # Not async: one test toggles a FunWithFlags flag, which is global state.
  use Glific.DataCase

  alias Glific.{Fixtures, GcsFixtures, Repo}
  alias GlificWeb.WebChannel.MessageSerializer

  describe "serialize/1" do
    test "a text message keeps its body", %{organization_id: organization_id} do
      message = Fixtures.message_fixture(%{body: "hello there", organization_id: organization_id})

      assert %{body: "hello there", media: nil} = MessageSerializer.serialize(message)
    end

    # The caption of a media message lives on the media row, not message.body, and the widget
    # renders body as the caption — so it must be surfaced there or it is silently dropped.
    test "a media message surfaces its caption as the body", %{organization_id: organization_id} do
      media =
        Fixtures.message_media_fixture(%{
          caption: "here we go again",
          organization_id: organization_id
        })

      message =
        Fixtures.message_fixture(%{
          type: :image,
          body: "",
          media_id: media.id,
          organization_id: organization_id
        })
        |> Repo.preload(:media)

      serialized = MessageSerializer.serialize(message)

      assert serialized.body == "here we go again"
      assert serialized.media == %{url: media.url}
    end

    test "a media message with no caption serializes an empty body", %{
      organization_id: organization_id
    } do
      media = Fixtures.message_media_fixture(%{caption: "", organization_id: organization_id})

      message =
        Fixtures.message_fixture(%{
          type: :image,
          body: "",
          media_id: media.id,
          organization_id: organization_id
        })
        |> Repo.preload(:media)

      assert %{body: ""} = MessageSerializer.serialize(message)
    end

    test "media in the organization's bucket is sent to the browser signed", %{
      organization_id: organization_id
    } do
      {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()
      bucket = "org-#{organization_id}-media"

      GcsFixtures.create_gcs_credential(
        organization_id,
        bucket,
        "media@example.iam.gserviceaccount.com",
        private_key_pem
      )

      raw_url = "https://storage.googleapis.com/#{bucket}/web/photo.png"
      media = Fixtures.message_media_fixture(%{url: raw_url, organization_id: organization_id})

      message =
        Fixtures.message_fixture(%{
          type: :image,
          body: "",
          media_id: media.id,
          organization_id: organization_id
        })
        |> Repo.preload(:media)

      FunWithFlags.enable(:gcs_signed_urls_enabled,
        for_actor: %{organization_id: organization_id}
      )

      %{media: %{url: url}} = MessageSerializer.serialize(message)

      FunWithFlags.disable(:gcs_signed_urls_enabled,
        for_actor: %{organization_id: organization_id}
      )

      assert String.starts_with?(url, raw_url <> "?")
      assert url =~ "X-Goog-Expires=86400"
    end
  end
end
