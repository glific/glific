defmodule Glific.CSV.Encoding do
  @moduledoc """
  Rejects CSV uploads that are not valid UTF-8 and strips the Excel BOM.
  """

  alias Glific.PinnedAdapter

  @bom "﻿"

  @resave_hint "Re-save it as UTF-8 (Excel: Save As, CSV UTF-8; Google Sheets: Download, CSV)."

  @nul_byte_error "The file is UTF-16 or UTF-32, not UTF-8. " <> @resave_hint

  @doc "Open exactly one of `url:` or `data:` as a UTF-8-checked, BOM-free line stream."
  @spec stream(Keyword.t()) :: {:ok, Enumerable.t()} | {:error, String.t()}
  def stream(opts), do: opts |> Keyword.take([:url, :data]) |> open()

  @doc "Check a CSV is valid UTF-8, given its raw contents or a stream of one line per element."
  @spec validate(binary() | Enumerable.t()) :: :ok | {:error, String.t()}
  # splitter, not split, so a large upload is never held in memory twice
  def validate(contents) when is_binary(contents),
    do: contents |> String.splitter("\n") |> validate()

  def validate(lines) do
    lines
    |> Stream.with_index(1)
    |> Enum.reduce_while(:ok, fn {line, row}, _acc ->
      cond do
        # UTF-16 of ASCII passes String.valid?/1 (`<<113, 0>>` is `q` then U+0000), so NUL
        # bytes are the only way to catch it
        String.contains?(line, <<0>>) ->
          {:halt, {:error, @nul_byte_error}}

        String.valid?(line) ->
          {:cont, :ok}

        true ->
          {:halt,
           {:error,
            "Line #{row} is not valid UTF-8 (a smart quote, dash or accent saved in a Windows encoding). " <>
              @resave_hint}}
      end
    end)
  end

  @doc "Strip the byte order mark from the start of each line."
  @spec strip_bom(Enumerable.t()) :: Enumerable.t()
  def strip_bom(lines), do: Stream.map(lines, &String.replace_prefix(&1, @bom, ""))

  @spec open(Keyword.t()) :: {:ok, Enumerable.t()} | {:error, String.t()}
  defp open(data: data) when is_binary(data) do
    with :ok <- validate(data) do
      {:ok, pid} = StringIO.open(data)
      {:ok, pid |> IO.binstream(:line) |> strip_bom()}
    end
  end

  # A non-200 body is an error page, not contacts, so it is never parsed as CSV.
  defp open(url: url) do
    case download(url) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        open(data: body)

      {:error, %ReqSSRF.BlockedError{reason: reason}}
      when reason not in [:unresolvable_host, :resolution_failed] ->
        {:error, "The CSV URL must be a public http or https address."}

      _ ->
        {:error, "Could not download the CSV from the given URL."}
    end
  end

  defp open(_), do: {:error, "Please specify exactly one of: url or data"}

  # ReqSSRF re-checks every redirect hop, so a public URL cannot bounce the server to an
  # internal address, and PinnedAdapter connects only to an address it has checked itself.
  # decode_body is off so a text/csv response stays a binary.
  @spec download(String.t()) :: {:ok, Req.Response.t()} | {:error, Exception.t()}
  defp download(url) do
    options = Application.get_env(:glific, :csv_download, [])
    ssrf_options = Keyword.get(options, :ssrf, [])

    [url: url, decode_body: false, retry: false, adapter: PinnedAdapter]
    |> Keyword.merge(Keyword.get(options, :req, []))
    |> Req.new()
    |> PinnedAdapter.put_options(Keyword.take(ssrf_options, [:resolver]))
    |> ReqSSRF.attach(ssrf_options)
    |> Req.get()
  end
end
