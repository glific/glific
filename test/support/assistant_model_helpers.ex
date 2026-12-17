defmodule Glific.AssistantModelHelpers do
  @moduledoc false

  alias Glific.Scripts.MigrateAssistantModel

  @models [
    %{provider: "openai", model_name: "gpt-4o", config: %{temperature: %{}}},
    %{provider: "openai", model_name: "gpt-4.1", config: %{temperature: %{}}},
    %{provider: "openai", model_name: "gpt-5", config: %{effort: %{}, summary: %{}}},
    %{provider: "openai", model_name: "gpt-5.6-luna", config: %{effort: %{}, summary: %{}}},
    %{provider: "openai", model_name: "gpt-6-luna", config: %{effort: %{}, summary: %{}}},
    %{provider: "openai", model_name: "gpt-6.1-sol", config: %{effort: %{}, summary: %{}}}
  ]

  @status_column 12

  @doc """
  Mocks Kaapi's model catalog and config version endpoint plus the Google Sheets API.

  Each posted Kaapi body reaches the calling process as `{:kaapi_body, map}` and each sheet
  append as `{:sheet_append, values}`. Options: `:post_status` (Kaapi version call status),
  `:failing_uuids` (Kaapi config ids whose version call fails), `:raise_uuids` (ids whose call
  raises), `:sheet_values` (what the sheet holds, header row first; just the journal header when omitted, empty when nil) and
  `:sheet_fail_status` (appends of a row with this status answer 500) `:models` (the Kaapi model catalog) and `:before_kaapi_post`
  (a zero-arity function run before each Kaapi version call answers).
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

  defp kaapi_response(%{method: :get}, opts, _test_pid),
    do: %Tesla.Env{status: 200, body: %{data: %{data: Keyword.get(opts, :models, @models)}}}

  defp kaapi_response(%{method: :post, url: url, body: body}, opts, test_pid) do
    Keyword.get(opts, :before_kaapi_post, fn -> :ok end).()

    if Enum.any?(Keyword.get(opts, :raise_uuids, []), &String.contains?(url, &1)),
      do: raise("kaapi exploded")

    if Keyword.get(opts, :post_status, 200) != 200 or
         Enum.any?(Keyword.get(opts, :failing_uuids, []), &String.contains?(url, &1)) do
      %Tesla.Env{
        status: Keyword.get(opts, :post_status, 400),
        body: %{error: "kaapi rejected the version"}
      }
    else
      send(test_pid, {:kaapi_body, Jason.decode!(body)})
      %Tesla.Env{status: 200, body: %{data: %{id: "kaapi-config-version", version: 7}}}
    end
  end

  defp sheets_response(%{method: :post, body: body, query: query}, opts, test_pid) do
    [row] = Jason.decode!(body)["values"]

    if Enum.at(row, @status_column) == Keyword.get(opts, :sheet_fail_status) do
      %Tesla.Env{status: 500, body: Jason.encode!(%{error: %{message: "denied"}})}
    else
      send(test_pid, {:sheet_append, [row]})
      send(test_pid, {:sheet_value_input_option, query[:valueInputOption]})
      %Tesla.Env{status: 200, body: Jason.encode!(%{updates: %{updatedRows: 1}})}
    end
  end

  defp sheets_response(%{method: :get, url: url}, opts, _test_pid) do
    values = Keyword.get(opts, :sheet_values, [MigrateAssistantModel.columns()])

    body =
      cond do
        String.ends_with?(url, "1:1") or String.ends_with?(url, "1%3A1") ->
          %{values: values && [hd(values)]}

        String.contains?(url, "/values/") ->
          %{values: values}

        true ->
          %{sheets: [%{properties: %{sheetId: 0, title: "Sheet1", index: 0}}]}
      end

    %Tesla.Env{status: 200, body: Jason.encode!(body)}
  end

  @doc "Seeds the cached Kaapi model catalog so model validation makes no HTTP call."
  @spec cache_models([String.t()]) :: :ok
  def cache_models(model_names) do
    models = Enum.map(model_names, &%{provider: "openai", model_name: &1, config: %{}})
    {:ok, true} = Glific.Caches.put_global({:kaapi_models, "openai"}, models, 1)
    :ok
  end

  @doc "Every row appended to the mocked sheet so far."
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
