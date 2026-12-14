defmodule Glific.Audio.Format do
  @moduledoc """
  Identifies an audio file's container and whether its audio is Opus, from its leading bytes.

  WhatsApp checks the bytes of the media it receives, not its name, and accepts Ogg only when
  it carries Opus.
  """

  # Ogg puts every stream's first page before any media data, so its codec headers sit near the
  # start. A WebM's track list usually does too, but may follow padding.
  @header_window 4096

  @webm_video_codec_ids ["V_VP8", "V_VP9", "V_AV1", "V_MPEG4", "V_MPEGH"]

  @doc """
  The container of `audio`: WebM, Ogg, MP4, or `:unknown` for anything else.
  """
  @spec container(binary()) :: :webm | :ogg | :mp4 | :unknown
  def container(<<0x1A, 0x45, 0xDF, 0xA3, _rest::binary>>), do: :webm
  def container(<<"OggS", _rest::binary>>), do: :ogg
  def container(<<_box_size::binary-size(4), "ftyp", _rest::binary>>), do: :mp4
  def container(_audio), do: :unknown

  @doc """
  Whether `media` has a video track: a WebM video codec ID, an MP4 video handler, or an Ogg
  Theora stream.
  """
  @spec video?(binary()) :: boolean()
  def video?(media) do
    case container(media) do
      # The whole file, since a missed video track would be stripped by the conversion.
      :webm -> :binary.match(media, @webm_video_codec_ids) != :nomatch
      :ogg -> media |> header() |> :binary.match(<<0x80, "theora">>) != :nomatch
      :mp4 -> mp4_video_handler?(media)
      :unknown -> false
    end
  end

  @doc """
  Whether `audio` is an Ogg or WebM file whose audio is Opus.
  """
  @spec opus?(binary()) :: boolean()
  def opus?(audio) do
    case container(audio) do
      :ogg -> opus_in_ogg?(audio)
      :webm -> opus_in_webm?(audio)
      _container -> false
    end
  end

  # The first packet of an Ogg Opus stream is its "OpusHead" identification header. It follows
  # the 27-byte page header and the page's segment table, whose length is byte 26.
  @spec opus_in_ogg?(binary()) :: boolean()
  defp opus_in_ogg?(
         <<"OggS", _page_header::binary-size(22), segment_count,
           _segment_table::binary-size(segment_count), "OpusHead", _rest::binary>>
       ),
       do: true

  defp opus_in_ogg?(_audio), do: false

  @spec opus_in_webm?(binary()) :: boolean()
  defp opus_in_webm?(audio), do: audio |> header() |> :binary.match("A_OPUS") != :nomatch

  # A track's "hdlr" box names its handler type 8 bytes after the box type; the index that holds
  # it may sit at the end of the file, so the whole file is searched.
  @spec mp4_video_handler?(binary()) :: boolean()
  defp mp4_video_handler?(media) do
    media
    |> :binary.matches("hdlr")
    |> Enum.any?(fn {position, _length} ->
      byte_size(media) >= position + 16 and binary_part(media, position + 12, 4) == "vide"
    end)
  end

  @spec header(binary()) :: binary()
  defp header(media), do: binary_part(media, 0, min(byte_size(media), @header_window))
end
