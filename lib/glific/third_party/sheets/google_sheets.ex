defmodule Glific.Sheets.GoogleSheets do
  @moduledoc """
  Glific Google sheet API layer
  """

  require Logger

  alias Glific.Partners
  import Glific.SafeLog
  alias Glific.Sheets
  alias Glific.Sheets.ApiClient

  alias GoogleApi.Sheets.V4.{
    Api.Spreadsheets,
    Connection
  }

  @scopes [
    "https://www.googleapis.com/auth/drive",
    "https://www.googleapis.com/auth/drive.file",
    "https://www.googleapis.com/auth/drive.readonly",
    "https://www.googleapis.com/auth/spreadsheets",
    "https://www.googleapis.com/auth/spreadsheets.readonly"
  ]

  @doc """
  Get headers (first row) from the spreadsheet.
  """
  @spec get_headers(non_neg_integer(), String.t()) :: {:ok, list(String.t())} | {:error, any()}
  def get_headers(org_id, spreadsheet_id) do
    with {:ok, %{conn: conn}} <- fetch_credentials(org_id) do
      case Spreadsheets.sheets_spreadsheets_values_get(conn, spreadsheet_id, "1:1") do
        {:ok, %{values: [headers | _]}} when is_list(headers) ->
          {:ok, headers}

        {:ok, %{values: nil}} ->
          {:error, "No headers found in the spreadsheet"}

        {:ok, _} ->
          {:error, "Invalid header format in the spreadsheet"}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Get the values of `range` from the spreadsheet; an unqualified range reads its first tab.
  """
  @spec get_values(non_neg_integer(), String.t(), String.t()) ::
          {:ok, list(list(String.t()))} | {:error, any()}
  def get_values(org_id, spreadsheet_id, range) do
    with {:ok, %{conn: conn}} <- fetch_credentials(org_id),
         {:ok, response} <-
           Spreadsheets.sheets_spreadsheets_values_get(conn, spreadsheet_id, range) do
      {:ok, response.values || []}
    end
  end

  @doc """
  Insert new row to the spreadsheet; `value_input_option: "RAW"` stores values exactly as sent.
  """
  @spec insert_row(non_neg_integer(), String.t(), map(), keyword()) ::
          {:ok, any()} | {:error, any()}
  def insert_row(org_id, spreadsheet_id, %{range: range, data: data} = _params, opts \\ []) do
    with {:ok, %{conn: conn}} <- fetch_credentials(org_id) do
      Glific.Metrics.increment("Sheets Write", org_id)

      params = [
        valueInputOption: Keyword.get(opts, :value_input_option, "USER_ENTERED"),
        # The default, OVERWRITE, lets concurrent appends land on the same row and replace each other.
        insertDataOption: "INSERT_ROWS",
        body: %{majorDimension: "ROWS", values: data}
      ]

      case Spreadsheets.sheets_spreadsheets_values_append(conn, spreadsheet_id, range, params) do
        {:ok, result} ->
          {:ok, result}

        {:error, %Tesla.Env{status: 403, body: body} = reason} ->
          if sheets_api_disabled?(body) do
            Glific.log_error(
              "Google Sheets API is not enabled for organization #{org_id}. Enable it in the GCP console at https://console.developers.google.com/apis/api/sheets.googleapis.com/overview?project=<project-id> then retry."
            )

            {:error, reason}
          else
            message =
              "Google Sheets API write failed for organization #{org_id}, spreadsheet #{spreadsheet_id}: #{safe_inspect(reason)}"

            Glific.log_error(message)
            {:error, reason}
          end

        {:error, reason} ->
          message =
            "Google Sheets API write failed for organization #{org_id}, spreadsheet #{spreadsheet_id}: #{safe_inspect(reason)}"

          Glific.log_error(message)
          {:error, reason}
      end
    end
  end

  @spec sheets_api_disabled?(any()) :: boolean()
  defp sheets_api_disabled?(body) when is_binary(body) do
    disabled? =
      body
      |> String.downcase()
      |> String.contains?(["has not been used in project", "it is disabled"])

    if disabled? do
      true
    else
      case Jason.decode(body) do
        {:ok, decoded_body} -> sheets_api_disabled?(decoded_body)
        {:error, _} -> false
      end
    end
  end

  defp sheets_api_disabled?(%{"error" => %{"message" => message}}) when is_binary(message) do
    message
    |> String.downcase()
    |> String.contains?(["has not been used in project", "it is disabled"])
  end

  defp sheets_api_disabled?(_body), do: false

  @doc false
  @spec fetch_credentials(non_neg_integer) :: nil | {:ok, any} | {:error, any}
  def fetch_credentials(organization_id) do
    organization = Partners.organization(organization_id)

    organization.services["google_sheets"]
    |> case do
      nil ->
        {:error, "Google API is not active"}

      credentials ->
        decode_credential(credentials, organization_id)
    end
  end

  @doc """
  Decoding the credential for google sheets
  """
  @spec decode_credential(map(), non_neg_integer) :: {:ok, any} | {:error, any}
  def decode_credential(credentials, organization_id) do
    case Jason.decode(credentials.secrets["service_account"]) do
      {:ok, _service_account} ->
        token = Partners.get_goth_token(organization_id, "google_sheets", scopes: @scopes)

        if is_nil(token),
          do: {:error, "Error fetching token with Service Account JSON"},
          else: {:ok, %{conn: build_conn(token.token, organization_id)}}

      {:error, _error} ->
        {:error, "Invalid Service Account JSON"}
    end
  end

  @doc """
  Read all rows from the spreadsheet.
  Tries authenticated access first; falls back to public CSV export if credentials
  are unavailable or the API call fails.
  Returns a list of `{:ok, map()}` rows where each map has header names as keys.
  """
  @spec read_sheet_data(non_neg_integer(), String.t()) ::
          {:ok, list({:ok, map()})} | {:error, any()}
  def read_sheet_data(org_id, sheet_url) do
    spreadsheet_id = Sheets.extract_spreadsheet_id(sheet_url)
    gid = extract_gid(sheet_url)

    with {:ok, %{conn: conn}} <- fetch_credentials(org_id),
         {:ok, sheet_name} <- find_sheet_name(conn, spreadsheet_id, gid),
         range = "'#{sheet_name}'!A:ZZ",
         {:ok, %{values: values}} when not is_nil(values) <-
           Spreadsheets.sheets_spreadsheets_values_get(conn, spreadsheet_id, range),
         {:ok, rows} <- convert_rows_to_csv_format(values) do
      {:ok, rows}
    else
      {:error, "Google API is not active"} ->
        {:ok, ApiClient.get_csv_content(url: sheet_url) |> Enum.to_list()}

      {:ok, %{values: nil}} ->
        {:ok, []}

      {:error, reason} ->
        Logger.warning("Google Sheets API read failed for #{sheet_url}: #{safe_inspect(reason)}")

        {:error, reason}
    end
  end

  @spec extract_gid(String.t()) :: non_neg_integer()
  defp extract_gid(sheet_url) do
    case Regex.run(~r/[#?&]gid=(\d+)/, sheet_url) do
      [_, gid] -> String.to_integer(gid)
      _ -> 0
    end
  end

  @spec find_sheet_name(Tesla.Client.t(), String.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp find_sheet_name(conn, spreadsheet_id, gid) do
    case Spreadsheets.sheets_spreadsheets_get(conn, spreadsheet_id) do
      {:ok, %{sheets: sheets}} when is_list(sheets) ->
        case Enum.find(sheets, fn s -> s.properties.sheetId == gid end) do
          nil -> {:error, "Sheet with gid #{gid} not found"}
          sheet -> {:ok, sheet.properties.title}
        end

      _ ->
        {:error, "Failed to fetch spreadsheet metadata"}
    end
  end

  @spec build_conn(String.t(), non_neg_integer()) :: Tesla.Client.t()
  defp build_conn(token, organization_id) do
    # The organization's own service account makes these calls, so Google's rate limit is its quota
    telemetry_metadata = %{
      provider: "google_sheets_api",
      quota: :organization,
      organization_id: organization_id,
      url_template: &url_template/1
    }

    extra = [
      {Tesla.Middleware.Opts, [recv_timeout: 10_000]},
      {Tesla.Middleware.Telemetry, metadata: telemetry_metadata}
      | Glific.get_tesla_retry_middleware()
    ]

    Tesla.client(extra ++ Tesla.Client.middleware(Connection.new(token)))
  end

  # The Google client fills in the spreadsheet id and range (both percent-encoded, so neither holds
  # a "/" or ":") before the request reaches Tesla, so the template is rebuilt from the URL.
  @spec url_template(String.t()) :: String.t()
  defp url_template(url) do
    url
    |> String.replace(~r{/spreadsheets/[^/:]+}, "/spreadsheets/:id")
    |> String.replace(~r{/values/[^/:]+}, "/values/:range")
  end

  @doc """
  Converts the Google Sheets API response (list of lists) into the
  `{:ok, map}` format expected by `run_sync_transaction/3`.
  The first list is treated as headers; subsequent lists are data rows.

  ## Examples

      iex> convert_rows_to_csv_format([["key", "age"], ["1", "22"]])
      {:ok, [{:ok, %{"key" => "1", "age" => "22"}}]}

  """
  @spec convert_rows_to_csv_format(list(list(String.t()))) ::
          {:ok, list({:ok, map()})} | {:error, String.t()}
  def convert_rows_to_csv_format([]), do: {:ok, []}

  def convert_rows_to_csv_format([headers | rows]) do
    trimmed_headers = Enum.map(headers, &String.trim/1)

    if Enum.any?(trimmed_headers, &(&1 == "")) or
         length(trimmed_headers) != length(Enum.uniq(trimmed_headers)) do
      {:error, "Repeated or missing headers"}
    else
      rows =
        Enum.map(rows, fn row ->
          padded_row =
            row
            |> Enum.map(&String.trim/1)
            |> then(&(&1 ++ List.duplicate("", max(0, length(trimmed_headers) - length(&1)))))

          row_map = trimmed_headers |> Enum.zip(padded_row) |> Map.new()
          {:ok, row_map}
        end)

      {:ok, rows}
    end
  end
end
