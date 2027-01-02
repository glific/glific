defmodule Glific.GcsWorkerTest do
  @moduledoc """
  Tests for the GCS media sync worker: queuing inbound media within the 7-day
  provider TTL, the incremental vs unsynced sweep phases, and marking permanently
  failed media so it is excluded from future sweeps.
  """
  use GlificWeb.ConnCase
  use Oban.Pro.Testing, repo: Glific.Repo
  import Mock
  require Logger
  import Ecto.Query

  alias Glific.{
    Fixtures,
    GCS,
    GCS.GcsWorker,
    Jobs,
    Mails.MailLog,
    Messages.MessageMedia,
    Partners,
    Repo,
    Seeds.SeedsDev
  }

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)

    valid_attrs = %{
      shortcode: "google_cloud_storage",
      secrets: %{
        "bucket" => "mock-bucket-name",
        "service_account" =>
          Jason.encode!(%{
            project_id: "DEFAULT PROJECT ID",
            private_key_id: "DEFAULT API KEY",
            client_email: "DEFAULT CLIENT EMAIL",
            private_key: "DEFAULT PRIVATE KEY"
          })
      },
      is_active: true,
      organization_id: 1
    }

    {:ok, _credential} = Partners.create_credential(valid_attrs)
    :ok
  end

  test "upload_media/3", attrs do
    Application.put_env(:waffle, :token_fetcher, Glific.GCS)

    body = %{
      error: "invalid_grant",
      error_description: "Invalid grant: account not found"
    }

    body = Jason.encode!(body)

    err_response = """
    unexpected status 400 from Google

    #{body}
    """

    with_mock(
      Goth.Token,
      [],
      fetch: fn _url ->
        {:error, RuntimeError.exception(err_response)}
      end
    ) do
      Glific.Caches.remove(attrs.organization_id, [{:provider_token, "google_cloud_storage"}])

      assert nil ==
               Partners.get_goth_token(attrs.organization_id, "google_cloud_storage")
    end
  end

  test "upload_media/3 returns an error tuple (no crash) when the GCS upload raises", attrs do
    with_mock(
      Waffle.Storage.Google.CloudStorage,
      [],
      put: fn _, _, _ -> raise "GCS connection failed" end
    ) do
      assert {:error, reason} =
               GcsWorker.upload_media(
                 "/tmp/nonexistent.mp3",
                 "remote.mp3",
                 attrs.organization_id
               )

      assert reason =~ "GCSWORKER: upload failed"
    end
  end

  test "upload_media/3 returns an encoded public URL when the object name has a space", attrs do
    with_mock(
      Waffle.Storage.Google.CloudStorage,
      [],
      put: fn _, _, _ ->
        {:ok,
         %{
           id: "mock-bucket/outbound/2026-48/SAAS Admin/abc.mp4/1764000000",
           generation: "1764000000",
           selfLink:
             "https://www.googleapis.com/storage/v1/b/mock-bucket/o/outbound%2F2026-48%2FSAAS%20Admin%2Fabc.mp4"
         }}
      end
    ) do
      local = Path.join(System.tmp_dir!(), "abc.mp4")
      File.write!(local, "video")

      assert {:ok, %{url: url}} =
               GcsWorker.upload_media(
                 local,
                 "outbound/2026-48/SAAS Admin/abc.mp4",
                 attrs.organization_id
               )

      assert url ==
               "https://storage.googleapis.com/mock-bucket/outbound/2026-48/SAAS%20Admin/abc.mp4"
    end
  end

  test "download_file_to_temp/3 keeps the URL's query string out of the log", attrs do
    Req.Test.stub(Glific.PublicHttp, &Plug.Conn.send_resp(&1, 200, "fake-media-bytes"))
    path = Path.join(System.tmp_dir!(), "gcs-download-#{System.unique_integer([:positive])}.png")
    url = "https://storage.googleapis.com/mock-bucket/a.png?X-Goog-Signature=secret"
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        assert {:ok, ^path} = GcsWorker.download_file_to_temp(url, path, attrs.organization_id)
      end)

    File.rm(path)
    assert log =~ "url: https://storage.googleapis.com/mock-bucket/a.png"
    refute log =~ "X-Goog-Signature"
  end

  test "perform_periodic/2, queuing only media_ids not older than 7 days", attrs do
    Req.Test.stub(Glific.PublicHttp, &Plug.Conn.send_resp(&1, 200, "fake-media-bytes"))

    with_mocks([
      {Goth.Token, [],
       [
         fetch: fn _url ->
           {:ok, %{token: "mock_access_token", expires: System.system_time(:second) + 120}}
         end
       ]},
      {Waffle.Storage.Google.CloudStorage, [],
       [
         put: fn _, _, _ ->
           {:ok,
            %{
              id: "mock-bucket/1/remote.png",
              generation: "1",
              selfLink: "https://www.googleapis.com/storage/v1/b/mock-bucket/o/remote.png"
            }}
         end
       ]}
    ]) do
      GCS.insert_gcs_jobs(attrs.organization_id)

      media =
        Fixtures.message_media_fixture(%{
          organization_id: attrs.organization_id
        })
        |> Ecto.Changeset.change(%{
          inserted_at: DateTime.add(DateTime.utc_now(), -2, :day) |> DateTime.truncate(:second),
          updated_at: DateTime.add(DateTime.utc_now(), -2, :day) |> DateTime.truncate(:second)
        })
        |> Repo.update!()

      assert :ok = GcsWorker.perform_periodic(attrs.organization_id, %{phase: "incremental"})
      assert_enqueued(worker: GcsWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :gcs)

      assert %MessageMedia{gcs_url: gcs_url} = Repo.get!(MessageMedia, media.id)
      assert gcs_url =~ "storage.googleapis.com"
    end
  end

  test "perform_periodic/2, queuing only media_ids not older than a month, unsynced", attrs do
    with_mock(
      Goth.Token,
      [],
      fetch: fn _url ->
        {:ok, %{token: "mock_access_token", expires: System.system_time(:second) + 120}}
      end
    ) do
      GCS.insert_gcs_jobs(attrs.organization_id)

      _m1 =
        Fixtures.message_media_fixture(%{
          organization_id: attrs.organization_id
        })
        |> Ecto.Changeset.change(%{
          inserted_at: DateTime.add(DateTime.utc_now(), -31, :day) |> DateTime.truncate(:second),
          updated_at: DateTime.add(DateTime.utc_now(), -31, :day) |> DateTime.truncate(:second)
        })
        |> Repo.update()

      _m2 =
        Fixtures.message_media_fixture(%{
          organization_id: attrs.organization_id
        })
        |> Ecto.Changeset.change(%{
          inserted_at: DateTime.add(DateTime.utc_now(), -2, :day) |> DateTime.truncate(:second),
          updated_at: DateTime.add(DateTime.utc_now(), -2, :day) |> DateTime.truncate(:second)
        })
        |> Repo.update()

      assert :ok = GcsWorker.perform_periodic(attrs.organization_id, %{phase: "unsynced"})
      # Because the jobs media_id should be less than the incremental media_id (which is also 0)
      refute_enqueued(worker: GcsWorker, prefix: "global")
    end
  end

  test "perform_periodic/2, sweeping from start on every night for unsynced media_ids", attrs do
    with_mock(
      Goth.Token,
      [],
      fetch: fn _url ->
        {:ok, %{token: "mock_access_token", expires: System.system_time(:second) + 120}}
      end
    ) do
      GCS.insert_gcs_jobs(attrs.organization_id)

      _m1 =
        Fixtures.message_media_fixture(%{
          organization_id: attrs.organization_id
        })
        |> Ecto.Changeset.change(%{
          inserted_at: DateTime.add(DateTime.utc_now(), -31, :day) |> DateTime.truncate(:second),
          updated_at: DateTime.add(DateTime.utc_now(), -31, :day) |> DateTime.truncate(:second)
        })
        |> Repo.update()

      media_ids =
        for _i <- 0..5 do
          Fixtures.message_media_fixture(%{
            organization_id: attrs.organization_id
          })
        end

      assert :ok = GcsWorker.perform_periodic(attrs.organization_id, %{phase: "incremental"})
      assert_enqueued(worker: GcsWorker, prefix: "global")
      # Because the file count  limit is 5 by default
      assert %{success: 0, failure: 5, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :gcs)

      assert :ok = GcsWorker.perform_periodic(attrs.organization_id, %{phase: "unsynced"})

      # The overlapping sweep must reuse jobs that are waiting for retry.
      assert %{success: 0, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :gcs)

      assert :ok = GcsWorker.perform_periodic(attrs.organization_id, %{phase: "unsynced"})

      # When we run unsynced again after few mins, we see that no more jobs are
      # enqueued, this is due to the media_id pointer is ahead and we don't look
      # backwards. This is intended as once the nightly job starts then its incremental
      assert %{success: 0, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :gcs)

      assert %{discard: 5} = Oban.drain_queue(queue: :gcs, with_scheduled: true)

      unsynced_gcs_job = Jobs.get_gcs_job(attrs.organization_id, "unsynced")

      Ecto.Changeset.change(unsynced_gcs_job, %{
        updated_at: DateTime.add(DateTime.utc_now(), -1, :day) |> DateTime.truncate(:second)
      })
      |> Repo.update()

      # Above we have changed the updated_at of unsynced job's update to a day ago to simulate
      # the start of a nigthly sync job. We sweep from the start (>= last 1 month) to
      # find any pending unsynced jobs.
      assert :ok = GcsWorker.perform_periodic(attrs.organization_id, %{phase: "unsynced"})

      assert %{success: 0, failure: 4, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :gcs)

      # A sync failure records its reason on the message_media row via gcs_error.
      [media | _] = media_ids
      assert {1, _} = GcsWorker.add_message_media_error(%{"id" => media.id}, "GCSWORKER failed")

      assert %Glific.Messages.MessageMedia{gcs_error: "GCSWORKER failed"} =
               Repo.get(Glific.Messages.MessageMedia, media.id)

      assert :ok = GCS.send_internal_media_sync_report()

      assert %MailLog{content: content} =
               MailLog
               |> where([ml], ml.category == "media_sync_report")
               |> Repo.one()

      # We ignore CCing support for this
      refute Enum.any?(content["cc"], &(&1["email"] == "support@glific.org"))
    end
  end

  test "base_query/1 skips only media permanently failed with the invalid-media marker",
       attrs do
    org_id = attrs.organization_id

    # No error — healthy, not-yet-synced media (gcs_error is NULL).
    healthy = Fixtures.message_media_fixture(%{organization_id: org_id})

    # A transient failure reason recorded for visibility — must stay eligible for retry.
    transient =
      Fixtures.message_media_fixture(%{organization_id: org_id})
      |> Ecto.Changeset.change(%{
        gcs_error: "GCSWORKER: GCS Upload failed for org_id: #{org_id}, media_id: 0"
      })
      |> Repo.update!()

    # A permanent failure carrying the invalid-media marker — must be skipped for good.
    permanent =
      Fixtures.message_media_fixture(%{organization_id: org_id})
      |> Ecto.Changeset.change(%{
        gcs_error: "GCSWORKER: #{GCS.invalid_media_error()} for org_id: #{org_id}, media_id: 0"
      })
      |> Repo.update!()

    eligible_ids =
      GCS.base_query(org_id)
      |> select([m], m.id)
      |> Repo.all()

    # NULL gcs_error (via coalesce) and transient errors remain eligible; only the
    # invalid-media marker is excluded by the `not ilike(coalesce(...))` filter.
    assert healthy.id in eligible_ids
    assert transient.id in eligible_ids
    refute permanent.id in eligible_ids
  end

  test "a temporary provider 404 leaves media eligible and the retry uploads it", attrs do
    media =
      Fixtures.message_media_fixture(%{
        organization_id: attrs.organization_id,
        url: "https://cdn.example.com/media.png"
      })

    Req.Test.expect(Glific.PublicHttp, &Plug.Conn.send_resp(&1, 404, "Invalid Media Id"))
    Req.Test.expect(Glific.PublicHttp, &Plug.Conn.send_resp(&1, 200, "fake-media-bytes"))

    GcsWorker.queue_urls(attrs.organization_id, media.id, media.id, "incremental")

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        assert %{snoozed: 1, discard: 0} = Oban.drain_queue(queue: :gcs)
      end)

    assert log =~ "media download returned status 404"
    assert %MessageMedia{gcs_error: nil, gcs_url: nil} = Repo.get!(MessageMedia, media.id)

    GcsWorker.queue_urls(attrs.organization_id, media.id, media.id, "unsynced")
    assert [_job] = all_enqueued(worker: GcsWorker, prefix: "global")

    with_mock(
      Waffle.Storage.Google.CloudStorage,
      [],
      put: fn _, _, _ ->
        {:ok, %{id: "mock-bucket/media.png", generation: "1"}}
      end
    ) do
      assert %{success: 1} = Oban.drain_queue(queue: :gcs, with_scheduled: true)
    end

    assert %MessageMedia{
             gcs_error: nil,
             gcs_url: "https://storage.googleapis.com/mock-bucket/media.png"
           } =
             Repo.get!(MessageMedia, media.id)
  end

  test "persistent provider errors are marked permanent only after three retries", attrs do
    org_id = attrs.organization_id

    media =
      Fixtures.message_media_fixture(%{
        organization_id: org_id,
        url: "https://cdn.example.com/media.png"
      })

    Req.Test.expect(Glific.PublicHttp, 4, &Plug.Conn.send_resp(&1, 410, "Invalid Media Id"))

    GcsWorker.queue_urls(org_id, media.id, media.id, "incremental")

    for seconds <- [120, 300, 900] do
      before = DateTime.utc_now()
      assert %{snoozed: 1, discard: 0} = Oban.drain_queue(queue: :gcs, with_scheduled: true)
      assert [job] = all_enqueued(worker: GcsWorker, prefix: "global")
      assert DateTime.diff(job.scheduled_at, before, :second) in seconds..(seconds + 5)
      assert %MessageMedia{gcs_error: nil} = Repo.get!(MessageMedia, media.id)
    end

    assert %{snoozed: 0, discard: 1} = Oban.drain_queue(queue: :gcs, with_scheduled: true)
    assert %MessageMedia{gcs_error: error} = Repo.get!(MessageMedia, media.id)
    assert error =~ GCS.invalid_media_error()
    assert error =~ "status 410"

    refute GCS.base_query(org_id)
           |> where([m], m.id == ^media.id)
           |> Repo.exists?()
  end

  test "queue_urls/4 takes type and contact from messages or wa_messages, whichever links the media",
       attrs do
    organization_id = attrs.organization_id

    message_media = Fixtures.message_media_fixture(%{organization_id: organization_id})

    message =
      Fixtures.message_fixture(%{
        organization_id: organization_id,
        type: :audio,
        media_id: message_media.id
      })

    wa_media = Fixtures.message_media_fixture(%{organization_id: organization_id})

    wa_message =
      Fixtures.wa_message_fixture(%{
        organization_id: organization_id,
        type: :video,
        media_id: wa_media.id
      })

    GcsWorker.queue_urls(organization_id, message_media.id, wa_media.id, "incremental")

    jobs =
      all_enqueued(worker: GcsWorker, prefix: "global")
      |> Map.new(fn job -> {job.args["media"]["id"], job.args["media"]} end)

    assert %{"type" => "audio", "contact_id" => contact_id} = jobs[message_media.id]
    assert contact_id == message.contact_id

    assert %{"type" => "video", "contact_id" => wa_contact_id, "flow_id" => 0} =
             jobs[wa_media.id]

    assert wa_contact_id == wa_message.contact_id
  end

  test "download_file_to_temp/3 follows a provider redirect to the media file" do
    path = Path.join(System.tmp_dir!(), "gcs_redirect_test.mp4")

    Req.Test.stub(Glific.PublicHttp, fn
      %{request_path: "/api_media/abc"} = conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://cdn.example.com/content/hash")
        |> Plug.Conn.send_resp(302, "Found. Redirecting to https://cdn.example.com/content/hash")

      %{request_path: "/content/hash"} = conn ->
        Plug.Conn.send_resp(conn, 200, "fake-video-bytes")
    end)

    assert {:ok, ^path} =
             GcsWorker.download_file_to_temp("https://cdn.example.com/api_media/abc", path, 1)

    assert File.read!(path) == "fake-video-bytes"
    File.rm(path)
  end

  test "download_file_to_temp/3 treats an internal media URL as invalid media" do
    path = Path.join(System.tmp_dir!(), "gcs_blocked_test.mp4")
    Req.Test.stub(Glific.PublicHttp, fn _conn -> flunk("an internal URL was fetched") end)

    for url <- ["http://169.254.169.254/latest/meta-data/", "http://internal.example/media.mp4"] do
      assert {:error, :invalid_media_id} == GcsWorker.download_file_to_temp(url, path, 1)
    end

    refute File.exists?(path)
  end

  test "download_file_to_temp/3 refuses a redirect to an internal address" do
    path = Path.join(System.tmp_dir!(), "gcs_redirect_blocked_test.mp4")

    Req.Test.stub(Glific.PublicHttp, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "http://127.0.0.1/admin")
      |> Plug.Conn.send_resp(302, "")
    end)

    assert {:error, :invalid_media_id} ==
             GcsWorker.download_file_to_temp("https://cdn.example.com/api_media/abc", path, 1)
  end

  test "download_file_to_temp/3 retries a media URL whose host did not resolve" do
    path = Path.join(System.tmp_dir!(), "gcs_unresolved_test.mp4")

    assert {:error, {:error, %ReqSSRF.BlockedError{reason: :unresolvable_host}}} =
             GcsWorker.download_file_to_temp("http://missing.example/media.mp4", path, 1)
  end

  test "download_file_to_temp/3 retries a transient provider status" do
    path = Path.join(System.tmp_dir!(), "gcs_transient_test.mp4")
    Req.Test.stub(Glific.PublicHttp, &Plug.Conn.send_resp(&1, 503, ""))

    assert {:error, "media download returned status 503"} ==
             GcsWorker.download_file_to_temp("https://cdn.example.com/media.mp4", path, 1)
  end

  describe "outbound_media_path/3" do
    test "puts the user's name in snake case, then the uuid and extension" do
      user = %Glific.Users.User{id: 7, name: "SAAS Admin"}
      {year, week} = Timex.iso_week(Timex.now())

      assert GcsWorker.outbound_media_path(user, "mp4", "abc") ==
               "outbound/#{year}-#{week}/saas_admin/abc.mp4"
    end

    test "drops characters that would break the URL and keeps non-Latin letters" do
      assert GcsWorker.outbound_media_path(
               %Glific.Users.User{id: 7, name: "Ankit/K #1?%"},
               "png",
               "abc"
             )
             |> String.ends_with?("/ankit_k_1/abc.png")

      assert GcsWorker.outbound_media_path(
               %Glific.Users.User{id: 7, name: "अंकित शर्मा"},
               "png",
               "abc"
             )
             |> String.ends_with?("/अंकित_शर्मा/abc.png")
    end

    test "falls back to the user id when nothing of the name is left" do
      assert GcsWorker.outbound_media_path(%Glific.Users.User{id: 7, name: "?? !!"}, "png", "abc")
             |> String.ends_with?("/user_7/abc.png")
    end
  end
end
