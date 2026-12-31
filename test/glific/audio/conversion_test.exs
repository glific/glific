defmodule Glific.Audio.ConversionTest do
  use Glific.DataCase

  import Mock

  alias Glific.Audio.Conversion
  alias Glific.FakeMediaTools

  @webm_opus FakeMediaTools.media("matroska,webm", ["audio:opus"])
  @webm_vorbis FakeMediaTools.media("matroska,webm", ["audio:vorbis"])
  @webm_video FakeMediaTools.media("matroska,webm", ["video:vp9", "audio:opus"])
  @ogg_opus FakeMediaTools.media("ogg", ["audio:opus"])
  @ogg_vorbis FakeMediaTools.media("ogg", ["audio:vorbis"])
  @mp4_aac FakeMediaTools.media("mov,mp4,m4a,3gp,3g2,mj2", ["audio:aac"])
  @mp4_video FakeMediaTools.media("mov,mp4,m4a,3gp,3g2,mj2", ["video:h264", "audio:aac"])
  @mp3 FakeMediaTools.media("mp3", ["audio:mp3"])

  defp audio_codec(args) do
    args |> Enum.drop_while(&(&1 != "-c:a")) |> Enum.at(1)
  end

  defp write(blob, extension \\ "mp3") do
    uuid = Ecto.UUID.generate()
    result = Conversion.write_local_file(blob, extension, uuid)

    with {:ok, local_file, _extension} <- result do
      on_exit(fn -> File.rm(local_file) end)
    end

    result
  end

  for {name, recording, expected_codec} <- [
        {"copies the Opus audio of a WebM recording into Ogg", @webm_opus, "copy"},
        {"re-encodes the non-Opus audio of a WebM recording to Opus", @webm_vorbis, "libopus"},
        {"re-encodes the non-Opus audio of an Ogg recording to Opus", @ogg_vorbis, "libopus"},
        {"re-encodes the AAC audio of an MP4 recording to Opus", @mp4_aac, "libopus"}
      ] do
    @recording recording
    @expected_codec expected_codec

    test name do
      test_pid = self()

      with_mocks([FakeMediaTools.system_mock(test_pid)]) do
        assert {:ok, ogg_file, "ogg"} = write(@recording)
        assert String.ends_with?(ogg_file, ".ogg")
        assert File.read!(ogg_file) == "OggS converted"

        assert_received {:ffmpeg, args}
        assert audio_codec(args) == @expected_codec

        flag_pairs = Enum.chunk_every(args, 2, 1)
        assert ["-map_metadata", "-1"] in flag_pairs
        assert ["-ar", "48000"] in flag_pairs == (@expected_codec == "libopus")
        assert ["-protocol_whitelist", "file"] in flag_pairs

        assert Enum.find_index(args, &(&1 == "-protocol_whitelist")) <
                 Enum.find_index(args, &(&1 == "-i"))

        refute args |> Enum.drop_while(&(&1 != "-i")) |> Enum.at(1) |> File.exists?()
      end
    end
  end

  test "stores an Ogg Opus recording unchanged, without ffmpeg" do
    with_mocks([FakeMediaTools.system_mock(self())]) do
      assert {:ok, ogg_file, "ogg"} = write(@ogg_opus)
      assert File.read!(ogg_file) == @ogg_opus
      refute_received {:ffmpeg, _args}
    end
  end

  test "keeps a video's bytes and extension rather than stripping it to audio" do
    with_mocks([FakeMediaTools.system_mock(self())]) do
      for {video, extension} <- [{@mp4_video, "mp4"}, {@webm_video, "webm"}] do
        assert {:ok, local_file, ^extension} = write(video, extension)
        assert File.read!(local_file) == video
      end

      refute_received {:ffmpeg, _args}
    end
  end

  test "keeps the given extension for audio in other formats and for files ffprobe can't read" do
    with_mocks([FakeMediaTools.system_mock(self())]) do
      for {media, extension} <- [{@mp3, "mp3"}, {"RIFF webp", "webp"}] do
        assert {:ok, local_file, ^extension} = write(media, extension)
        assert File.read!(local_file) == media
      end

      refute_received {:ffmpeg, _args}
    end
  end

  test "stores the file unchanged when ffprobe cannot be started" do
    with_mock System, [:passthrough],
      cmd: fn "ffprobe", _args, _opts -> raise ErlangError, original: :enoent end do
      assert {:ok, local_file, "mp3"} = write(@webm_opus)
      assert File.read!(local_file) == @webm_opus
    end
  end

  test "returns an error and removes the upload when the file cannot be stored" do
    uuid = Ecto.UUID.generate()

    with_mocks([FakeMediaTools.system_mock(self())]) do
      assert {:error, "Could not store the uploaded file"} =
               Conversion.write_local_file(@mp3, "missing/mp3", uuid)
    end

    refute File.exists?("#{System.tmp_dir!()}/#{uuid}.recording")
  end

  for {name, ffmpeg} <- [
        {"returns an error and leaves no temp files when the conversion fails", :fails},
        {"returns an error and leaves no temp files when ffmpeg cannot be started", :missing}
      ] do
    @ffmpeg ffmpeg

    test name do
      with_mocks([FakeMediaTools.system_mock(self(), @ffmpeg)]) do
        assert {:error, "Could not convert the recording to a supported audio format"} =
                 write(@webm_opus)

        assert_received {:ffmpeg, args}
        refute args |> Enum.at(2) |> File.exists?()
        refute args |> List.last() |> File.exists?()
      end
    end
  end
end
