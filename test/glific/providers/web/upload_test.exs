defmodule Glific.Providers.Web.UploadTest do
  @moduledoc false
  use Glific.DataCase

  alias Glific.{Partners, Providers.Web.Upload}

  # A contact id distinct from any other in these tests; the check only compares it to the path.
  @contact_id 4242

  describe "issued_url?/3 — local media" do
    test "accepts a URL under the organization's own upload directory", %{
      organization_id: organization_id
    } do
      url = "#{GlificWeb.Endpoint.url()}/uploads/#{organization_id}/file.png"
      assert Upload.issued_url?(organization_id, @contact_id, url)
    end

    test "rejects a URL on the same host but under another organisation's directory", %{
      organization_id: organization_id
    } do
      url = "#{GlificWeb.Endpoint.url()}/uploads/#{organization_id + 1}/file.png"
      refute Upload.issued_url?(organization_id, @contact_id, url)
    end

    test "rejects a URL on an entirely different host", %{organization_id: organization_id} do
      refute Upload.issued_url?(organization_id, @contact_id, "https://evil.example.com/x.png")
    end

    test "rejects a non-http(s) scheme, a malformed URL, and a nil url", %{
      organization_id: organization_id
    } do
      refute Upload.issued_url?(
               organization_id,
               @contact_id,
               "ftp://#{GlificWeb.Endpoint.url()}/whatever.png"
             )

      refute Upload.issued_url?(organization_id, @contact_id, "not a url")
      refute Upload.issued_url?(organization_id, @contact_id, nil)
    end
  end

  describe "issued_url?/3 — GCS" do
    setup %{organization_id: organization_id} do
      bucket = "org-#{organization_id}-bucket"

      {:ok, _credential} =
        Partners.create_credential(%{
          shortcode: "google_cloud_storage",
          secrets: %{
            "bucket" => bucket,
            "service_account" =>
              Jason.encode!(%{
                project_id: "DEFAULT PROJECT ID",
                private_key_id: "DEFAULT API KEY",
                client_email: "DEFAULT CLIENT EMAIL",
                private_key: "DEFAULT PRIVATE KEY"
              })
          },
          is_active: true,
          organization_id: organization_id
        })

      %{base: "https://storage.googleapis.com/#{bucket}/"}
    end

    test "accepts an object issued to the contact", %{
      organization_id: organization_id,
      base: base
    } do
      url = base <> Upload.object_name(@contact_id, "png")
      assert Upload.issued_url?(organization_id, @contact_id, url)
    end

    test "rejects an object issued to another contact", %{
      organization_id: organization_id,
      base: base
    } do
      url = base <> Upload.object_name(@contact_id + 1, "png")
      refute Upload.issued_url?(organization_id, @contact_id, url)
    end

    test "rejects other objects in the organization's own bucket", %{
      organization_id: organization_id,
      base: base
    } do
      uuid = Ecto.UUID.generate()

      for object <- [
            # Web uploads issued before the contact folder existed.
            "uploads/#{uuid}.png",
            # Inbound WhatsApp media and staff uploads.
            "uploads/20261227120000_C1_F2_M3.jpg",
            "uploads/outbound/2026-52/staff/#{uuid}.png",
            # Not the issued name, inside the contact's own folder.
            "uploads/webchat/#{@contact_id}/photo.png",
            "uploads/webchat/#{@contact_id}/#{uuid}.png/extra",
            # Walking out of the contact's folder, plain and percent-encoded.
            "uploads/webchat/#{@contact_id}/../#{@contact_id + 1}/#{uuid}.png",
            "uploads/webchat/#{@contact_id}/%2e%2e/#{@contact_id + 1}/#{uuid}.png"
          ] do
        refute Upload.issued_url?(organization_id, @contact_id, base <> object), object
      end
    end

    test "rejects the contact's object path under another organisation's bucket", %{
      organization_id: organization_id
    } do
      # Every org's media shares one host, so the bucket segment is the only discriminator.
      url =
        "https://storage.googleapis.com/some-other-orgs-bucket/" <>
          Upload.object_name(@contact_id, "png")

      refute Upload.issued_url?(organization_id, @contact_id, url)
    end
  end

  describe "object_name/2" do
    test "puts a fresh UUID file in the contact's own folder" do
      name = Upload.object_name(@contact_id, "png")
      assert ["uploads", "webchat", "4242", file] = String.split(name, "/")
      assert [uuid, "png"] = String.split(file, ".")
      assert {:ok, _uuid} = Ecto.UUID.cast(uuid)
      refute Upload.object_name(@contact_id, "png") == name
    end
  end

  describe "extension_for/1" do
    test "derives an extension from a valid content type" do
      assert Upload.extension_for("image/png") == {:ok, "png"}
    end

    test "ignores parameters after the ; and case", %{} do
      assert Upload.extension_for("Image/PNG; charset=binary") == {:ok, "png"}
    end

    test "rejects an unrecognised or missing content type" do
      assert {:error, _reason} = Upload.extension_for("image/not-a-real-subtype")
      assert {:error, _reason} = Upload.extension_for(nil)
    end
  end

  describe "gcs_object/2" do
    setup %{organization_id: organization_id} do
      {:ok, _credential} =
        Partners.create_credential(%{
          shortcode: "google_cloud_storage",
          secrets: %{
            "bucket" => "org-#{organization_id}-bucket",
            "service_account" =>
              Jason.encode!(%{
                client_email: "DEFAULT CLIENT EMAIL",
                private_key: "DEFAULT PRIVATE KEY"
              })
          },
          is_active: true,
          organization_id: organization_id
        })

      :ok
    end

    test "extracts the bucket and object name from a GCS url", %{organization_id: organization_id} do
      url = "https://storage.googleapis.com/org-#{organization_id}-bucket/some-object.png"

      assert Upload.gcs_object(organization_id, url) ==
               {:ok, "org-#{organization_id}-bucket", "some-object.png"}
    end

    test "rejects a GCS url under another organisation's bucket", %{
      organization_id: organization_id
    } do
      url = "https://storage.googleapis.com/some-other-orgs-bucket/some-object.png"
      assert Upload.gcs_object(organization_id, url) == :error
    end

    test "rejects a non-GCS url", %{organization_id: organization_id} do
      url = "#{GlificWeb.Endpoint.url()}/uploads/#{organization_id}/test.png"
      assert Upload.gcs_object(organization_id, url) == :error
    end
  end
end
