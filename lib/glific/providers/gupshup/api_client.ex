defmodule Glific.Providers.Gupshup.ApiClient do
  @moduledoc """
  Https API client to interact with Gupshup
  """
  alias Glific.GCS.MediaUrl
  alias Glific.Providers.Gupshup.PartnerAPI
  alias Plug.Conn.Query

  @gupshup_msg_url "https://api.gupshup.io/wa/api/v1"

  use Tesla
  # you can add , log_level: :debug to the below if you want debugging info
  plug(Tesla.Middleware.Logger)

  plug(Tesla.Middleware.FormUrlencoded,
    encode: &Query.encode/1
  )

  defmodule Error do
    @moduledoc """
    Custom error module for Gupshup API failures.
    Reporting these failures to AppSignal lets us detect and fix issues.
    """
    defexception [:message, :status_code, :reason, :organization_id]
  end

  @doc """
  Sends a session message through the V1 message API, authorized with the partner universal token.
  """
  @spec send_message(non_neg_integer(), map()) :: Tesla.Env.result() | {:error, any()}
  def send_message(_org_id, payload) do
    with {:ok, universal_token} <- PartnerAPI.get_universal_token() do
      post(@gupshup_msg_url <> "/msg", payload,
        headers: [{"authorization", "Bearer " <> universal_token}]
      )
    end
  end

  @doc """
  Downloads the media content, Base64 encodes it, and returns the response's
  Content-Type (nil if the server didn't send one) so callers can build a data URL.
  """
  @spec download_media_content(String.t(), non_neg_integer()) ::
          {:ok, String.t(), String.t() | nil} | {:error, :download_failed}
  def download_media_content(audio_url, organization_id) do
    # Using a separate client as Logger middleware throws errors
    # if debug is not disabled since it does not handle bitstrings.
    client =
      Tesla.client(
        [
          {Tesla.Middleware.Logger, debug: false},
          {Tesla.Middleware.FormUrlencoded, encode: &Query.encode/1}
        ] ++ Glific.get_tesla_retry_middleware()
      )

    client
    |> Tesla.get(MediaUrl.sign(audio_url, organization_id, expires_in: 300))
    |> case do
      {:ok, %Tesla.Env{status: 200, body: content} = env} ->
        {:ok, Base.encode64(content), Tesla.get_header(env, "content-type")}

      {:ok, %Tesla.Env{status: status_code, body: body}} ->
        Glific.log_exception(%Error{
          message: "Gupshup File download failed",
          status_code: status_code,
          reason: body,
          organization_id: organization_id
        })

        {:error, :download_failed}

      {:error, reason} ->
        Glific.log_exception(%Error{
          message: "Gupshup File download failed",
          reason: reason,
          organization_id: organization_id
        })

        {:error, :download_failed}
    end
  end
end
