defmodule GlificWeb.API.V1.WebChannelMediaControllerTest do
  @moduledoc false

  # Not async: flips the global `web_channel_enabled` FunWithFlags flag, same constraint as
  # `web_channel_auth_controller_test.exs`.
  use GlificWeb.ConnCase

  import Mock

  alias Glific.{
    Contacts,
    Fixtures,
    GcsFixtures,
    WebChannelFixtures,
    WebChannelFlagHelpers,
    WebChannelLoginHelpers
  }

  setup do
    WebChannelFlagHelpers.reset_web_channel_flag(1)
    %{contact: WebChannelFixtures.web_contact_fixture()}
  end

  @spec with_web_channel_enabled((-> any())) :: any()
  defp with_web_channel_enabled(fun), do: WebChannelFlagHelpers.with_web_channel_enabled(1, fun)

  @spec configure_gcs(non_neg_integer()) :: :ok
  defp configure_gcs(organization_id) do
    {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()

    GcsFixtures.create_gcs_credential(
      organization_id,
      "org-#{organization_id}-bucket",
      "org-#{organization_id}@example.iam.gserviceaccount.com",
      private_key_pem
    )
  end

  describe "upload_url/2" do
    test "rejects a request with no Authorization header, producing no signature", %{
      conn: conn,
      contact: contact
    } do
      with_web_channel_enabled(fn ->
        configure_gcs(contact.organization_id)

        conn =
          post(conn, Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => 1024
          })

        assert json = json_response(conn, 401)
        refute get_in(json, ["data"])
      end)
    end

    test "rejects a garbage bearer token", %{conn: conn} do
      with_web_channel_enabled(fn ->
        conn =
          conn
          |> put_req_header("authorization", "Bearer not-a-token")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => 1024
          })

        assert json_response(conn, 401)
      end)
    end

    test "rejects a token signed for another organisation", %{conn: conn, contact: contact} do
      other = Fixtures.organization_fixture(%{shortcode: "otheruploads"})
      WebChannelFlagHelpers.activate_web_channel(other.id)
      other_contact = WebChannelFixtures.web_contact_fixture(%{organization_id: other.id})

      foreign_token = WebChannelFixtures.web_channel_session_token(other_contact)
      Glific.Repo.put_organization_id(contact.organization_id)

      with_web_channel_enabled(fn ->
        conn =
          conn
          |> put_req_header("authorization", "Bearer #{foreign_token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => 1024
          })

        assert json_response(conn, 401)
      end)
    end

    test "accepts an NGO-signed token for an existing username", %{conn: conn} do
      with_web_channel_enabled(fn ->
        configure_gcs(1)
        {:ok, _ngo_contact} = Contacts.maybe_create_contact(%{}, :web, "ravi_12")

        token =
          WebChannelLoginHelpers.sign(
            WebChannelLoginHelpers.claims(),
            WebChannelFlagHelpers.web_channel_secret(1)
          )

        assert json_response(sign_with_token(conn, token), 200)
      end)
    end

    test "refuses an NGO-signed token for a username with no contact, creating none", %{
      conn: conn
    } do
      with_web_channel_enabled(fn ->
        token =
          WebChannelLoginHelpers.sign(
            WebChannelLoginHelpers.claims(%{"sub" => "never_seen"}),
            WebChannelFlagHelpers.web_channel_secret(1)
          )

        assert json_response(sign_with_token(conn, token), 401)
        assert {:error, :not_found} = Contacts.fetch_by_identity(:web, "never_seen")
      end)
    end

    test "refuses every token once the organization has no secret", %{
      conn: conn,
      contact: contact
    } do
      with_web_channel_enabled(fn ->
        token = WebChannelFixtures.web_channel_session_token(contact)
        WebChannelFlagHelpers.remove_web_channel_secret(1)

        assert json_response(sign_with_token(conn, token), 401)
      end)
    end

    test "returns 404 when the feature flag is off", %{conn: conn, contact: contact} do
      token =
        with_web_channel_enabled(fn -> WebChannelFixtures.web_channel_session_token(contact) end)

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
          "type" => "image",
          "content_type" => "image/png",
          "size" => 1024
        })

      assert json_response(conn, 404)
    end

    test "signs an upload URL for a valid request", %{conn: conn, contact: contact} do
      with_web_channel_enabled(fn ->
        configure_gcs(contact.organization_id)
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => 1024
          })

        assert json = json_response(conn, 200)
        upload_url = get_in(json, ["data", "upload_url"])
        url = get_in(json, ["data", "url"])

        assert String.starts_with?(
                 url,
                 "https://storage.googleapis.com/org-#{contact.organization_id}-bucket/"
               )

        # Both halves must name the same object: a `url` that disagrees with `upload_url`
        # points at a file the PUT never created.
        assert String.starts_with?(
                 url,
                 "https://storage.googleapis.com/org-#{contact.organization_id}-bucket/uploads/webchat/#{contact.id}/"
               )

        assert String.starts_with?(upload_url, url <> "?")
        assert String.contains?(upload_url, "X-Goog-Signature=")
        assert get_in(json, ["data", "content_type"]) == "image/png"
        assert get_in(json, ["data", "expires_in"]) == 300
      end)
    end

    defp sign_upload(conn, contact),
      do: sign_with_token(conn, WebChannelFixtures.web_channel_session_token(contact))

    defp sign_with_token(conn, token) do
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
        "type" => "image",
        "content_type" => "image/png",
        "size" => 1024
      })
    end

    # The shared buckets outlive a test, so they are cleared rather than assumed empty.
    defp with_upload_limit(key, count, fun) do
      previous = Application.get_env(:glific, key)
      Application.put_env(:glific, key, scale_ms: 60_000, count: count)
      ExRated.delete_bucket("web_channel_upload:total")
      ExRated.delete_bucket("web_channel_upload_ip:127.0.0.1")

      try do
        fun.()
      after
        Application.put_env(:glific, key, previous)
      end
    end

    test "throttles one contact to its own upload budget", %{conn: conn, contact: contact} do
      with_web_channel_enabled(fn ->
        configure_gcs(contact.organization_id)

        with_upload_limit(:rate_limit_web_channel_upload_contact, 2, fn ->
          assert json_response(sign_upload(conn, contact), 200)
          assert json_response(sign_upload(conn, contact), 200)

          assert %{"error" => %{"code" => "rate_limited"}} =
                   json_response(sign_upload(conn, contact), 429)
        end)
      end)
    end

    # No per-contact or per-address budget bounds storage abuse when many contacts are driven at
    # once, which is what the total is for.
    test "throttles everybody together once the overall budget is spent", %{
      conn: conn,
      contact: contact
    } do
      with_web_channel_enabled(fn ->
        configure_gcs(contact.organization_id)
        other_contact = WebChannelFixtures.web_contact_fixture()

        with_upload_limit(:rate_limit_web_channel_upload_total, 1, fn ->
          assert json_response(sign_upload(conn, contact), 200)
          assert json_response(sign_upload(conn, other_contact), 429)
        end)
      end)
    end

    # Server-derived throughout, so a caller cannot escape the prefix or choose the extension.
    test "derives the object's extension from the content type, ignoring anything the caller implies",
         %{conn: conn, contact: contact} do
      with_web_channel_enabled(fn ->
        configure_gcs(contact.organization_id)
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => 1024
          })

        assert json = json_response(conn, 200)
        url = get_in(json, ["data", "url"])

        assert String.ends_with?(url, ".png")
        refute String.contains?(url, "..")
      end)
    end

    test "refuses a content type it cannot derive an extension from", %{
      conn: conn,
      contact: contact
    } do
      with_web_channel_enabled(fn ->
        configure_gcs(contact.organization_id)
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/not-a-real-subtype",
            "size" => 1024
          })

        assert json = json_response(conn, 422)
        assert get_in(json, ["error", "code"]) == "upload_failed"
      end)
    end

    test "rejects a content type outside the allowlist with a typed 415", %{
      conn: conn,
      contact: contact
    } do
      with_web_channel_enabled(fn ->
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "text/plain",
            "size" => 1024
          })

        assert json = json_response(conn, 415)
        assert get_in(json, ["error", "code"]) == "unsupported_type"
      end)
    end

    test "rejects an oversized declared size with a typed 413", %{conn: conn, contact: contact} do
      with_web_channel_enabled(fn ->
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            # media_size_limit("image") is 5120 KB; one byte over that in bytes.
            "size" => 5_120 * 1024 + 1
          })

        assert json = json_response(conn, 413)
        assert get_in(json, ["error", "code"]) == "file_too_large"
      end)
    end

    test "rejects a non-positive-integer size with a typed 422", %{conn: conn, contact: contact} do
      with_web_channel_enabled(fn ->
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => -1
          })

        assert json = json_response(conn, 422)
        assert get_in(json, ["error", "code"]) == "invalid_size"
      end)
    end

    test "rejects an unsupported message type with a typed 415", %{conn: conn, contact: contact} do
      with_web_channel_enabled(fn ->
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "sticker",
            "content_type" => "image/webp",
            "size" => 1024
          })

        assert json = json_response(conn, 415)
        assert get_in(json, ["error", "code"]) == "unsupported_type"
      end)
    end

    test "returns a typed 503 when no upload destination is configured for the organization", %{
      conn: conn,
      contact: contact
    } do
      with_web_channel_enabled(fn ->
        token = WebChannelFixtures.web_channel_session_token(contact)

        conn =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> post(Routes.api_v1_web_channel_media_path(conn, :upload_url), %{
            "type" => "image",
            "content_type" => "image/png",
            "size" => 1024
          })

        assert json = json_response(conn, 503)
        assert get_in(json, ["error", "code"]) == "storage_unavailable"
      end)
    end

    test "counts an issued upload, and nothing for a refused one", %{
      conn: conn,
      contact: contact
    } do
      with_mock Appsignal, [:passthrough],
        increment_counter: fn _metric, _count, _tags -> :ok end do
        with_web_channel_enabled(fn ->
          conn |> sign_upload(contact) |> json_response(503)
          configure_gcs(contact.organization_id)
          conn |> sign_upload(contact) |> json_response(200)
        end)

        issued =
          for {_pid,
               {Appsignal, :increment_counter,
                [
                  "web_channel_event_count",
                  1,
                  %{event: "media_upload_issued", organization_id: organization_id}
                ]}, _result} <- call_history(Appsignal),
              do: organization_id

        assert issued == [to_string(contact.organization_id)]
      end
    end

    test "records a signed URL as a success and missing storage as a failure in AppSignal", %{
      conn: conn,
      contact: contact
    } do
      with_mock Appsignal, [:passthrough],
        increment_counter: fn _metric, _count, _tags -> :ok end do
        with_web_channel_enabled(fn ->
          conn |> sign_upload(contact) |> json_response(503)
          configure_gcs(contact.organization_id)
          conn |> sign_upload(contact) |> json_response(200)
        end)

        statuses =
          for {_pid,
               {Appsignal, :increment_counter,
                [
                  "provider_action_count",
                  1,
                  %{provider: "web", action: "media_upload_url", status: status}
                ]}, _result} <- call_history(Appsignal),
              do: status

        assert statuses == ["failure", "success"]
      end
    end
  end
end
