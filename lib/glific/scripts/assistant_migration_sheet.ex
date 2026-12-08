defmodule Glific.Scripts.AssistantMigrationSheet do
  @moduledoc """
  Reads and writes the Google Sheet that records an assistant model migration run.

  Rows are appended through one organization's `google_sheets` credential to the tab whose
  `gid` is in the sheet URL (the first tab's `gid=0` when absent). The tab is resolved by its
  `sheetId` from the spreadsheet metadata and every range is qualified with its title, so the
  tab's position or visibility does not matter. Reading goes to the same `gid`, falling back to
  the public CSV export when that organization has no credential.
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
  Resolves the tab named by the URL's `gid` (an error if the spreadsheet has none) and checks
  its header row matches `columns/0`, writing the header when the tab is empty and rewriting
  the identical header row otherwise, so a read-only credential fails here. Returns the tab
  title to pass to `append/4`.
  """
  @spec preflight(non_neg_integer(), String.t()) :: {:ok, String.t()} | {:error, any()}
  def preflight(sheet_org_id, sheet_url) do
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)

    with {:ok, tab} <- GoogleSheets.tab_title(sheet_org_id, spreadsheet_id, gid(sheet_url)),
         :ok <- ensure_header(sheet_org_id, spreadsheet_id, tab) do
      {:ok, tab}
    end
  end

  @doc """
  Appends rows (maps keyed by column name) to the tab as raw values, so the sheet stores each
  one exactly as sent (no number parsing, no formulas). A write failure is logged and returned,
  never raised.
  """
  @spec append(non_neg_integer(), String.t(), String.t(), [map()]) :: :ok | {:error, any()}
  def append(_sheet_org_id, _sheet_url, _tab, []), do: :ok

  def append(sheet_org_id, sheet_url, tab, rows) do
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)

    case GoogleSheets.insert_row(
           sheet_org_id,
           spreadsheet_id,
           %{range: cell_range(tab, "A1"), data: Enum.map(rows, &to_values/1)},
           value_input_option: "RAW"
         ) do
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
    with {:ok, rows} <- GoogleSheets.read_sheet_data(sheet_org_id, export_url(sheet_url)) do
      case Enum.find(rows, &match?({:error, _reason}, &1)) do
        nil ->
          rows = for {:ok, row} <- rows, do: row
          with :ok <- validate_header(rows), do: {:ok, rows}

        {:error, reason} ->
          {:error, "The run sheet has an unreadable row: #{Glific.SafeLog.safe_inspect(reason)}"}
      end
    end
  end

  @spec validate_header([map()]) :: :ok | {:error, String.t()}
  defp validate_header([]), do: :ok

  defp validate_header([row | _rows]) do
    if Enum.sort(Map.keys(row)) == Enum.sort(@columns),
      do: :ok,
      else: {:error, "The run sheet's header row does not match the run sheet columns"}
  end

  @spec ensure_header(non_neg_integer(), String.t(), String.t()) :: :ok | {:error, any()}
  defp ensure_header(sheet_org_id, spreadsheet_id, tab) do
    case GoogleSheets.get_headers(sheet_org_id, spreadsheet_id, cell_range(tab, "1:1")) do
      {:ok, @columns} ->
        check_write_access(sheet_org_id, spreadsheet_id, tab)

      {:ok, _headers} ->
        {:error, "The sheet's header row does not match the run sheet columns"}

      {:error, @no_headers} ->
        write_header(sheet_org_id, spreadsheet_id, tab)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec write_header(non_neg_integer(), String.t(), String.t()) :: :ok | {:error, any()}
  defp write_header(sheet_org_id, spreadsheet_id, tab) do
    with {:ok, _response} <-
           GoogleSheets.insert_row(sheet_org_id, spreadsheet_id, %{
             range: cell_range(tab, "A1"),
             data: [@columns]
           }),
         do: :ok
  end

  @spec check_write_access(non_neg_integer(), String.t(), String.t()) :: :ok | {:error, any()}
  defp check_write_access(sheet_org_id, spreadsheet_id, tab) do
    with {:ok, _response} <-
           GoogleSheets.update_row(sheet_org_id, spreadsheet_id, %{
             range: cell_range(tab, "A1"),
             data: [@columns]
           }),
         do: :ok
  end

  @spec to_values(map()) :: [String.t()]
  defp to_values(row), do: Enum.map(@columns, &(row |> Map.get(&1, "") |> to_string()))

  @spec cell_range(String.t(), String.t()) :: String.t()
  defp cell_range(tab, cells), do: "'" <> String.replace(tab, "'", "''") <> "'!" <> cells

  @spec gid(String.t()) :: non_neg_integer()
  defp gid(sheet_url) do
    case Regex.run(~r/[#?&]gid=(\d+)/, sheet_url) do
      [_, gid] -> String.to_integer(gid)
      _ -> 0
    end
  end

  @spec export_url(String.t()) :: String.t()
  defp export_url(sheet_url) do
    "https://docs.google.com/spreadsheets/d/#{Sheets.extract_spreadsheet_id(sheet_url)}/export?format=csv&gid=#{gid(sheet_url)}"
  end
end
