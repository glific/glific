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
    status reason)

  @no_headers "No headers found in the spreadsheet"

  @doc "Column names of a run sheet row, in sheet order."
  @spec columns() :: [String.t()]
  def columns, do: @columns

  @doc """
  Appends rows (maps keyed by column name), writing the header row first when the sheet is
  empty. A write failure is logged and returned, never raised.
  """
  @spec append(non_neg_integer(), String.t(), [map()]) :: :ok | {:error, any()}
  def append(_sheet_org_id, _sheet_url, []), do: :ok

  def append(sheet_org_id, sheet_url, rows) do
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)

    with :ok <- ensure_header(sheet_org_id, spreadsheet_id),
         {:ok, _response} <-
           GoogleSheets.insert_row(sheet_org_id, spreadsheet_id, %{
             range: "A1",
             data: Enum.map(rows, &to_values/1)
           }) do
      :ok
    else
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
    with {:ok, rows} <- GoogleSheets.read_sheet_data(sheet_org_id, export_url(sheet_url)) do
      {:ok, for({:ok, row} <- rows, do: row)}
    end
  end

  @spec ensure_header(non_neg_integer(), String.t()) :: :ok | {:error, any()}
  defp ensure_header(sheet_org_id, spreadsheet_id) do
    case GoogleSheets.get_headers(sheet_org_id, spreadsheet_id) do
      {:ok, _headers} ->
        :ok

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
  defp to_values(row), do: Enum.map(@columns, &to_string(Map.get(row, &1, "")))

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
