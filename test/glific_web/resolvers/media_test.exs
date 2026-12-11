defmodule GlificWeb.Resolvers.MediaTest do
  @moduledoc false

  use GlificWeb.ConnCase

  import Mock

  alias Glific.GCS.GcsWorker
  alias GlificWeb.Resolvers.Media

  @uploaded_url "https://gcs.test/logo.png"

  defp file_of(size_in_kb) do
    path = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}.png")
    File.write!(path, :binary.copy(<<0>>, size_in_kb * 1024))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp upload(args, user) do
    Media.upload(nil, args, %{context: %{current_user: user}})
  end

  defp args(path, extras \\ %{}, organization_id) do
    Map.merge(
      %{media: %{path: path}, extension: "png", organization_id: organization_id},
      extras
    )
  end

  defp mocked_gcs(block) do
    with_mock GcsWorker, [:passthrough],
      upload_media: fn _local, _remote, _org -> {:ok, %{url: @uploaded_url, type: :image}} end do
      block.()
    end
  end

  describe "upload/3 folder" do
    test "files the object under the folder, the org and a uuid", %{
      user: user,
      organization_id: organization_id
    } do
      with_mock GcsWorker, [:passthrough],
        upload_media: fn _local, remote, _org -> {:ok, %{url: remote, type: :image}} end do
        assert {:ok, remote} =
                 file_of(1) |> args(%{folder: "org_logo"}, organization_id) |> upload(user)

        assert String.starts_with?(remote, "org_logo/#{organization_id}/")
        assert String.ends_with?(remote, ".png")

        uuid = remote |> Path.basename(".png")
        assert {:ok, _} = Ecto.UUID.cast(uuid)
      end
    end

    test "two uploads of the same name do not collide", %{
      user: user,
      organization_id: organization_id
    } do
      with_mock GcsWorker, [:passthrough],
        upload_media: fn _local, remote, _org -> {:ok, %{url: remote, type: :image}} end do
        assert {:ok, first} =
                 file_of(1) |> args(%{folder: "org_logo"}, organization_id) |> upload(user)

        assert {:ok, second} =
                 file_of(1) |> args(%{folder: "org_logo"}, organization_id) |> upload(user)

        refute first == second
      end
    end

    test "keeps the attachment path when no folder is asked for", %{
      user: user,
      organization_id: organization_id
    } do
      # The chat composer names no folder, so its objects must land exactly where they did.
      with_mock GcsWorker, [:passthrough],
        upload_media: fn _local, remote, _org -> {:ok, %{url: remote, type: :image}} end do
        assert {:ok, remote} = file_of(1) |> args(organization_id) |> upload(user)
        assert String.starts_with?(remote, "outbound/")
      end
    end

    test "names the attachment folder after the user in snake case, without URL-unsafe characters",
         %{user: user, organization_id: organization_id} do
      {:ok, user} = Glific.Users.update_user(user, %{name: " SAAS Admin #1/?% "})

      with_mock GcsWorker, [:passthrough],
        upload_media: fn _local, remote, _org -> {:ok, %{url: remote, type: :image}} end do
        assert {:ok, remote} = file_of(1) |> args(organization_id) |> upload(user)

        assert [_week, "saas_admin_1", _file] =
                 remote |> String.trim_leading("outbound/") |> Path.split()
      end
    end

    test "refuses a folder that could climb out of its prefix", %{
      user: user,
      organization_id: organization_id
    } do
      # No GCS mock: a rejected folder must never reach the upload.
      for folder <- ["../escape", "org_logo/../..", "/absolute", "Org_Logo", "org logo", ""] do
        assert {:error, message} =
                 file_of(1) |> args(%{folder: folder}, organization_id) |> upload(user)

        assert message =~ "folder may only contain"
      end
    end
  end

  describe "upload/3 size limit" do
    test "rejects a file larger than the caller's limit", %{
      user: user,
      organization_id: organization_id
    } do
      # No GCS mock: reaching the upload at all would fail this test, which is the point —
      # an oversized file must be refused before it is stored.
      assert {:error, message} =
               file_of(300) |> args(%{max_size_kb: 200}, organization_id) |> upload(user)

      assert message =~ "300KB"
      assert message =~ "limit is 200KB"
    end

    test "accepts a file within the limit", %{user: user, organization_id: organization_id} do
      mocked_gcs(fn ->
        assert {:ok, @uploaded_url} =
                 file_of(50) |> args(%{max_size_kb: 200}, organization_id) |> upload(user)
      end)
    end

    test "accepts a file exactly on the limit", %{user: user, organization_id: organization_id} do
      mocked_gcs(fn ->
        assert {:ok, @uploaded_url} =
                 file_of(200) |> args(%{max_size_kb: 200}, organization_id) |> upload(user)
      end)
    end

    test "imposes no limit when the caller does not ask for one", %{
      user: user,
      organization_id: organization_id
    } do
      # The chat composer uploads without a limit, so omitting it must behave exactly as before.
      mocked_gcs(fn ->
        assert {:ok, @uploaded_url} =
                 file_of(5000) |> args(organization_id) |> upload(user)
      end)
    end

    test "rejects a non-positive limit rather than every file", %{
      user: user,
      organization_id: organization_id
    } do
      # :integer is signed, so a negative limit would otherwise make the size comparison true
      # for any file and silently refuse every upload.
      for limit <- [0, -1] do
        assert {:error, "max_size_kb must be greater than zero."} =
                 file_of(1) |> args(%{max_size_kb: limit}, organization_id) |> upload(user)
      end
    end

    test "reports a file it cannot read rather than uploading it", %{
      user: user,
      organization_id: organization_id
    } do
      missing = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}.png")

      assert {:error, message} =
               args(missing, %{max_size_kb: 200}, organization_id) |> upload(user)

      assert message =~ "Could not read the uploaded file"
    end
  end

  describe "upload_blob/3" do
    @webm_header <<0x1A, 0x45, 0xDF, 0xA3>>

    defp upload_blob(blob, extension, user, organization_id) do
      Media.upload_blob(
        nil,
        %{media: Base.encode64(blob), extension: extension, organization_id: organization_id},
        %{context: %{current_user: user}}
      )
    end

    defp recording_gcs(test_pid) do
      {GcsWorker, [:passthrough],
       upload_media: fn local, remote, _org ->
         send(test_pid, {:uploaded, local, File.read!(local)})
         {:ok, %{url: remote, type: :audio}}
       end}
    end

    test "re-wraps a WebM recording into Ogg before uploading it", %{
      user: user,
      organization_id: organization_id
    } do
      test_pid = self()

      # CI has no ffmpeg; stand in for it by writing the Ogg it would produce.
      with_mocks([
        recording_gcs(test_pid),
        {System, [:passthrough],
         cmd: fn "ffmpeg", args, _opts ->
           send(test_pid, {:ffmpeg, args})
           args |> List.last() |> File.write!("OggS converted")
           {"", 0}
         end}
      ]) do
        assert {:ok, remote} = upload_blob(@webm_header <> "opus", "mp3", user, organization_id)
        assert String.ends_with?(remote, ".ogg")

        assert_received {:ffmpeg, args}
        assert ["-c:a", "copy"] in Enum.chunk_every(args, 2, 1)
        webm_file = Enum.at(args, 2)
        refute File.exists?(webm_file)

        assert_received {:uploaded, ogg_file, "OggS converted"}
        assert String.ends_with?(ogg_file, ".ogg")
      end
    end

    test "returns an error and uploads nothing when the re-wrap fails", %{
      user: user,
      organization_id: organization_id
    } do
      test_pid = self()

      # No GCS mock: a failed conversion must never reach the upload.
      with_mock System, [:passthrough],
        cmd: fn "ffmpeg", args, _opts ->
          send(test_pid, {:ffmpeg, args})
          {"Invalid data found when processing input", 1}
        end do
        assert {:error, "Could not convert the recording to a supported audio format"} =
                 upload_blob(@webm_header <> "not opus", "mp3", user, organization_id)

        assert_received {:ffmpeg, args}
        refute args |> Enum.at(2) |> File.exists?()
        refute args |> List.last() |> File.exists?()
      end
    end

    test "uploads an Ogg recording unchanged as .ogg", %{
      user: user,
      organization_id: organization_id
    } do
      with_mocks([recording_gcs(self())]) do
        assert {:ok, remote} = upload_blob("OggS opus", "mp3", user, organization_id)
        assert String.ends_with?(remote, ".ogg")
        assert_received {:uploaded, _local, "OggS opus"}
      end
    end

    test "uploads an MP4 recording unchanged as .m4a", %{
      user: user,
      organization_id: organization_id
    } do
      mp4 = <<0, 0, 0, 28>> <> "ftypM4A aac"

      with_mocks([recording_gcs(self())]) do
        assert {:ok, remote} = upload_blob(mp4, "mp3", user, organization_id)
        assert String.ends_with?(remote, ".m4a")
        assert_received {:uploaded, _local, ^mp4}
      end
    end

    test "keeps the given extension for any other file", %{
      user: user,
      organization_id: organization_id
    } do
      with_mocks([recording_gcs(self())]) do
        assert {:ok, remote} = upload_blob("RIFF webp", "webp", user, organization_id)
        assert String.ends_with?(remote, ".webp")
        assert_received {:uploaded, _local, "RIFF webp"}
      end
    end
  end
end
