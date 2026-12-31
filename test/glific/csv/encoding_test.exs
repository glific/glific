defmodule Glific.CSV.EncodingTest do
  @moduledoc """
  Covers the UTF-8 gate every CSV upload path goes through, and BOM removal.
  """
  # One test swaps the :csv_download application env, which every URL import reads.
  use ExUnit.Case, async: false

  alias Glific.CSV.Encoding

  defmodule RecordingPlug do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, test_pid) do
      send(test_pid, {:request, conn.host})
      Plug.Conn.send_resp(conn, 200, "name,phone\nAsha,919900112255\n")
    end
  end

  @bom <<0xEF, 0xBB, 0xBF>>
  @body "question,answer\nq1,fee is 10 – 20 and he said “hi”\n"

  test "accepts UTF-8, with or without a BOM" do
    assert :ok == Encoding.validate(@body)
    assert :ok == Encoding.validate(@bom <> @body)
    assert :ok == Encoding.validate(String.split(@body, "\n"))
  end

  test "rejects Windows codepage bytes and reports the line" do
    cp1252 = <<"question,answer\nq1,fee is 10 ", 0x96, " 20\n">>

    assert {:error, message} = Encoding.validate(cp1252)
    assert message =~ "Line 2 is not valid UTF-8"
    assert message =~ "CSV UTF-8"
  end

  test "rejects UTF-16 with its own message" do
    utf16 = :unicode.characters_to_binary(@body, :utf8, {:utf16, :little})

    # UTF-16 of ascii is valid UTF-8, so only the NUL bytes give it away
    assert String.valid?(utf16)
    assert {:error, message} = Encoding.validate(utf16)
    assert message =~ "UTF-16 or UTF-32, not UTF-8"
  end

  test "strip_bom removes a leading BOM and leaves the rest of the line" do
    assert ["question,answer", "q1," <> @bom <> "a1"] ==
             [@bom <> "question,answer", "q1," <> @bom <> "a1"]
             |> Encoding.strip_bom()
             |> Enum.to_list()
  end

  describe "stream/1 with a url" do
    @blocked "The CSV URL must be a public http or https address."

    setup do
      test_pid = self()

      Req.Test.stub(Encoding, fn conn ->
        send(test_pid, {:csv_fetched, conn.host})
        Plug.Conn.send_resp(conn, 200, @body)
      end)

      :ok
    end

    test "downloads a csv from a public host" do
      assert {:ok, stream} = Encoding.stream(url: "https://example.com/contacts.csv")
      assert Enum.join(stream) == @body
      assert_received {:csv_fetched, "example.com"}
    end

    test "refuses internal and non-http urls without fetching them" do
      for url <- [
            "http://169.254.169.254/latest/meta-data",
            "http://127.0.0.1/contacts.csv",
            "http://[::1]/contacts.csv",
            "http://2130706433/contacts.csv",
            "http://0x7f.1/contacts.csv",
            "http://0177.0.0.1/contacts.csv",
            "http://0.0.0.0/contacts.csv",
            "http://[::ffff:127.0.0.1]/contacts.csv",
            "http://100.100.100.200/latest/meta-data",
            "http://192.0.2.10/contacts.csv",
            "http://[2001:db8::1]/contacts.csv",
            "http://internal.example/contacts.csv",
            "http://mixed.example/contacts.csv",
            "http://ipv6-internal.example/contacts.csv",
            "file:///etc/passwd",
            "not a url"
          ] do
        assert {:error, @blocked} == Encoding.stream(url: url), url
      end

      refute_received {:csv_fetched, _host}
    end

    test "reports a host that does not resolve as a failed download" do
      assert {:error, "Could not download the CSV from the given URL."} ==
               Encoding.stream(url: "http://missing.example/contacts.csv")

      refute_received {:csv_fetched, _host}
    end

    test "refuses a redirect to an internal address, host name or non-http scheme" do
      test_pid = self()

      for location <- [
            "http://169.254.169.254/latest/meta-data",
            "http://internal.example/contacts.csv",
            "file:///etc/passwd"
          ] do
        Req.Test.stub(Encoding, fn conn ->
          send(test_pid, {:csv_fetched, conn.host})

          conn
          |> Plug.Conn.put_resp_header("location", location)
          |> Plug.Conn.send_resp(302, "")
        end)

        assert {:error, @blocked} == Encoding.stream(url: "https://example.com/contacts.csv"),
               location

        assert_received {:csv_fetched, "example.com"}
        refute_received {:csv_fetched, _host}
      end
    end

    test "gives up after too many redirects" do
      Req.Test.stub(Encoding, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://example.com/again.csv")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert {:error, "Could not download the CSV from the given URL."} ==
               Encoding.stream(url: "https://example.com/contacts.csv")
    end

    test "reports a non-200 response as a failed download" do
      Req.Test.stub(Encoding, fn conn -> Plug.Conn.send_resp(conn, 404, "Not Found") end)

      assert {:error, "Could not download the CSV from the given URL."} ==
               Encoding.stream(url: "https://example.com/missing.csv")
    end
  end

  describe "stream/1 with a url through the real adapter" do
    setup do
      ref = make_ref()
      {:ok, _pid} = Plug.Cowboy.http(RecordingPlug, self(), port: 0, ref: ref)
      original = Application.get_env(:glific, :csv_download)

      on_exit(fn ->
        Plug.Cowboy.shutdown(ref)
        Application.put_env(:glific, :csv_download, original)
      end)

      %{port: :ranch.get_port(ref)}
    end

    test "refuses a host whose second lookup rebinds to an internal address", %{port: port} do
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

      Application.put_env(:glific, :csv_download, ssrf: [resolver: rebinding_resolver])

      assert {:error, "The CSV URL must be a public http or https address."} ==
               Encoding.stream(url: "http://csv.example:#{port}/contacts.csv")

      assert :counters.get(lookups, 1) == 2
      refute_received {:request, _host}
    end
  end
end
