defmodule Glific.AudioConversion do
  @moduledoc """
  Writes an uploaded blob to a local file, converting recorded audio to a format WhatsApp accepts.

  Browsers record WebM (Chrome, Edge), Ogg (Firefox) or MP4 (Safari) whatever type the recorder
  is asked for, and WhatsApp checks the bytes, not the name. An audio-only recording is stored
  as Ogg with Opus audio. Anything else, video included, keeps its bytes and the given extension.
  """

  alias Glific.AudioFormat

  @conversion_error "Could not convert the recording to a supported audio format"

  @doc """
  Writes `blob` to a temp file named after `uuid`, returning its path and stored extension.
  """
  @spec write_local_file(binary(), String.t(), Ecto.UUID.t()) ::
          {:ok, String.t(), String.t()} | {:error, String.t()}
  def write_local_file(blob, extension, uuid) do
    cond do
      !audio_recording?(blob) -> write_local(blob, extension, uuid)
      ogg_opus?(blob) -> write_local(blob, "ogg", uuid)
      true -> convert_to_ogg_opus(blob, uuid)
    end
  end

  @spec audio_recording?(binary()) :: boolean()
  defp audio_recording?(blob),
    do: AudioFormat.container(blob) != :unknown and !AudioFormat.video?(blob)

  @spec ogg_opus?(binary()) :: boolean()
  defp ogg_opus?(blob), do: AudioFormat.container(blob) == :ogg and AudioFormat.opus?(blob)

  @spec write_local(binary(), String.t(), Ecto.UUID.t()) :: {:ok, String.t(), String.t()}
  defp write_local(blob, extension, uuid) do
    local_file = local_name(extension, uuid)
    File.write!(local_file, blob)
    {:ok, local_file, extension}
  end

  # WhatsApp accepts Ogg only with Opus. Opus audio is copied into Ogg rather than re-encoded,
  # so a browser recording loses nothing; any other codec is re-encoded to Opus. Safari's AAC
  # comes in a fragmented MP4, which Meta's media check rejects, so it is re-encoded too. Source
  # metadata is dropped: Safari's MP4 brands and handler name would otherwise fill the Ogg tags.
  @spec convert_to_ogg_opus(binary(), Ecto.UUID.t()) ::
          {:ok, String.t(), String.t()} | {:error, String.t()}
  defp convert_to_ogg_opus(blob, uuid) do
    {:ok, source_file, _extension} = write_local(blob, "recording", uuid)
    ogg_file = local_name("ogg", uuid)

    ffmpeg_args =
      ["-y", "-i", source_file, "-vn", "-map_metadata", "-1"] ++
        audio_args(AudioFormat.opus?(blob)) ++ ["-f", "ogg", ogg_file]

    case run_ffmpeg(ffmpeg_args, source_file) do
      {_output, 0} ->
        {:ok, ogg_file, "ogg"}

      {output, status} ->
        File.rm(ogg_file)

        Glific.log_error(
          "Recording conversion to Ogg Opus failed with status #{status}: #{String.slice(output, -500, 500)}"
        )

        {:error, @conversion_error}
    end
  end

  # System.cmd/3 raises, rather than returning a status, when ffmpeg cannot be started.
  @spec run_ffmpeg([String.t()], String.t()) :: {String.t(), non_neg_integer() | :not_started}
  defp run_ffmpeg(ffmpeg_args, source_file) do
    System.cmd("ffmpeg", ffmpeg_args, stderr_to_stdout: true)
  rescue
    error -> {Exception.message(error), :not_started}
  after
    File.rm(source_file)
  end

  # Re-encoding resamples to 48 kHz: a 24 kHz source would otherwise come out as narrower-band
  # Opus than any recording Meta has accepted.
  @spec audio_args(boolean()) :: [String.t()]
  defp audio_args(true), do: ["-c:a", "copy"]
  defp audio_args(false), do: ["-c:a", "libopus", "-ar", "48000"]

  @spec local_name(String.t(), Ecto.UUID.t()) :: String.t()
  defp local_name(extension, uuid), do: "#{System.tmp_dir!()}/#{uuid}.#{extension}"
end
