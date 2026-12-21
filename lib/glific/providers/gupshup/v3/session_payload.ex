defmodule Glific.Providers.Gupshup.V3.SessionPayload do
  @moduledoc """
  Converts a Gupshup V1 session message request (the form fields `Glific.Providers.Gupshup.Message`
  queues) into the Meta Cloud API body the Gupshup V3 message API takes.
  """

  @doc """
  Builds the V3 message body for a queued V1 session message request.
  """
  @spec build(map()) :: {:ok, map()} | {:error, String.t()}
  def build(%{"destination" => destination, "message" => message}) when is_binary(message) do
    with {:ok, %{"type" => type} = content} <- Jason.decode(message),
         {:ok, type, body} <- message_body(type, content) do
      {:ok,
       %{
         "messaging_product" => "whatsapp",
         "recipient_type" => "individual",
         "to" => destination,
         "type" => type,
         type => body
       }}
    else
      {:error, %Jason.DecodeError{}} -> {:error, "Message is not valid JSON"}
      {:ok, _content} -> {:error, "Message has no type"}
      error -> error
    end
  end

  def build(_request), do: {:error, "Request has no destination or message"}

  @doc """
  Returns the reply id a V3 interactive option is sent with, unique within its message.
  """
  @spec option_reply_id(map(), String.t() | nil, non_neg_integer()) :: String.t()
  def option_reply_id(option, msgid, index) do
    case option["postbackText"] do
      postback_text when is_binary(postback_text) and postback_text != "" -> postback_text
      _ -> "#{msgid}_#{index}"
    end
  end

  @spec message_body(String.t(), map()) :: {:ok, String.t(), map()} | {:error, String.t()}
  defp message_body("text", content),
    do: {:ok, "text", %{"body" => content["text"], "preview_url" => true}}

  defp message_body("image", content),
    do: {:ok, "image", media(content["originalUrl"], caption: content["caption"])}

  defp message_body("audio", content), do: {:ok, "audio", media(content["url"])}

  defp message_body("video", content),
    do: {:ok, "video", media(content["url"], caption: content["caption"])}

  defp message_body("file", content),
    do: {:ok, "document", media(content["url"], filename: content["filename"])}

  defp message_body("sticker", content), do: {:ok, "sticker", media(content["url"])}

  defp message_body("quick_reply", content),
    do: {:ok, "interactive", quick_reply(content)}

  defp message_body("list", content), do: {:ok, "interactive", list(content)}

  defp message_body("location_request_message", content) do
    {:ok, "interactive",
     %{
       "type" => "location_request_message",
       "body" => %{"text" => get_in(content, ["body", "text"])},
       "action" => %{"name" => "send_location"}
     }}
  end

  defp message_body(type, _content), do: {:error, "Unsupported message type #{type}"}

  @spec media(String.t() | nil, Keyword.t()) :: map()
  defp media(link, fields \\ []) do
    Enum.reduce(fields, %{"link" => link}, fn {field, value}, media ->
      if present?(value), do: Map.put(media, to_string(field), value), else: media
    end)
  end

  @spec quick_reply(map()) :: map()
  defp quick_reply(%{"content" => content} = interactive) do
    buttons =
      (interactive["options"] || [])
      |> Enum.with_index()
      |> Enum.map(fn {option, index} ->
        %{
          "type" => "reply",
          "reply" => %{
            "id" => option_reply_id(option, interactive["msgid"], index),
            "title" => option["title"]
          }
        }
      end)

    %{"type" => "button", "body" => %{"text" => quick_reply_body(content)}}
    |> maybe_put("header", quick_reply_header(content))
    |> Map.put("action", %{"buttons" => buttons})
  end

  # Meta requires body text on reply buttons; a document without text falls back to its name.
  @spec quick_reply_body(map()) :: String.t() | nil
  defp quick_reply_body(%{"type" => "file"} = content),
    do: first_present([content["text"], content["filename"], content["url"]])

  defp quick_reply_body(content), do: first_present([content["text"], content["caption"]])

  @spec quick_reply_header(map()) :: map() | nil
  defp quick_reply_header(%{"type" => "text", "header" => header}) when is_binary(header) do
    if present?(header), do: %{"type" => "text", "text" => header}, else: nil
  end

  defp quick_reply_header(%{"type" => type, "url" => url}) when type in ["image", "video"],
    do: %{"type" => type, type => media(url)}

  defp quick_reply_header(%{"type" => "file", "url" => url} = content),
    do: %{"type" => "document", "document" => media(url, filename: content["filename"])}

  defp quick_reply_header(_content), do: nil

  @spec list(map()) :: map()
  defp list(interactive) do
    {sections, _next_index} =
      (interactive["items"] || [])
      |> Enum.map_reduce(0, fn item, index ->
        rows =
          (item["options"] || [])
          |> Enum.with_index(index)
          |> Enum.map(fn {option, row_index} ->
            %{
              "id" => option_reply_id(option, interactive["msgid"], row_index),
              "title" => option["title"]
            }
            |> maybe_put("description", option["description"])
          end)

        {maybe_put(%{"rows" => rows}, "title", item["title"]), index + length(rows)}
      end)

    button = get_in(interactive, ["globalButtons", Access.at(0), "title"])

    %{"type" => "list", "body" => %{"text" => interactive["body"]}}
    |> maybe_put(
      "header",
      if(present?(interactive["title"]), do: %{"type" => "text", "text" => interactive["title"]})
    )
    |> Map.put("action", %{"button" => button, "sections" => sections})
  end

  @spec maybe_put(map(), String.t(), any()) :: map()
  defp maybe_put(map, key, value) do
    if present?(value), do: Map.put(map, key, value), else: map
  end

  @spec first_present(list()) :: any()
  defp first_present(values), do: Enum.find(values, &present?/1)

  @spec present?(any()) :: boolean()
  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(%{} = map), do: map_size(map) > 0
  defp present?(_value), do: true
end
