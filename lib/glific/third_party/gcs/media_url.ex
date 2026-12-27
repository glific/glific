defmodule Glific.GCS.MediaUrl do
  @moduledoc """
  Turns an organization's stored GCS media URL into a short-lived signed URL at the moment it is
  handed to someone who has to fetch it: a WhatsApp provider sending the file, Glific itself
  downloading or validating it, the staff inbox, or a web-channel browser.

  The raw `https://storage.googleapis.com/<bucket>/<object>` URL stays what is stored and what
  goes out in webhooks, BigQuery and flow results; those consumers either hold credentials or
  process media long after a signed URL would expire. Signing only happens behind the
  `:gcs_signed_urls_enabled` flag, so an organization's bucket can be made private once the flag
  is on, and turning the flag off restores today's behaviour.

  Only URLs in the organization's own configured bucket are signed. Anything else (provider
  URLs, other buckets, local uploads, text that merely contains a link) passes through untouched.
  """

  alias Glific.{
    Flags,
    GCS,
    GCS.SignedUrl
  }

  @flag :gcs_signed_urls_enabled
  @gcs_prefix "https://storage.googleapis.com/"

  # Keys whose string value is a media URL in provider payloads, message content and form
  # responses. Text bodies, captions, button URLs and template parameters sit under other keys.
  @media_keys ~w(url originalUrl previewUrl media_url gcs_url link)
  # Maytapi puts the file URL under "message" for these types; for text, "message" is the body.
  @maytapi_media_types ~w(image media sticker)
  # Gupshup and Gupshup Enterprise send the message as a JSON string under this key.
  @json_envelope_key "message"

  # Long enough for a provider to fetch a queued send and for a just-in-time download; the
  # inbox gets longer because the page can stay open, and it re-signs on every query.
  @fetch_expires_in 3_600
  @display_expires_in 86_400

  @doc "Whether stored GCS media URLs are signed for the organization."
  @spec enabled?(non_neg_integer() | nil) :: boolean()
  def enabled?(nil), do: false
  def enabled?(organization_id), do: Flags.get_flag_enabled(@flag, %{id: organization_id})

  @doc "Expiry, in seconds, used for URLs shown to staff or web-channel contacts."
  @spec display_expires_in() :: pos_integer()
  def display_expires_in, do: @display_expires_in

  @doc """
  The signed form of `url` if it is an object in the organization's own bucket and the flag is
  on; otherwise `url` unchanged. Signing failures are logged and fall back to `url`.
  """
  @spec sign(any(), non_neg_integer() | nil, Keyword.t()) :: any()
  def sign(url, organization_id, opts \\ [])

  def sign(url, organization_id, opts) when is_binary(url) do
    case bucket(organization_id) do
      nil -> url
      bucket -> do_sign(url, organization_id, bucket, opts)
    end
  end

  def sign(url, _organization_id, _opts), do: url

  @doc """
  Signs the organization-bucket URLs held in media fields of a provider payload, message
  content or form response, including inside the JSON-encoded `message` Gupshup sends.
  Text bodies and captions are never signed, even when they are just a bucket URL.
  """
  @spec sign_all(any(), non_neg_integer() | nil, Keyword.t()) :: any()
  def sign_all(term, organization_id, opts \\ []) do
    case bucket(organization_id) do
      nil -> term
      bucket -> walk(term, organization_id, bucket, opts)
    end
  end

  @doc """
  The raw stored form of a URL this module signed for the organization's bucket (the signature
  query dropped), so a signed URL echoed back by a client is never persisted and left to expire.
  Any other value is returned unchanged.
  """
  @spec unsign(any(), non_neg_integer() | nil) :: any()
  def unsign(url, nil), do: url

  def unsign(url, organization_id) when is_binary(url) do
    with %URI{scheme: "https", host: "storage.googleapis.com", path: "/" <> path, query: query}
         when is_binary(query) <- URI.parse(url),
         true <- Map.has_key?(URI.decode_query(query), "X-Goog-Signature"),
         bucket when is_binary(bucket) <- GCS.bucket_name(organization_id),
         [^bucket, _object] <- String.split(path, "/", parts: 2) do
      @gcs_prefix <> path
    else
      _ -> url
    end
  end

  def unsign(url, _organization_id), do: url

  @doc """
  `unsign/2` applied to every string in a map or list, such as interactive message content.
  """
  @spec unsign_all(any(), non_neg_integer() | nil) :: any()
  def unsign_all(%_{} = struct, _organization_id), do: struct

  def unsign_all(map, organization_id) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, unsign_all(value, organization_id)} end)

  def unsign_all(list, organization_id) when is_list(list),
    do: Enum.map(list, &unsign_all(&1, organization_id))

  def unsign_all(value, organization_id), do: unsign(value, organization_id)

  @spec bucket(non_neg_integer() | nil) :: String.t() | nil
  defp bucket(organization_id) do
    if enabled?(organization_id), do: GCS.bucket_name(organization_id)
  end

  @spec walk(any(), non_neg_integer(), String.t(), Keyword.t()) :: any()
  defp walk(%_{} = struct, _organization_id, _bucket, _opts), do: struct

  defp walk(map, organization_id, bucket, opts) when is_map(map) do
    media_keys = media_keys(map)

    Map.new(map, fn {key, value} ->
      {key, walk_field(to_string(key), media_keys, value, organization_id, bucket, opts)}
    end)
  end

  defp walk(list, organization_id, bucket, opts) when is_list(list),
    do: Enum.map(list, &walk(&1, organization_id, bucket, opts))

  defp walk(value, _organization_id, _bucket, _opts), do: value

  @spec media_keys(map()) :: [String.t()]
  defp media_keys(map) do
    if to_string(map["type"] || map[:type]) in @maytapi_media_types,
      do: [@json_envelope_key | @media_keys],
      else: @media_keys
  end

  @spec walk_field(String.t(), [String.t()], any(), non_neg_integer(), String.t(), Keyword.t()) ::
          any()
  defp walk_field(key, media_keys, value, organization_id, bucket, opts) when is_binary(value) do
    cond do
      not String.contains?(value, @gcs_prefix <> bucket <> "/") -> value
      key in media_keys -> do_sign(value, organization_id, bucket, opts)
      key == @json_envelope_key -> walk_json(value, organization_id, bucket, opts)
      true -> value
    end
  end

  defp walk_field(_key, _media_keys, value, organization_id, bucket, opts),
    do: walk(value, organization_id, bucket, opts)

  @spec walk_json(String.t(), non_neg_integer(), String.t(), Keyword.t()) :: String.t()
  defp walk_json(value, organization_id, bucket, opts) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
        decoded |> walk(organization_id, bucket, opts) |> Jason.encode!()

      _ ->
        value
    end
  end

  @spec do_sign(String.t(), non_neg_integer(), String.t(), Keyword.t()) :: String.t()
  defp do_sign(url, organization_id, bucket, opts) do
    with {:ok, object_name} <- object_name(url, bucket),
         {:ok, signed_url} <-
           SignedUrl.signed_get_url(
             organization_id,
             bucket,
             object_name,
             Keyword.get(opts, :expires_in, @fetch_expires_in)
           ) do
      signed_url
    else
      :error ->
        url

      {:error, reason} ->
        Glific.log_error(
          "Could not sign GCS media URL for org_id: #{organization_id}, reason: #{reason}"
        )

        url
    end
  end

  # Exact-match only: a stored URL is `<prefix><bucket>/<percent-encoded object>` with no query.
  @spec object_name(String.t(), String.t()) :: {:ok, String.t()} | :error
  defp object_name(url, bucket) do
    case URI.parse(url) do
      %URI{scheme: "https", host: "storage.googleapis.com", path: "/" <> path, query: nil} ->
        case String.split(path, "/", parts: 2) do
          [^bucket, object] when object != "" -> {:ok, URI.decode(object)}
          _ -> :error
        end

      _ ->
        :error
    end
  end
end
