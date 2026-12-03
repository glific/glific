defmodule Glific.Providers.Gupshup.V3.ApiClient do
  @moduledoc """
  Client for the Gupshup partner V3 APIs, which take Meta's WhatsApp Cloud API payloads.
  """

  alias Glific.Providers.Gupshup.PartnerAPI

  @partner_url "https://partner.gupshup.io/partner"

  @doc """
  Sends a message in Meta's Cloud API format, e.g. a template with a flow button.
  """
  @spec send_message(non_neg_integer(), map()) :: {:ok, Req.Response.t()} | {:error, any()}
  def send_message(org_id, body) do
    with {:ok, app_id} <- PartnerAPI.app_id(org_id),
         {:ok, headers} <- headers(org_id) do
      [
        url: "#{@partner_url}/app/#{app_id}/v3/message",
        json: body,
        headers: headers
      ]
      |> maybe_add_plug()
      |> Req.post()
      |> normalize_result()
    end
  end

  @spec headers(non_neg_integer()) :: {:ok, list()} | {:error, String.t()}
  defp headers(org_id) do
    with {:ok, %{partner_app_token: app_token}} <- PartnerAPI.get_partner_app_token(org_id) do
      {:ok, [authorization: app_token]}
    end
  end

  # ResponseHandler retries a send only on the bare timeout reasons Tesla returns.
  @spec normalize_result({:ok, Req.Response.t()} | {:error, any()}) ::
          {:ok, Req.Response.t()} | {:error, any()}
  defp normalize_result({:error, %Req.TransportError{reason: reason}}), do: {:error, reason}
  defp normalize_result(result), do: result

  @spec maybe_add_plug(Keyword.t()) :: Keyword.t()
  defp maybe_add_plug(opts) do
    if plug = Application.get_env(:glific, :gupshup_v3_req_plug) do
      Keyword.put(opts, :plug, plug)
    else
      opts
    end
  end
end
