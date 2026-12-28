defmodule Glific.PublicHttpTest do
  use ExUnit.Case, async: true

  alias Glific.PublicHttp

  defmodule EchoPlug do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, test_pid) do
      send(test_pid, {:request, conn.host, conn.request_path, conn.query_string})
      respond(conn, conn.request_path)
    end

    defp respond(conn, "/endless.csv") do
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce_while(Stream.repeatedly(fn -> "name,phone\n" end), conn, fn chunk, conn ->
        case Plug.Conn.chunk(conn, chunk) do
          {:ok, conn} -> {:cont, conn}
          {:error, _closed} -> {:halt, conn}
        end
      end)
    end

    defp respond(conn, "/slow.csv") do
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, "name,phone\n")
      Process.sleep(60)
      {:ok, conn} = Plug.Conn.chunk(conn, "Asha,919900112255\n")
      Process.sleep(60)
      conn
    end

    defp respond(conn, _path),
      do: Plug.Conn.send_resp(conn, 200, "name,phone\nAsha,919900112255\n")
  end

  setup do
    ref = make_ref()
    {:ok, _pid} = Plug.Cowboy.http(EchoPlug, self(), port: 0, ref: ref)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    %{port: :ranch.get_port(ref)}
  end

  defp resolver_for(addresses) do
    fn
      _host, :inet, _timeout -> {:ok, addresses}
      _host, :inet6, _timeout -> {:error, :nxdomain}
    end
  end

  defp get(url, adapter_options) do
    [url: url, retry: false, adapter: PublicHttp]
    |> Req.new()
    |> PublicHttp.put_options(adapter_options)
    |> Req.get()
  end

  test "request/2 skips TLS certificate checks unless the caller asks for them" do
    verify = fn adapter_options ->
      [url: "https://storage.googleapis.com/bucket/a.png"]
      |> PublicHttp.request(adapter_options)
      |> Req.Request.get_option(:public_http)
      |> Keyword.get_values(:verify)
    end

    assert verify.([]) == [:verify_none]
    assert verify.(verify: :verify_peer) == [:verify_peer]
  end

  test "connects to the checked address and keeps the original host name", %{port: port} do
    assert {:ok, %Req.Response{status: 200, body: "name,phone\nAsha,919900112255\n"}} =
             get("http://csv.example:#{port}/contacts.csv?sheet=1",
               resolver: resolver_for([{127, 0, 0, 1}]),
               address_check: fn _address -> true end
             )

    assert_received {:request, "csv.example", "/contacts.csv", "sheet=1"}
  end

  test "refuses a host that resolves to an internal address without connecting", %{port: port} do
    assert {:error, %ReqSSRF.BlockedError{reason: :reserved_address}} =
             get("http://csv.example:#{port}/contacts.csv",
               resolver: resolver_for([{127, 0, 0, 1}])
             )

    refute_received {:request, _host, _path, _query}
  end

  test "refuses a host when any of its addresses is internal", %{port: port} do
    assert {:error, %ReqSSRF.BlockedError{reason: :reserved_address}} =
             get("http://csv.example:#{port}/contacts.csv",
               resolver: resolver_for([{93, 184, 216, 34}, {10, 0, 0, 1}])
             )
  end

  test "refuses a host that does not resolve", %{port: port} do
    assert {:error, %ReqSSRF.BlockedError{reason: :unresolvable_host}} =
             get("http://csv.example:#{port}/contacts.csv", resolver: resolver_for([]))
  end

  test "refuses a non-http scheme or a missing host on its own", %{port: port} do
    for url <- ["ftp://csv.example:#{port}/contacts.csv", "http:///contacts.csv"] do
      assert {:error, %ReqSSRF.BlockedError{reason: reason}} =
               get(url, resolver: resolver_for([{127, 0, 0, 1}]), address_check: fn _ -> true end)

      assert reason in [:unsupported_scheme, :missing_host]
    end

    refute_received {:request, _host, _path, _query}
  end

  test "stops reading a body larger than the size limit", %{port: port} do
    assert {:error, %RuntimeError{message: "response body is larger than 1000 bytes"}} =
             get("http://csv.example:#{port}/endless.csv",
               resolver: resolver_for([{127, 0, 0, 1}]),
               address_check: fn _address -> true end,
               max_body_size: 1_000
             )
  end

  test "gives up when the whole response takes longer than the receive timeout", %{port: port} do
    assert {:error, %Mint.TransportError{reason: :timeout}} =
             get("http://csv.example:#{port}/slow.csv",
               resolver: resolver_for([{127, 0, 0, 1}]),
               address_check: fn _address -> true end,
               receive_timeout: 100
             )
  end

  test "checks the address it connects to, not an earlier lookup", %{port: port} do
    lookups = :counters.new(1, [:atomics])

    rebinding_resolver = fn
      _host, :inet6, _timeout ->
        {:error, :nxdomain}

      _host, :inet, _timeout ->
        :counters.add(lookups, 1, 1)

        if :counters.get(lookups, 1) == 1,
          do: {:ok, [{93, 184, 216, 34}]},
          else: {:ok, [{127, 0, 0, 1}]}
    end

    assert {:error, %ReqSSRF.BlockedError{reason: :reserved_address}} =
             [
               url: "http://csv.example:#{port}/contacts.csv",
               retry: false,
               adapter: PublicHttp
             ]
             |> Req.new()
             |> PublicHttp.put_options(resolver: rebinding_resolver)
             |> ReqSSRF.attach(resolver: rebinding_resolver)
             |> Req.get()

    assert :counters.get(lookups, 1) == 2
    refute_received {:request, _host, _path, _query}
  end

  test "gives each lookup the configured DNS timeout, 2s by default", %{port: port} do
    test_pid = self()

    resolver = fn _host, family, timeout ->
      send(test_pid, {:lookup, family, timeout})
      if family == :inet, do: {:ok, [{127, 0, 0, 1}]}, else: {:error, :nxdomain}
    end

    allow_all = fn _address -> true end
    url = "http://csv.example:#{port}/contacts.csv"

    assert {:ok, %Req.Response{status: 200}} =
             get(url, resolver: resolver, address_check: allow_all)

    assert_received {:lookup, :inet, 2_000}

    assert {:ok, %Req.Response{status: 200}} =
             get(url, resolver: resolver, address_check: allow_all, dns_timeout: 5_000)

    assert_received {:lookup, :inet, 5_000}
  end
end
