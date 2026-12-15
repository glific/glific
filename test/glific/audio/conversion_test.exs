defmodule Glific.Audio.ConversionTest do
  use Glific.DataCase

  import Mock

  alias Glific.Audio.Conversion

  @ebml_magic <<0x1A, 0x45, 0xDF, 0xA3>>
  @ogg_page_header "OggS" <> <<0, 0x02>> <> :binary.copy(<<0>>, 20)

  @webm_opus @ebml_magic <> "tracks A_OPUS audio"
  @webm_vorbis @ebml_magic <> "tracks A_VORBIS audio"
  @webm_video @ebml_magic <> "tracks V_VP9 A_OPUS video"
  @ogg_opus @ogg_page_header <> <<1, 19>> <> "OpusHead audio"
  @ogg_vorbis @ogg_page_header <> <<1, 30, 1>> <> "vorbis audio"
  @mp4_aac <<0, 0, 0, 32>> <> "ftypiso5 hdlr" <> <<0::64>> <> "soun audio"
  @mp4_video <<0, 0, 0, 32>> <> "ftypisom hdlr" <> <<0::64>> <> "vide video"

  # CI has no ffmpeg; stand in for it by writing the Ogg it would produce.
  defp converting_ffmpeg(test_pid) do
    {System, [:passthrough],
     cmd: fn "ffmpeg", args, _opts ->
       send(test_pid, {:ffmpeg, args})
       args |> List.last() |> File.write!("OggS converted")
       {"", 0}
     end}
  end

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

      with_mocks([converting_ffmpeg(test_pid)]) do
        assert {:ok, ogg_file, "ogg"} = write(@recording)
        assert String.ends_with?(ogg_file, ".ogg")
        assert File.read!(ogg_file) == "OggS converted"

        assert_received {:ffmpeg, args}
        assert audio_codec(args) == @expected_codec

        flag_pairs = Enum.chunk_every(args, 2, 1)
        assert ["-map_metadata", "-1"] in flag_pairs
        assert ["-ar", "48000"] in flag_pairs == (@expected_codec == "libopus")
        refute args |> Enum.at(2) |> File.exists?()
      end
    end
  end

  test "stores an Ogg Opus recording unchanged, without ffmpeg" do
    # No System mock: reaching ffmpeg at all would fail this test on a machine without it.
    assert {:ok, ogg_file, "ogg"} = write(@ogg_opus)
    assert File.read!(ogg_file) == @ogg_opus
  end

  test "keeps a video's bytes and extension rather than stripping it to audio" do
    # No System mock: a video must never reach ffmpeg's -vn.
    for {video, extension} <- [{@mp4_video, "mp4"}, {@webm_video, "webm"}] do
      assert {:ok, local_file, ^extension} = write(video, extension)
      assert File.read!(local_file) == video
    end
  end

  test "keeps the given extension for anything that is not a recording" do
    assert {:ok, local_file, "webp"} = write("RIFF webp", "webp")
    assert File.read!(local_file) == "RIFF webp"
  end

  test "returns an error and leaves no temp files when the conversion fails" do
    test_pid = self()

    with_mock System, [:passthrough],
      cmd: fn "ffmpeg", args, _opts ->
        send(test_pid, {:ffmpeg, args})
        {"Invalid data found when processing input", 1}
      end do
      assert {:error, "Could not convert the recording to a supported audio format"} =
               write(@webm_opus)

      assert_received {:ffmpeg, args}
      refute args |> Enum.at(2) |> File.exists?()
      refute args |> List.last() |> File.exists?()
    end
  end

  test "returns an error and leaves no temp files when ffmpeg cannot be started" do
    test_pid = self()

    with_mock System, [:passthrough],
      cmd: fn "ffmpeg", args, _opts ->
        send(test_pid, {:ffmpeg, args})
        raise ErlangError, original: :enoent
      end do
      assert {:error, "Could not convert the recording to a supported audio format"} =
               write(@webm_opus)

      assert_received {:ffmpeg, args}
      refute args |> Enum.at(2) |> File.exists?()
      refute args |> List.last() |> File.exists?()
    end
  end
end
