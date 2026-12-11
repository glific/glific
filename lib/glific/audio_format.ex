defmodule Glific.AudioFormat do
  @moduledoc """
  Identifies an audio file's container and whether its audio is Opus, from its leading bytes.

  WhatsApp checks the bytes of the media it receives, not its name, and accepts Ogg only when
  it carries Opus.
  """

  # A WebM's track header, and with it the codec ID, comes before any audio cluster.
  @webm_header_window 4096

  @doc """
  The container of `audio`: WebM, Ogg, MP4, or `:unknown` for anything else.
  """
  @spec container(binary()) :: :webm | :ogg | :mp4 | :unknown
  def container(<<0x1A, 0x45, 0xDF, 0xA3, _rest::binary>>), do: :webm
  def container(<<"OggS", _rest::binary>>), do: :ogg
  def container(<<_box_size::binary-size(4), "ftyp", _rest::binary>>), do: :mp4
  def container(_audio), do: :unknown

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
  defp opus_in_webm?(audio) do
    header = binary_part(audio, 0, min(byte_size(audio), @webm_header_window))
    :binary.match(header, "A_OPUS") != :nomatch
  end
end
