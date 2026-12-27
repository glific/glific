defmodule Glific.Sheets.ApiClient do
  @moduledoc """
  Http API client to interact with Gupshup
  """

  alias Glific.PinnedAdapter

  @telemetry_metadata %{provider: "google_sheets", sampling_scale: 10}
  @retry_statuses [408, 429, 500, 502, 503, 504]

  @doc """
  Get the CSV content from the url.
  """
  @spec get_csv_content(Keyword.t()) :: Keyword.t()
  def get_csv_content([url: url] = _opts) do
    {:ok, response} = fetch_csv(url)

    {:ok, stream} = StringIO.open(response.body)

    IO.binstream(stream, :line)
    |> CSV.decode(headers: true, field_transform: &String.trim/1, escape_max_lines: 50)
  end

  def get_csv_content(_opts), do: [ok: %{}]

  # Emitted as Tesla's stop event so the AppSignal handler keeps reporting Sheets downloads.
  @spec fetch_csv(String.t()) :: {:ok, Req.Response.t()} | {:error, Exception.t()}
  defp fetch_csv(url) do
    started_at = System.monotonic_time()

    result =
      [url: url, retry: &retry?/2, max_retries: 2]
      |> PinnedAdapter.public_request()
      |> Req.get()

    :telemetry.execute(
      [:tesla, :request, :stop],
      %{duration: System.monotonic_time() - started_at},
      telemetry_metadata(url, result)
    )

    result
  end

  # Req's :transient preset only knows Req.TransportError, not PinnedAdapter's Mint errors.
  @spec retry?(Req.Request.t(), Req.Response.t() | Exception.t()) :: boolean()
  defp retry?(_request, %Req.Response{status: status}), do: status in @retry_statuses

  defp retry?(_request, %{__struct__: struct, reason: reason})
       when struct in [Mint.TransportError, Req.TransportError],
       do: reason in [:timeout, :econnrefused, :closed]

  defp retry?(_request, _error), do: false

  @spec telemetry_metadata(String.t(), {:ok, Req.Response.t()} | {:error, Exception.t()}) ::
          map()
  defp telemetry_metadata(url, {:ok, response}),
    do:
      Map.put(@telemetry_metadata, :env, %Tesla.Env{
        method: :get,
        url: url,
        status: response.status
      })

  defp telemetry_metadata(url, {:error, error}) do
    Map.merge(@telemetry_metadata, %{
      env: %Tesla.Env{method: :get, url: url},
      error: error_reason(error)
    })
  end

  @spec error_reason(Exception.t()) :: atom() | String.t()
  defp error_reason(%{reason: reason}) when is_atom(reason), do: reason
  defp error_reason(error), do: Exception.message(error)
end
