defmodule Glific.Scripts.AssistantMigrationSheet do
  @moduledoc """
  Reads and writes the Google Sheet that records an assistant model migration run.

  Rows are appended to the first tab through one organization's `google_sheets` credential;
  reading falls back to the public CSV export when that organization has no credential.
  """

  alias Glific.Sheets
  alias Glific.Sheets.GoogleSheets

  @columns ~w(run_at dry_run org_id org assistant_id assistant from_version_id from_version
    to_version_id to_version from_model to_model pii_added dropped_settings deprecation_reason
    status reason failed_version_id stamped_version_ids)

  @no_headers "No headers found in the spreadsheet"

  @doc "Column names of a run sheet row, in sheet order."
  @spec columns() :: [String.t()]
  def columns, do: @columns

  @doc """
  Checks the sheet URL points at the first tab and that the sheet's header row matches
  `columns/0`, writing the header when the sheet is empty.
  """
  @spec preflight(non_neg_integer(), String.t()) :: :ok | {:error, any()}
  def preflight(sheet_org_id, sheet_url) do
    with :ok <- validate_url(sheet_url) do
      ensure_header(sheet_org_id, Sheets.extract_spreadsheet_id(sheet_url))
    end
  end

  @doc """
  Appends rows (maps keyed by column name) to the first tab. A write failure is logged and
  returned, never raised.
  """
  @spec append(non_neg_integer(), String.t(), [map()]) :: :ok | {:error, any()}
  def append(_sheet_org_id, _sheet_url, []), do: :ok

  def append(sheet_org_id, sheet_url, rows) do
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)

    case GoogleSheets.insert_row(sheet_org_id, spreadsheet_id, %{
           range: "A1",
           data: Enum.map(rows, &to_values/1)
         }) do
      {:ok, _response} ->
        :ok

      {:error, reason} ->
        Glific.log_error(
          "Assistant migration sheet write failed for #{sheet_url}: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        {:error, reason}
    end
  end

  @doc "Reads the run sheet back as maps keyed by header name."
  @spec read(non_neg_integer(), String.t()) :: {:ok, [map()]} | {:error, any()}
  def read(sheet_org_id, sheet_url) do
    with :ok <- validate_url(sheet_url),
         {:ok, rows} <- GoogleSheets.read_sheet_data(sheet_org_id, export_url(sheet_url)) do
      {:ok, for({:ok, row} <- rows, do: row)}
    end
  end

  @spec validate_url(String.t()) :: :ok | {:error, String.t()}
  defp validate_url(sheet_url) do
    case Regex.run(~r/[#?&]gid=(\d+)/, sheet_url) do
      [_, gid] when gid != "0" ->
        {:error,
         "sheet_url must point at the first tab (gid=0); rows are written to the first tab"}

      _ ->
        :ok
    end
  end

  @spec ensure_header(non_neg_integer(), String.t()) :: :ok | {:error, any()}
  defp ensure_header(sheet_org_id, spreadsheet_id) do
    case GoogleSheets.get_headers(sheet_org_id, spreadsheet_id) do
      {:ok, @columns} ->
        :ok

      {:ok, _headers} ->
        {:error, "The sheet's header row does not match the run sheet columns"}

      {:error, @no_headers} ->
        with {:ok, _response} <-
               GoogleSheets.insert_row(sheet_org_id, spreadsheet_id, %{
                 range: "A1",
                 data: [@columns]
               }),
             do: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec to_values(map()) :: [String.t()]
  defp to_values(row), do: Enum.map(@columns, &(row |> Map.get(&1, "") |> to_string() |> text()))

  # The sheet parses values as if typed, so a leading formula character would run as a formula.
  @spec text(String.t()) :: String.t()
  defp text(<<first, _rest::binary>> = value) when first in [?=, ?+, ?-, ?@], do: "'" <> value
  defp text(value), do: value

  @spec export_url(String.t()) :: String.t()
  defp export_url(sheet_url) do
    gid =
      case Regex.run(~r/[#?&]gid=(\d+)/, sheet_url) do
        [_, gid] -> gid
        _ -> "0"
      end

    "https://docs.google.com/spreadsheets/d/#{Sheets.extract_spreadsheet_id(sheet_url)}/export?format=csv&gid=#{gid}"
  end
end
