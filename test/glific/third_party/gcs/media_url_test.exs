defmodule Glific.GCS.MediaUrlTest do
  @moduledoc false
  use Glific.DataCase

  alias Glific.{Fixtures, GCS.MediaUrl, GcsFixtures}

  @flag :gcs_signed_urls_enabled

  setup %{organization_id: organization_id} do
    {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()
    bucket = "org-#{organization_id}-media"

    GcsFixtures.create_gcs_credential(
      organization_id,
      bucket,
      "org-#{organization_id}@example.iam.gserviceaccount.com",
      private_key_pem
    )

    # Flag state outlives the SQL sandbox and can't be reset in on_exit, so pin it per test.
    FunWithFlags.disable(@flag, for_actor: %{organization_id: organization_id})

    %{bucket: bucket, raw_url: "https://storage.googleapis.com/#{bucket}/uploads/a%20b.png"}
  end

  defp enable(organization_id),
    do: FunWithFlags.enable(@flag, for_actor: %{organization_id: organization_id})

  describe "tls_verify/1" do
    test "checks certificates for GCS links only" do
      assert MediaUrl.tls_verify("https://storage.googleapis.com/bucket/a.png?X-Goog-Signature=x") ==
               :verify_peer

      assert MediaUrl.tls_verify("https://cdn.example.com/a.png") == :verify_none

      assert MediaUrl.tls_verify("https://storage.googleapis.com.evil.example/a.png") ==
               :verify_none
    end
  end

  describe "sign/3" do
    test "leaves the URL alone when the flag is off", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      assert MediaUrl.sign(raw_url, organization_id) == raw_url
    end

    test "signs an object in the organization's bucket", %{
      organization_id: organization_id,
      bucket: bucket,
      raw_url: raw_url
    } do
      enable(organization_id)

      signed_url = MediaUrl.sign(raw_url, organization_id)

      assert String.starts_with?(
               signed_url,
               "https://storage.googleapis.com/#{bucket}/uploads/a%20b.png?"
             )

      assert signed_url =~ "X-Goog-Signature="
      assert signed_url =~ "X-Goog-Expires=3600"
      assert MediaUrl.sign(raw_url, organization_id, expires_in: 60) =~ "X-Goog-Expires=60"
    end

    test "leaves other buckets, other hosts, signed URLs and non-strings alone", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)
      signed_url = MediaUrl.sign(raw_url, organization_id)

      for url <- [
            "https://storage.googleapis.com/some-other-bucket/a.png",
            "https://filemanager.gupshup.io/wa/abc",
            signed_url,
            nil
          ] do
        assert MediaUrl.sign(url, organization_id) == url
      end
    end

    test "leaves the URL alone without an organization or a GCS credential", %{
      raw_url: raw_url
    } do
      assert MediaUrl.sign(raw_url, nil) == raw_url

      organization = Fixtures.organization_fixture()
      enable(organization.id)
      assert MediaUrl.sign(raw_url, organization.id) == raw_url
    end
  end

  describe "sign_all/3" do
    test "treats a non-string type field as ordinary data", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)

      response = %{
        "type" => %{"answer" => "image"},
        "photo" => [%{"type" => ["a", "b"], "gcs_url" => raw_url}]
      }

      signed = MediaUrl.sign_all(response, organization_id)

      assert signed["type"] == %{"answer" => "image"}
      assert [%{"gcs_url" => signed_url}] = signed["photo"]
      assert signed_url =~ "X-Goog-Signature="
    end

    test "signs bucket URLs in media fields, nested maps, lists and the JSON message", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)
      text = "see #{raw_url}"

      payload = %{
        "message" => Jason.encode!(%{"type" => "image", "originalUrl" => raw_url}),
        "items" => [%{"url" => raw_url}],
        "body" => text,
        "phone_id" => 42
      }

      signed_payload = MediaUrl.sign_all(payload, organization_id)

      assert signed_payload["message"] |> Jason.decode!() |> Map.get("originalUrl") =~
               "X-Goog-Signature="

      assert [%{"url" => item_url}] = signed_payload["items"]
      assert item_url =~ "X-Goog-Signature="
      assert signed_payload["body"] == text
      assert signed_payload["phone_id"] == 42
    end

    test "never signs text bodies or captions, even when they are a bucket URL", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)

      gupshup_text = %{
        "message" => Jason.encode!(%{"type" => "text", "text" => raw_url, "previewUrl" => true})
      }

      gupshup_image = %{
        "message" => Jason.encode!(%{"type" => "image", "url" => raw_url, "caption" => raw_url})
      }

      maytapi_text = %{"type" => "text", "message" => raw_url}
      maytapi_image = %{"type" => "image", "message" => raw_url, "text" => raw_url}

      assert MediaUrl.sign_all(gupshup_text, organization_id) == gupshup_text
      assert MediaUrl.sign_all(maytapi_text, organization_id) == maytapi_text
      assert MediaUrl.sign_all(%{"body" => raw_url}, organization_id) == %{"body" => raw_url}

      signed_image = gupshup_image |> MediaUrl.sign_all(organization_id) |> Map.get("message")
      signed_image = Jason.decode!(signed_image)
      assert signed_image["url"] =~ "X-Goog-Signature="
      assert signed_image["caption"] == raw_url

      signed_maytapi_image = MediaUrl.sign_all(maytapi_image, organization_id)
      assert signed_maytapi_image["message"] =~ "X-Goog-Signature="
      assert signed_maytapi_image["text"] == raw_url
    end

    test "returns the payload unchanged when the flag is off", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      payload = %{"message" => Jason.encode!(%{"url" => raw_url})}
      assert MediaUrl.sign_all(payload, organization_id) == payload
    end
  end

  describe "unsign/2" do
    test "turns a signed URL for the organization's bucket back into the stored form", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)
      signed_url = MediaUrl.sign(raw_url, organization_id)

      assert MediaUrl.unsign(signed_url, organization_id) == raw_url
      assert MediaUrl.unsign(raw_url, organization_id) == raw_url
    end

    test "restores sub-delimiters the signer escapes, so the stored form matches", %{
      organization_id: organization_id,
      bucket: bucket
    } do
      enable(organization_id)
      stored_url = "https://storage.googleapis.com/#{bucket}/uploads/a+b(1)%20c.png"
      signed_url = MediaUrl.sign(stored_url, organization_id)

      assert signed_url =~ "a%2Bb%281%29%20c.png?"
      assert MediaUrl.unsign(signed_url, organization_id) == stored_url
    end

    test "keeps escaped %, # and ? in object names, so the round trip names the same object", %{
      organization_id: organization_id,
      bucket: bucket
    } do
      enable(organization_id)

      for object <- ["uploads/a%23b.png", "uploads/a%2520b.png", "uploads/a%3Fb.png"] do
        stored_url = "https://storage.googleapis.com/#{bucket}/#{object}"
        signed_url = MediaUrl.sign(stored_url, organization_id)

        assert signed_url =~ "X-Goog-Signature="
        assert MediaUrl.unsign(signed_url, organization_id) == stored_url
      end
    end

    test "leaves another bucket's signed URL and ordinary query strings alone", %{
      organization_id: organization_id
    } do
      other = "https://storage.googleapis.com/other/a.png?X-Goog-Signature=abc"
      plain = "https://example.com/a.png?size=1"

      assert MediaUrl.unsign(other, organization_id) == other
      assert MediaUrl.unsign(plain, organization_id) == plain
      assert MediaUrl.unsign(nil, organization_id) == nil
    end

    test "returns the URL unchanged without an organization", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)
      signed_url = MediaUrl.sign(raw_url, organization_id)

      assert MediaUrl.unsign(signed_url, nil) == signed_url
    end
  end

  describe "unsign_all/2" do
    test "strips signatures from the organization's bucket URLs inside nested content", %{
      organization_id: organization_id,
      raw_url: raw_url
    } do
      enable(organization_id)
      signed_url = MediaUrl.sign(raw_url, organization_id)
      other = "https://storage.googleapis.com/other/a.png?X-Goog-Signature=abc"

      content = %{
        "content" => %{"type" => "image", "url" => signed_url, "text" => "hello"},
        "options" => [%{"title" => "Yes"}, signed_url, other],
        "count" => 2
      }

      assert MediaUrl.unsign_all(content, organization_id) == %{
               "content" => %{"type" => "image", "url" => raw_url, "text" => "hello"},
               "options" => [%{"title" => "Yes"}, raw_url, other],
               "count" => 2
             }
    end
  end
end
