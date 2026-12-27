defmodule Glific.Sheets.ApiClient do
  @moduledoc """
  Http API client to interact with Gupshup
  """

  @doc """
  Get the CSV content from the url.
  """
  @spec get_csv_content(Keyword.t()) :: Keyword.t()
  def get_csv_content([url: url] = _opts) do
    {:ok, response} =
      [url: url, retry: :transient, max_retries: 2]
      |> Glific.PinnedAdapter.public_request()
      |> Req.get()

    {:ok, stream} = StringIO.open(response.body)

    IO.binstream(stream, :line)
    |> CSV.decode(headers: true, field_transform: &String.trim/1, escape_max_lines: 50)
  end

  def get_csv_content(_opts), do: [ok: %{}]
end
