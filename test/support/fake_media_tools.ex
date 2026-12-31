defmodule Glific.FakeMediaTools do
  @moduledoc """
  Stands in for ffprobe and ffmpeg, which CI does not have.

  A fake media file names its ffprobe format and streams, e.g. `media("ogg", ["audio:opus"])`.
  The fake ffprobe reports exactly those, and fails on any other file as ffprobe does. The fake
  ffmpeg writes "OggS converted" to its output, or fails as told.
  """

  @doc """
  Bytes of a fake media file with the given ffprobe `format_name` and `type:codec` streams.
  """
  @spec media(String.t(), [String.t()]) :: binary()
  def media(format_name, streams), do: Enum.join(["fake-media", format_name | streams], " ")

  @doc """
  A `Mock` spec for `System`: fake ffprobe, and ffmpeg that `:converts`, `:fails` or is
  `:missing`. Each call is sent to `test_pid` as `{:ffprobe, args}` or `{:ffmpeg, args}`.
  """
  @spec system_mock(pid(), :converts | :fails | :missing) :: tuple()
  def system_mock(test_pid, ffmpeg \\ :converts) do
    {System, [:passthrough],
     cmd: fn
       "ffprobe", args, _opts ->
         send(test_pid, {:ffprobe, args})
         args |> List.last() |> File.read!() |> ffprobe_output()

       "ffmpeg", args, _opts ->
         send(test_pid, {:ffmpeg, args})
         run_ffmpeg(ffmpeg, args)
     end}
  end

  @spec ffprobe_output(binary()) :: {String.t(), non_neg_integer()}
  defp ffprobe_output("fake-media " <> description) do
    [format_name | streams] = String.split(description, " ")

    streams =
      Enum.map(streams, fn stream ->
        [type, codec] = String.split(stream, ":")
        %{"codec_type" => type, "codec_name" => codec}
      end)

    {Jason.encode!(%{"streams" => streams, "format" => %{"format_name" => format_name}}), 0}
  end

  defp ffprobe_output(_media), do: {"{}", 1}

  @spec run_ffmpeg(:converts | :fails | :missing, [String.t()]) :: {String.t(), integer()}
  defp run_ffmpeg(:converts, args) do
    args |> List.last() |> File.write!("OggS converted")
    {"", 0}
  end

  defp run_ffmpeg(:fails, _args), do: {"Invalid data found when processing input", 1}
  defp run_ffmpeg(:missing, _args), do: raise(ErlangError, original: :enoent)
end
