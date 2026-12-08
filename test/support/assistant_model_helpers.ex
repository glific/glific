defmodule Glific.AssistantModelHelpers do
  @moduledoc false

  @models [
    %{provider: "openai", model_name: "gpt-4o", config: %{temperature: %{}}},
    %{provider: "openai", model_name: "gpt-4.1", config: %{temperature: %{}}},
    %{provider: "openai", model_name: "gpt-6-luna", config: %{effort: %{}, summary: %{}}}
  ]

  @doc """
  Mocks Kaapi's model catalog and config version endpoint plus the Google Sheets API.

  Each posted Kaapi body reaches the calling process as `{:kaapi_body, map}` and each sheet
  append as `{:sheet_append, values}`. Options: `:post_status` (Kaapi version call status),
  `:failing_uuids` (Kaapi config ids whose version call fails), `:sheet_values` (what the sheet
  holds, header row first; empty when omitted), `:sheets` (the spreadsheet's tab properties) and
  `:sheet_write_status` (append) and `:sheet_update_status` (header rewrite). Each sheet read or append reaches the caller as `{:sheet_range, range}`.
  """
  @spec mock_apis(keyword()) :: :ok
  def mock_apis(opts \\ []) do
    Cachex.del(:glific_cache, {:global, {:kaapi_models, "openai"}})
    test_pid = self()

    Tesla.Mock.mock(fn %{url: url} = env ->
      if String.contains?(url, "sheets.googleapis.com"),
        do: sheets_response(env, opts, test_pid),
        else: kaapi_response(env, opts, test_pid)
    end)
  end

  defp kaapi_response(%{method: :get}, _opts, _test_pid),
    do: %Tesla.Env{status: 200, body: %{data: %{data: @models}}}

  defp kaapi_response(%{method: :post, url: url, body: body}, opts, test_pid) do
    failing? =
      Keyword.get(opts, :post_status, 200) != 200 or
        Enum.any?(Keyword.get(opts, :failing_uuids, []), &String.contains?(url, &1))

    if failing? do
      %Tesla.Env{
        status: failing_status(Keyword.get(opts, :post_status, 400)),
        body: %{error: "kaapi rejected the version"}
      }
    else
      send(test_pid, {:kaapi_body, Jason.decode!(body)})
      %Tesla.Env{status: 200, body: %{data: %{id: "kaapi-config-version", version: 7}}}
    end
  end

  defp failing_status(200), do: 400
  defp failing_status(status), do: status

  defp sheets_response(%{method: :post, url: url, body: body, query: query}, opts, test_pid) do
    send(test_pid, {:sheet_range, sheet_range(url)})

    case Keyword.get(opts, :sheet_write_status, 200) do
      200 ->
        send(test_pid, {:sheet_append, Jason.decode!(body)["values"]})
        send(test_pid, {:sheet_value_input_option, query[:valueInputOption]})
        %Tesla.Env{status: 200, body: Jason.encode!(%{updates: %{updatedRows: 1}})}

      status ->
        %Tesla.Env{status: status, body: Jason.encode!(%{error: %{message: "denied"}})}
    end
  end

  defp sheets_response(%{method: :put, url: url}, opts, test_pid) do
    send(test_pid, {:sheet_range, sheet_range(url)})

    case Keyword.get(opts, :sheet_update_status, 200) do
      200 -> %Tesla.Env{status: 200, body: Jason.encode!(%{updatedRows: 1})}
      status -> %Tesla.Env{status: status, body: Jason.encode!(%{error: %{message: "denied"}})}
    end
  end

  defp sheets_response(%{method: :get, url: url}, opts, test_pid) do
    values = Keyword.get(opts, :sheet_values)
    default_tabs = [%{sheetId: 0, title: "Sheet1", index: 0}]
    if String.contains?(url, "/values/"), do: send(test_pid, {:sheet_range, sheet_range(url)})

    body =
      cond do
        String.contains?(url, "ZZ") ->
          %{values: values}

        String.contains?(url, "/values/") ->
          %{values: if(values in [nil, []], do: nil, else: [hd(values)])}

        true ->
          %{sheets: Enum.map(Keyword.get(opts, :sheets, default_tabs), &%{properties: &1})}
      end

    %Tesla.Env{status: 200, body: Jason.encode!(body)}
  end

  defp sheet_range(url) do
    url
    |> URI.decode()
    |> String.replace(~r{^.*/values/}, "")
    |> String.replace(~r{:append.*$}, "")
    |> String.replace(~r{\?.*$}, "")
  end

  @doc "Every row appended to the mocked sheet so far, header row first."
  @spec appended_sheet_rows() :: [[String.t()]]
  def appended_sheet_rows, do: collect_sheet_rows([])

  @spec collect_sheet_rows([[String.t()]]) :: [[String.t()]]
  defp collect_sheet_rows(rows) do
    receive do
      {:sheet_append, values} -> collect_sheet_rows(rows ++ values)
    after
      0 -> rows
    end
  end
end
