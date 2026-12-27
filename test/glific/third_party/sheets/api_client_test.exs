defmodule Glific.Sheets.ApiClientTest do
  @moduledoc """
  Covers the public CSV download: rows are parsed, internal addresses are refused, and every
  download is reported as the Tesla stop event that AppSignal metrics are built from.
  """
  # Attaches a global telemetry handler.
  use ExUnit.Case, async: false

  alias Glific.Sheets.ApiClient

  @url "https://docs.google.com/spreadsheets/d/abc/export?format=csv"

  setup do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:tesla, :request, :stop],
      fn _event, measurement, metadata, _config ->
        send(test_pid, {:tesla_stop, measurement, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  test "parses the CSV and reports the download with the Google Sheets tags" do
    Glific.PublicHttpStub.respond(200, "Key,Value\r\nk1,v1")

    assert [ok: %{"Key" => "k1", "Value" => "v1"}] =
             ApiClient.get_csv_content(url: @url) |> Enum.to_list()

    assert_received {:tesla_stop, %{duration: duration}, metadata}
    assert is_integer(duration)
    assert %{provider: "google_sheets", sampling_scale: 10} = metadata
    assert %Tesla.Env{method: :get, url: @url, status: 200} = metadata.env
    refute Map.has_key?(metadata, :error)
  end

  test "reports an error status so it is counted as a failed download" do
    Glific.PublicHttpStub.respond(503, "")

    ApiClient.get_csv_content(url: @url) |> Enum.to_list()

    assert_received {:tesla_stop, _measurement, %{env: %Tesla.Env{status: 503}}}
  end

  describe "retries" do
    setup do
      original = Application.get_env(:glific, :public_http)
      attempts = :counters.new(1, [:atomics])

      counting_resolver = fn host, family, timeout ->
        if family == :inet, do: :counters.add(attempts, 1, 1)
        Glific.DnsResolverStub.getaddrs(host, family, timeout)
      end

      Application.put_env(:glific, :public_http,
        req: [plug: {Req.Test, Glific.PinnedAdapter}, retry_delay: 0],
        ssrf: [resolver: counting_resolver]
      )

      on_exit(fn -> Application.put_env(:glific, :public_http, original) end)
      %{attempts: attempts}
    end

    defp stub_failing_first(failure) do
      calls = :counters.new(1, [:atomics])

      Req.Test.stub(Glific.PinnedAdapter, fn conn ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 1,
          do: failure.(conn),
          else: Plug.Conn.send_resp(conn, 200, "Key,Value\r\nk1,v1")
      end)
    end

    test "retries a 503 and then reads the sheet", %{attempts: attempts} do
      stub_failing_first(&Plug.Conn.send_resp(&1, 503, ""))

      assert [ok: %{"Key" => "k1"}] = ApiClient.get_csv_content(url: @url) |> Enum.to_list()
      assert :counters.get(attempts, 1) == 2
    end

    test "retries a timeout and then reads the sheet", %{attempts: attempts} do
      stub_failing_first(&Req.Test.transport_error(&1, :timeout))

      assert [ok: %{"Key" => "k1"}] = ApiClient.get_csv_content(url: @url) |> Enum.to_list()
      assert :counters.get(attempts, 1) == 2
    end

    test "does not retry a failed DNS lookup, a refused internal address or a 404", %{
      attempts: attempts
    } do
      assert_raise MatchError, fn ->
        ApiClient.get_csv_content(url: "https://missing.example/export.csv")
      end

      assert :counters.get(attempts, 1) == 1

      assert_raise MatchError, fn ->
        ApiClient.get_csv_content(url: "https://internal.example/export.csv")
      end

      assert :counters.get(attempts, 1) == 2

      Glific.PublicHttpStub.respond(404, "")
      ApiClient.get_csv_content(url: @url) |> Enum.to_list()
      assert :counters.get(attempts, 1) == 3
    end
  end

  test "refuses an export that redirects to an internal address and reports the reason" do
    Req.Test.stub(Glific.PinnedAdapter, fn
      %{host: "docs.google.com"} = conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://169.254.169.254/latest/meta-data/")
        |> Plug.Conn.send_resp(302, "")

      _conn ->
        flunk("the internal redirect target was fetched")
    end)

    assert_raise MatchError, fn -> ApiClient.get_csv_content(url: @url) end

    assert_received {:tesla_stop, _measurement,
                     %{env: %Tesla.Env{status: nil}, error: :reserved_address}}
  end
end
