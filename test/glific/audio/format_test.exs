defmodule Glific.Audio.FormatTest do
  use ExUnit.Case, async: true

  alias Glific.Audio.Format

  @ebml_magic <<0x1A, 0x45, 0xDF, 0xA3>>
  @ogg_page_header "OggS" <> <<0, 0x02>> <> :binary.copy(<<0>>, 20)

  describe "container/1" do
    test "recognises WebM, Ogg and MP4 from their leading bytes" do
      assert Format.container(@ebml_magic <> "webm") == :webm
      assert Format.container(@ogg_page_header) == :ogg
      assert Format.container(<<0, 0, 0, 28>> <> "ftypM4A ") == :mp4
    end

    test "returns :unknown for anything else, whatever its length" do
      for audio <- ["", "ID3 mp3", "RIFF wav", "Ogg"] do
        assert Format.container(audio) == :unknown
      end
    end
  end

  describe "opus?/1" do
    test "is true for Ogg whose first packet is an Opus header" do
      assert Format.opus?(@ogg_page_header <> <<1, 19>> <> "OpusHead rest")
    end

    test "skips a segment table of any length to reach the first packet" do
      assert Format.opus?(@ogg_page_header <> <<3, 19, 0, 0>> <> "OpusHead rest")
    end

    test "is false for Ogg carrying Vorbis, or cut short before its first packet" do
      refute Format.opus?(@ogg_page_header <> <<1, 30, 1>> <> "vorbis rest")
      refute Format.opus?(@ogg_page_header <> <<1>>)
      refute Format.opus?("OggS")
    end

    test "is false when the page has no segments before OpusHead" do
      refute Format.opus?(@ogg_page_header <> <<0>> <> "OpusHead rest")
    end

    test "is false when the first packet is shorter than an Opus header" do
      refute Format.opus?(@ogg_page_header <> <<1, 18>> <> "OpusHead rest")
    end

    test "is false when the page is not the first page of the stream" do
      not_first_page = "OggS" <> <<0, 0>> <> :binary.copy(<<0>>, 20)
      continued_page = "OggS" <> <<0, 0x03>> <> :binary.copy(<<0>>, 20)

      refute Format.opus?(not_first_page <> <<1, 19>> <> "OpusHead rest")
      refute Format.opus?(continued_page <> <<1, 19>> <> "OpusHead rest")
    end

    test "is true for WebM whose track header names the Opus codec" do
      assert Format.opus?(@ebml_magic <> "tracks A_OPUS")
    end

    test "is false for WebM carrying another codec" do
      refute Format.opus?(@ebml_magic <> "tracks A_VORBIS")
    end

    test "looks for the WebM codec only in the header, not in the audio after it" do
      refute Format.opus?(@ebml_magic <> :binary.copy(<<0>>, 4096) <> "A_OPUS")
    end

    test "is false for containers that are not Ogg or WebM" do
      refute Format.opus?(<<0, 0, 0, 28>> <> "ftypOpusHead")
      refute Format.opus?("A_OPUS OpusHead")
    end
  end

  describe "video?/1" do
    test "is true for WebM naming a video codec, and false for audio-only WebM" do
      assert Format.video?(@ebml_magic <> "tracks V_VP8 A_OPUS")
      assert Format.video?(@ebml_magic <> "tracks V_AV1")
      refute Format.video?(@ebml_magic <> "tracks A_OPUS")
    end

    test "finds a WebM video codec in a track list that follows padding" do
      assert Format.video?(@ebml_magic <> :binary.copy(<<0>>, 8192) <> "tracks V_VP9 A_OPUS")
    end

    test "is true for MP4 with a video handler, wherever its index sits" do
      video_handler = "hdlr" <> <<0::64>> <> "vide"

      assert Format.video?(<<0, 0, 0, 28>> <> "ftypisom " <> video_handler)

      assert Format.video?(
               <<0, 0, 0, 28>> <> "ftypisom" <> :binary.copy(<<0>>, 8192) <> video_handler
             )
    end

    test "is false for MP4 whose only handler is for sound, or that is cut short" do
      refute Format.video?(<<0, 0, 0, 28>> <> "ftypiso5 hdlr" <> <<0::64>> <> "soun")
      refute Format.video?(<<0, 0, 0, 28>> <> "ftypiso5 hdlr" <> <<0::32>>)
    end

    test "is true for Ogg carrying a Theora stream, and false for Ogg audio" do
      assert Format.video?(@ogg_page_header <> <<1, 42>> <> <<0x80>> <> "theora")
      refute Format.video?(@ogg_page_header <> <<1, 19>> <> "OpusHead")
    end

    test "is false for anything that is not WebM, Ogg or MP4" do
      refute Format.video?("RIFF V_VP8 vide theora")
    end
  end
end
