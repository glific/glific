defmodule Glific.Audio.Probe do
  @moduledoc """
  Identifies a media file's container and streams with ffprobe.

  WhatsApp checks the bytes of the media it receives, not its name, and accepts Ogg only when
  it carries Opus.
  """

  @type stream :: %{type: String.t() | nil, codec: String.t() | nil}
  @type t :: %{container: :webm | :ogg | :mp4 | :other, streams: [stream()]}

  # Only local files may be opened, so a playlist inside the media cannot make ffprobe fetch a URL.
  @ffprobe_args [
    "-protocol_whitelist",
    "file",
    "-v",
    "quiet",
    "-show_entries",
    "format=format_name:stream=codec_type,codec_name",
    "-of",
    "json"
  ]

  @doc """
  Probes the media file at `path`.
  """
  @spec file(String.t()) :: {:ok, t()} | {:error, :unrecognised | :not_started}
  def file(path) do
    case run_ffprobe(path) do
      {output, 0} -> decode(output)
      {_output, :not_started} -> {:error, :not_started}
      {_output, _status} -> {:error, :unrecognised}
    end
  end

  @doc """
  Probes `media` by writing it to a temp file, which is removed afterwards.
  """
  @spec binary(binary()) :: {:ok, t()} | {:error, :unrecognised | :not_started | :not_written}
  def binary(media) do
    path = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}.probe")

    try do
      path
      |> File.write(media)
      |> probe_written(path)
    after
      File.rm(path)
    end
  end

  @doc """
  Whether the probed media has a video stream.
  """
  @spec video?(t()) :: boolean()
  def video?(%{streams: streams}), do: Enum.any?(streams, &(&1.type == "video"))

  @doc """
  Whether the probed media has audio and all of it is Opus.
  """
  @spec opus?(t()) :: boolean()
  def opus?(%{streams: streams}) do
    audio_codecs = for %{type: "audio", codec: codec} <- streams, do: codec
    audio_codecs != [] and Enum.all?(audio_codecs, &(&1 == "opus"))
  end

  @doc """
  Whether the probed media is audio-only Ogg with Opus audio, the only Ogg WhatsApp accepts.
  """
  @spec ogg_opus?(t()) :: boolean()
  def ogg_opus?(probe), do: probe.container == :ogg and !video?(probe) and opus?(probe)

  @spec probe_written(:ok | {:error, File.posix()}, String.t()) ::
          {:ok, t()} | {:error, :unrecognised | :not_started | :not_written}
  defp probe_written(:ok, path), do: file(path)

  defp probe_written({:error, reason}, _path) do
    Glific.log_error("Could not write media to probe: #{:file.format_error(reason)}")
    {:error, :not_written}
  end

  # System.cmd/3 raises, rather than returning a status, when ffprobe cannot be started.
  @spec run_ffprobe(String.t()) :: {String.t(), non_neg_integer() | :not_started}
  defp run_ffprobe(path) do
    System.cmd("ffprobe", @ffprobe_args ++ [path], [])
  rescue
    error ->
      Glific.log_error("Could not start ffprobe: #{Exception.message(error)}")
      {"", :not_started}
  end

  @spec decode(String.t()) :: {:ok, t()} | {:error, :unrecognised}
  defp decode(output) do
    case Jason.decode(output) do
      {:ok, %{"format" => %{"format_name" => format_name}} = probe} ->
        streams =
          probe
          |> Map.get("streams", [])
          |> Enum.map(&%{type: &1["codec_type"], codec: &1["codec_name"]})

        {:ok, %{container: container(format_name), streams: streams}}

      _invalid ->
        {:error, :unrecognised}
    end
  end

  @spec container(String.t()) :: :webm | :ogg | :mp4 | :other
  defp container("ogg"), do: :ogg
  defp container("matroska,webm"), do: :webm
  defp container("mov,mp4,m4a,3gp,3g2,mj2"), do: :mp4
  defp container(_format_name), do: :other
end
