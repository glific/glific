defmodule Glific.Providers.Gupshup.V3.SessionPayloadTest do
  use ExUnit.Case, async: true

  alias Glific.Providers.Gupshup.V3.SessionPayload

  @destination "917834811115"
  @msgid "6f1b9b0a-4c2d-4e8f-9a1b-2c3d4e5f6a7b"

  defp request(message),
    do: %{
      "channel" => "whatsapp",
      "source" => "917834811114",
      "src.name" => "Glific42",
      "destination" => @destination,
      "message" => Jason.encode!(Map.put(message, "msgid", @msgid))
    }

  defp build!(message) do
    assert {:ok, body} = message |> request() |> SessionPayload.build()

    assert %{
             "messaging_product" => "whatsapp",
             "recipient_type" => "individual",
             "to" => @destination
           } = body

    body
  end

  describe "build/1" do
    test "builds a text message with link previews" do
      assert %{"type" => "text", "text" => %{"body" => "Hello", "preview_url" => true}} =
               build!(%{"type" => "text", "text" => "Hello", "isHSM" => false})
    end

    test "builds an image with its caption, from the original url" do
      body =
        build!(%{
          "type" => "image",
          "originalUrl" => "https://example.com/full.png",
          "previewUrl" => "https://example.com/preview.png",
          "caption" => "A picture"
        })

      assert body["type"] == "image"

      assert body["image"] == %{
               "link" => "https://example.com/full.png",
               "caption" => "A picture"
             }
    end

    test "leaves out an empty caption" do
      body = build!(%{"type" => "video", "url" => "https://example.com/v.mp4", "caption" => ""})

      assert body["video"] == %{"link" => "https://example.com/v.mp4"}
    end

    test "builds audio and sticker messages" do
      assert %{"type" => "audio", "audio" => %{"link" => "https://example.com/a.ogg"}} =
               build!(%{"type" => "audio", "url" => "https://example.com/a.ogg"})

      assert %{"type" => "sticker", "sticker" => %{"link" => "https://example.com/s.webp"}} =
               build!(%{"type" => "sticker", "url" => "https://example.com/s.webp"})
    end

    test "sends a file as a document with its filename" do
      body =
        build!(%{"type" => "file", "url" => "https://example.com/d.pdf", "filename" => "Report"})

      assert body["type"] == "document"
      assert body["document"] == %{"link" => "https://example.com/d.pdf", "filename" => "Report"}
    end

    test "builds a text quick reply with a header and unique reply ids" do
      body =
        build!(%{
          "type" => "quick_reply",
          "content" => %{"type" => "text", "header" => "Feedback", "text" => "How was it?"},
          "options" => [
            %{"type" => "text", "title" => "Good"},
            %{"type" => "text", "title" => "Bad", "postbackText" => "bad"}
          ]
        })

      assert body["type"] == "interactive"

      assert body["interactive"] == %{
               "type" => "button",
               "header" => %{"type" => "text", "text" => "Feedback"},
               "body" => %{"text" => "How was it?"},
               "action" => %{
                 "buttons" => [
                   %{
                     "type" => "reply",
                     "reply" => %{"id" => "#{@msgid}:option:0", "title" => "Good"}
                   },
                   %{"type" => "reply", "reply" => %{"id" => "bad", "title" => "Bad"}}
                 ]
               }
             }
    end

    test "puts a quick reply's media in the header" do
      body =
        build!(%{
          "type" => "quick_reply",
          "content" => %{
            "type" => "image",
            "url" => "https://example.com/q.png",
            "text" => "Pick one"
          },
          "options" => [%{"type" => "text", "title" => "First"}]
        })

      assert %{
               "header" => %{
                 "type" => "image",
                 "image" => %{"link" => "https://example.com/q.png"}
               },
               "body" => %{"text" => "Pick one"}
             } = body["interactive"]
    end

    test "sends a quick reply's caption as the footer when it has text for the body" do
      body =
        build!(%{
          "type" => "quick_reply",
          "content" => %{
            "type" => "image",
            "url" => "https://example.com/q.png",
            "text" => "Pick one",
            "caption" => "Reply within a day"
          },
          "options" => [%{"type" => "text", "title" => "First"}]
        })

      assert %{
               "body" => %{"text" => "Pick one"},
               "footer" => %{"text" => "Reply within a day"}
             } = body["interactive"]
    end

    test "uses a quick reply's caption as the body, not the footer, when it has no text" do
      body =
        build!(%{
          "type" => "quick_reply",
          "content" => %{
            "type" => "image",
            "url" => "https://example.com/q.png",
            "caption" => "Pick one"
          },
          "options" => [%{"type" => "text", "title" => "First"}]
        })

      assert body["interactive"]["body"] == %{"text" => "Pick one"}
      refute Map.has_key?(body["interactive"], "footer")
    end

    test "uses a quick reply document's filename as the body when it has no text" do
      body =
        build!(%{
          "type" => "quick_reply",
          "content" => %{
            "type" => "file",
            "url" => "https://example.com/d.pdf",
            "filename" => "Sample file"
          },
          "options" => [%{"type" => "text", "title" => "First"}]
        })

      assert %{
               "header" => %{
                 "type" => "document",
                 "document" => %{
                   "link" => "https://example.com/d.pdf",
                   "filename" => "Sample file"
                 }
               },
               "body" => %{"text" => "Sample file"}
             } = body["interactive"]
    end

    test "builds a list with sections and reply ids unique across sections" do
      body =
        build!(%{
          "type" => "list",
          "title" => "Menu",
          "body" => "Choose a topic",
          "globalButtons" => [%{"type" => "text", "title" => "Topics"}],
          "items" => [
            %{
              "title" => "Learn",
              "options" => [
                %{"type" => "text", "title" => "Maths", "description" => "Numbers"},
                %{"type" => "text", "title" => "Science", "description" => ""}
              ]
            },
            %{"title" => "Help", "options" => [%{"type" => "text", "title" => "Support"}]}
          ]
        })

      assert body["interactive"] == %{
               "type" => "list",
               "header" => %{"type" => "text", "text" => "Menu"},
               "body" => %{"text" => "Choose a topic"},
               "action" => %{
                 "button" => "Topics",
                 "sections" => [
                   %{
                     "title" => "Learn",
                     "rows" => [
                       %{
                         "id" => "#{@msgid}:option:0",
                         "title" => "Maths",
                         "description" => "Numbers"
                       },
                       %{"id" => "#{@msgid}:option:1", "title" => "Science"}
                     ]
                   },
                   %{
                     "title" => "Help",
                     "rows" => [%{"id" => "#{@msgid}:option:2", "title" => "Support"}]
                   }
                 ]
               }
             }
    end

    test "builds a location request" do
      body =
        build!(%{
          "type" => "location_request_message",
          "body" => %{"type" => "text", "text" => "Share your location"},
          "action" => %{"name" => "send_location"}
        })

      assert body["interactive"] == %{
               "type" => "location_request_message",
               "body" => %{"text" => "Share your location"},
               "action" => %{"name" => "send_location"}
             }
    end

    test "keeps a quick reply document's caption as the footer when its filename is the body" do
      body =
        build!(%{
          "type" => "quick_reply",
          "content" => %{
            "type" => "file",
            "url" => "https://example.com/d.pdf",
            "filename" => "Report",
            "caption" => "Read before replying"
          },
          "options" => [%{"type" => "text", "title" => "First"}]
        })

      assert %{
               "body" => %{"text" => "Report"},
               "footer" => %{"text" => "Read before replying"}
             } = body["interactive"]
    end

    test "returns an error for quick reply options that are not a list of maps" do
      assert {:error, "Quick reply options are malformed"} =
               %{
                 "type" => "quick_reply",
                 "content" => %{"type" => "text", "text" => "Pick one"},
                 "options" => "First"
               }
               |> request()
               |> SessionPayload.build()
    end

    test "returns an error for list items, rows or buttons that are not lists of maps" do
      list = %{
        "type" => "list",
        "body" => "Pick a course",
        "globalButtons" => [%{"type" => "text", "title" => "Courses"}],
        "items" => [%{"title" => "Section", "options" => [%{"title" => "First"}]}]
      }

      for malformed <- [
            Map.put(list, "items", "Section"),
            Map.put(list, "items", [%{"title" => "Section", "options" => ["First"]}]),
            Map.put(list, "globalButtons", "Courses")
          ] do
        assert {:error, "List items are malformed"} =
                 malformed |> request() |> SessionPayload.build()
      end
    end

    test "returns an error for a quick reply without content" do
      assert {:error, "Quick reply has no content"} =
               %{"type" => "quick_reply", "options" => [%{"title" => "First"}]}
               |> request()
               |> SessionPayload.build()
    end

    test "returns an error for quick reply buttons with the same postback text" do
      assert {:error, "Interactive message has duplicate reply ids"} =
               %{
                 "type" => "quick_reply",
                 "content" => %{"type" => "text", "text" => "Pick one"},
                 "options" => [
                   %{"type" => "text", "title" => "First", "postbackText" => "choice"},
                   %{"type" => "text", "title" => "Second", "postbackText" => "choice"}
                 ]
               }
               |> request()
               |> SessionPayload.build()
    end

    test "returns an error for list rows whose postback text matches a generated id" do
      assert {:error, "Interactive message has duplicate reply ids"} =
               %{
                 "type" => "list",
                 "title" => "Courses",
                 "body" => "Pick a course",
                 "globalButtons" => [%{"type" => "text", "title" => "Courses"}],
                 "items" => [
                   %{
                     "title" => "Section",
                     "options" => [
                       %{"type" => "text", "title" => "First"},
                       %{
                         "type" => "text",
                         "title" => "Second",
                         "postbackText" => "#{@msgid}:option:0"
                       }
                     ]
                   }
                 ]
               }
               |> request()
               |> SessionPayload.build()
    end

    test "returns an error for a message type it can't convert" do
      assert {:error, "Unsupported message type contact"} =
               %{"type" => "contact"} |> request() |> SessionPayload.build()
    end

    test "returns an error for a request without a usable message" do
      assert {:error, _reason} =
               SessionPayload.build(%{"destination" => @destination, "message" => "{"})

      assert {:error, _reason} = SessionPayload.build(%{"destination" => @destination})
    end
  end

  describe "msgid_from_reply_id/1" do
    test "maps a generated reply id back to its msgid" do
      reply_id = SessionPayload.option_reply_id(%{"title" => "Good"}, @msgid, 3)

      assert SessionPayload.msgid_from_reply_id(reply_id) == @msgid
    end

    test "keeps postback texts, including ones shaped like a uuid with a suffix" do
      postback_text = "12345678-1234-1234-1234-123456789abc_1"
      option = %{"title" => "Good", "postbackText" => postback_text}

      assert SessionPayload.option_reply_id(option, @msgid, 0) == postback_text
      assert SessionPayload.msgid_from_reply_id(postback_text) == postback_text
      assert SessionPayload.msgid_from_reply_id("option_1") == "option_1"
      assert SessionPayload.msgid_from_reply_id(@msgid) == @msgid
      assert SessionPayload.msgid_from_reply_id(nil) == nil
    end
  end
end
