defmodule Glific.Providers.Web.Upload do
  @moduledoc """
  Validates URLs a web-channel browser contact's message claims to point at.

  The web channel now uploads straight into the organization's own GCS bucket via a pre-signed
  PUT URL (`Glific.GCS.SignedUrl`) — Glific itself never sees the bytes. This module is what is
  left once that upload is done: naming the object a signed PUT writes, and
  checking that a URL a `new_media_message` socket event claims is an upload issued to that contact
  (or, in dev/test, the local-disk fallback).
  """

  alias Glific.GCS

  @gcs_host "storage.googleapis.com"

  @doc """
  Derive a file extension from an already-validated content type — never from anything the
  caller supplies directly. An extension the client chooses is a filename it chooses:
  "../../x" writes outside the org's directory, and "html" turns an upload into same-origin
  script if the path is ever served.
  """
  @spec extension_for(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def extension_for(content_type) when is_binary(content_type) do
    content_type
    |> String.split(";")
    |> hd()
    |> String.trim()
    |> String.downcase()
    |> MIME.extensions()
    |> List.first()
    |> case do
      nil -> {:error, "media upload failed: unrecognised content type"}
      extension -> {:ok, extension}
    end
  end

  def extension_for(_content_type),
    do: {:error, "media upload failed: missing content type"}

  @doc """
  The object name for a new upload by `contact_id`: a fresh UUID in the contact's own folder.
  """
  @spec object_name(non_neg_integer(), String.t()) :: String.t()
  def object_name(contact_id, extension),
    do: "#{contact_folder(contact_id)}#{Ecto.UUID.generate()}.#{extension}"

  # Under waffle's default `uploads` storage dir, so web media inherits the bucket's existing
  # lifecycle rules and access grants.
  @spec contact_folder(non_neg_integer()) :: String.t()
  defp contact_folder(contact_id), do: "uploads/webchat/#{contact_id}/"

  @doc """
  The GCS bucket and object name a previously-issued GCS URL points at, or `:error` if `url`
  isn't one of the organization's own GCS objects (this never matches a local-fallback URL,
  which has no bucket/object to look up).
  """
  @spec gcs_object(non_neg_integer(), String.t()) :: {:ok, String.t(), String.t()} | :error
  def gcs_object(organization_id, url) when is_binary(url) do
    with %URI{scheme: scheme, host: @gcs_host, path: path} when scheme in ["http", "https"] <-
           URI.parse(url),
         bucket when is_binary(bucket) <- GCS.bucket_name(organization_id),
         prefix = "/#{bucket}/",
         true <- String.starts_with?(path || "", prefix) do
      {:ok, bucket, path |> String.trim_leading(prefix) |> URI.decode()}
    else
      _ -> :error
    end
  end

  def gcs_object(_organization_id, _url), do: :error

  @doc """
  Whether `url` is an upload this module issued to `contact_id` of `organization_id`: an object
  named by `object_name/2` in that contact's folder of the organization's own bucket, or a
  locally-served upload under the organization's own directory.

  A raw client can push any URL into the `new_media_message` socket event. Accepting any object in
  the bucket would let a contact claim another contact's file and get a signed link to it back in
  their history, so the object must sit in the contact's own folder with the exact issued name.
  """
  @spec issued_url?(non_neg_integer(), non_neg_integer(), String.t()) :: boolean()
  def issued_url?(organization_id, contact_id, url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: @gcs_host} when scheme in ["http", "https"] ->
        case gcs_object(organization_id, url) do
          {:ok, _bucket, object_name} -> issued_object_name?(contact_id, object_name)
          :error -> false
        end

      %URI{scheme: scheme, host: host, path: path} when scheme in ["http", "https"] ->
        local_url?(organization_id, host, path)

      _ ->
        false
    end
  end

  def issued_url?(_organization_id, _contact_id, _url), do: false

  @spec issued_object_name?(non_neg_integer(), String.t()) :: boolean()
  defp issued_object_name?(contact_id, object_name) do
    prefix = contact_folder(contact_id)

    with true <- String.starts_with?(object_name, prefix),
         [uuid, extension] <-
           object_name |> String.replace_prefix(prefix, "") |> String.split(".", parts: 2),
         {:ok, _uuid} <- Ecto.UUID.cast(uuid) do
      Regex.match?(~r/\A[a-z0-9]+\z/, extension)
    else
      _ -> false
    end
  end

  @spec local_url?(non_neg_integer(), String.t() | nil, String.t() | nil) :: boolean()
  defp local_url?(organization_id, host, path) do
    endpoint_host = GlificWeb.Endpoint.url() |> URI.parse() |> Map.get(:host)
    host == endpoint_host && String.starts_with?(path || "", "/uploads/#{organization_id}/")
  end
end
