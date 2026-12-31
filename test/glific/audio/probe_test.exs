defmodule Glific.Audio.ProbeTest do
  use Glific.DataCase

  import Mock

  alias Glific.Audio.Probe

  # Real ffprobe output for an Ogg Opus recording.
  @ogg_opus_output """
  {
      "programs": [],
      "stream_groups": [],
      "streams": [{"codec_name": "opus", "codec_type": "audio"}],
      "format": {"format_name": "ogg"}
  }
  """

  defp probe_with(output, status) do
    test_pid = self()

    with_mock System, [:passthrough],
      cmd: fn "ffprobe", args, _opts ->
        send(test_pid, {:ffprobe, args})
        {output, status}
      end do
      Probe.binary("media")
    end
  end

  defp probe(container, streams) do
    %{
      container: container,
      streams: Enum.map(streams, fn {type, codec} -> %{type: type, codec: codec} end)
    }
  end

  describe "file/1 and binary/1" do
    test "reads the container and streams from ffprobe's JSON" do
      assert {:ok, %{container: :ogg, streams: [%{type: "audio", codec: "opus"}]}} =
               probe_with(@ogg_opus_output, 0)

      assert_received {:ffprobe, args}
      assert "format=format_name:stream=codec_type,codec_name" in args
      assert ["-protocol_whitelist", "file"] in Enum.chunk_every(args, 2, 1)
    end

    test "names WebM, MP4 and other containers from ffprobe's format names" do
      for {format_name, container} <- [
            {"matroska,webm", :webm},
            {"mov,mp4,m4a,3gp,3g2,mj2", :mp4},
            {"mp3", :other}
          ] do
        output = Jason.encode!(%{"format" => %{"format_name" => format_name}})
        assert {:ok, %{container: ^container, streams: []}} = probe_with(output, 0)
      end
    end

    test "is unrecognised when ffprobe cannot read the file or its output" do
      assert {:error, :unrecognised} = probe_with("{}", 1)
      assert {:error, :unrecognised} = probe_with("not json", 0)
    end

    test "reports ffprobe missing rather than raising" do
      with_mock System, [:passthrough],
        cmd: fn "ffprobe", _args, _opts -> raise ErlangError, original: :enoent end do
        assert {:error, :not_started} = Probe.binary("media")
      end
    end

    test "reports a temp file it cannot write rather than raising" do
      with_mock System, [:passthrough], tmp_dir!: fn -> "/nonexistent-probe-dir" end do
        assert {:error, :not_written} = Probe.binary("media")
      end
    end

    test "removes the temp file it probes" do
      probe_with(@ogg_opus_output, 0)

      assert_received {:ffprobe, args}
      refute args |> List.last() |> File.exists?()
    end
  end

  describe "stream checks" do
    test "video?/1 is true only with a video stream" do
      assert Probe.video?(probe(:webm, [{"video", "vp8"}, {"audio", "opus"}]))
      refute Probe.video?(probe(:webm, [{"audio", "opus"}]))
    end

    test "opus?/1 needs audio, all of it Opus" do
      assert Probe.opus?(probe(:webm, [{"audio", "opus"}]))
      refute Probe.opus?(probe(:webm, [{"audio", "opus"}, {"audio", "vorbis"}]))
      refute Probe.opus?(probe(:webm, [{"video", "vp8"}]))
    end

    test "ogg_opus?/1 accepts only audio-only Ogg with Opus" do
      assert Probe.ogg_opus?(probe(:ogg, [{"audio", "opus"}]))
      refute Probe.ogg_opus?(probe(:ogg, [{"audio", "vorbis"}]))
      refute Probe.ogg_opus?(probe(:ogg, [{"video", "theora"}, {"audio", "opus"}]))
      refute Probe.ogg_opus?(probe(:webm, [{"audio", "opus"}]))
    end
  end
end
