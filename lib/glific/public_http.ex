defmodule Glific.PublicHttp do
  @moduledoc """
  A Req adapter that resolves the host once, refuses unless every address it resolves to is
  public, and connects to one of those checked addresses. The connection never resolves the name
  again, so a DNS answer that changes after the check (DNS rebinding) cannot point the request at
  an internal host. TLS certificate checks, SNI and the `Host` header still use the real hostname.

  Only http and https are fetched. The response body is capped in size and the whole response
  must arrive before one deadline, so a slow or endless server cannot hold the caller or its memory.

  Each request opens and closes its own connection; there is no pool.

      Req.new(url: url, adapter: Glific.PublicHttp)
      |> Glific.PublicHttp.put_options(resolver: resolver)

  Options:

    * `:resolver` - mirrors `:inet.getaddrs/3` (defaults to it)
    * `:dns_timeout` - milliseconds each lookup may take (defaults to 2s)
    * `:address_check` - decides whether an address is allowed (defaults to
      `ReqSSRF.public_address?/1`)
    * `:max_body_size` - largest body in bytes (defaults to 20 MB)
    * `:receive_timeout` - milliseconds the whole response may take to arrive (defaults to 30s)
    * `:verify` - `:verify_peer` checks the server's TLS certificate, `:verify_none` skips that
      check (defaults to `:verify_peer`). The address check runs either way.

  ReqSSRF's `:deny` ranges are not applied at connect time, since nothing sets them yet. If they
  are ever needed, pass an `:address_check` that also refuses them, so the connect-time check
  stays in step with the `ReqSSRF` step.
  """

  @connect_timeout 10_000
  @dns_timeout 2_000
  @receive_timeout 30_000
  @max_body_size 20_000_000

  @doc """
  Builds a Req request for a URL that a user chose. `ReqSSRF` checks the URL and every redirect
  hop, and this adapter connects only to the public address it checked. TLS certificates are not
  verified, as with the global Tesla config, unless `adapter_options` sets `verify: :verify_peer`.
  `config :glific, :public_http` can add `:req` and
  `:ssrf` options, which tests use for a `Req.Test` plug and an offline resolver.

      [url: url, max_redirects: 5]
      |> Glific.PublicHttp.request(max_body_size: 110_000_000)
      |> Req.get()
  """
  @spec request(Keyword.t(), Keyword.t()) :: Req.Request.t()
  def request(req_options, adapter_options \\ []) do
    config = Application.get_env(:glific, :public_http, [])
    ssrf_options = Keyword.get(config, :ssrf, [])

    [adapter: __MODULE__, decode_body: false, retry: false]
    |> Keyword.merge(req_options)
    |> Keyword.merge(Keyword.get(config, :req, []))
    |> Req.new()
    |> put_options(
      Keyword.merge([verify: :verify_none], adapter_options) ++
        Keyword.take(ssrf_options, [:resolver])
    )
    |> ReqSSRF.attach(ssrf_options)
  end

  @doc "Sets the adapter's options on `request`."
  @spec put_options(Req.Request.t(), Keyword.t()) :: Req.Request.t()
  def put_options(request, opts) do
    request
    |> Req.Request.register_options([:public_http])
    |> Req.Request.merge_options(public_http: opts)
  end

  @doc "Runs `request` over a connection to a checked public address of its host."
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(request) do
    opts = Req.Request.get_option(request, :public_http, [])
    resolver = Keyword.get(opts, :resolver, &:inet.getaddrs/3)
    address_check = Keyword.get(opts, :address_check, &ReqSSRF.public_address?/1)

    with {:ok, transport} <- transport(request.url),
         {:ok, address} <-
           checked_address(request.url.host, resolver, address_check, dns_timeout(opts)),
         {:ok, response} <- fetch(request, transport, address, opts) do
      {request, response}
    else
      {:error, {:blocked, reason}} ->
        {request, %ReqSSRF.BlockedError{url: request.url, reason: reason}}

      {:error, exception} ->
        {request, exception}
    end
  end

  @spec transport(URI.t()) :: {:ok, :http | :https} | {:error, {:blocked, atom()}}
  defp transport(%URI{host: host}) when host in [nil, ""], do: {:error, {:blocked, :missing_host}}
  defp transport(%URI{scheme: "http"}), do: {:ok, :http}
  defp transport(%URI{scheme: "https"}), do: {:ok, :https}
  defp transport(_url), do: {:error, {:blocked, :unsupported_scheme}}

  @spec dns_timeout(Keyword.t()) :: timeout()
  defp dns_timeout(opts), do: Keyword.get(opts, :dns_timeout, @dns_timeout)

  @spec checked_address(String.t(), fun(), fun(), timeout()) ::
          {:ok, :inet.ip_address()} | {:error, {:blocked, atom()}}
  defp checked_address(host, resolver, address_check, timeout) do
    case resolve(host, resolver, timeout) do
      [] ->
        {:error, {:blocked, :unresolvable_host}}

      [first | _] = addresses ->
        if Enum.all?(addresses, address_check),
          do: {:ok, Enum.find(addresses, first, &(tuple_size(&1) == 4))},
          else: {:error, {:blocked, :reserved_address}}
    end
  end

  @spec resolve(String.t(), fun(), timeout()) :: [:inet.ip_address()]
  defp resolve(host, resolver, timeout) do
    host = String.to_charlist(host)

    case :inet.parse_address(host) do
      {:ok, address} ->
        [address]

      {:error, _} ->
        Enum.flat_map([:inet, :inet6], fn family ->
          case resolver.(host, family, timeout) do
            {:ok, addresses} -> addresses
            {:error, _} -> []
          end
        end)
    end
  end

  @spec fetch(Req.Request.t(), :http | :https, :inet.ip_address(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  defp fetch(%Req.Request{url: %URI{host: host, port: port}} = request, transport, address, opts) do
    connect_opts = [
      hostname: host,
      mode: :passive,
      transport_opts: transport_opts(transport, Keyword.get(opts, :verify, :verify_peer))
    ]

    with {:ok, conn} <- Mint.HTTP1.connect(transport, address, port, connect_opts) do
      try do
        send_and_receive(conn, request, opts)
      after
        Mint.HTTP1.close(conn)
      end
    end
  end

  # Same TLS 1.3 handshake workaround as the Hackney config; gen_tcp rejects the option.
  @spec transport_opts(:http | :https, :verify_peer | :verify_none) :: Keyword.t()
  defp transport_opts(:http, _verify), do: [timeout: @connect_timeout]

  defp transport_opts(:https, verify),
    do: [timeout: @connect_timeout, middlebox_comp_mode: false, verify: verify]

  @spec send_and_receive(Mint.HTTP1.t(), Req.Request.t(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  defp send_and_receive(conn, request, opts) do
    method = request.method |> Atom.to_string() |> String.upcase()
    headers = Req.Fields.get_list(request.headers)
    target = request_target(request.url)
    deadline = now() + Keyword.get(opts, :receive_timeout, @receive_timeout)
    limit = Keyword.get(opts, :max_body_size, @max_body_size)
    acc = %{status: nil, headers: [], body: [], size: 0, limit: limit}

    case Mint.HTTP1.request(conn, method, target, headers, request.body) do
      {:ok, conn, ref} -> receive_response(conn, ref, acc, deadline)
      {:error, _conn, error} -> {:error, error}
    end
  end

  @spec receive_response(Mint.HTTP1.t(), Mint.Types.request_ref(), map(), integer()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  defp receive_response(conn, ref, acc, deadline) do
    with {:ok, timeout} <- remaining(deadline),
         {:ok, conn, responses} <- Mint.HTTP1.recv(conn, 0, timeout) do
      case Enum.reduce(responses, acc, &collect(&1, ref, &2)) do
        {:done, acc} ->
          {:ok,
           Req.Response.new(
             status: acc.status,
             headers: acc.headers,
             body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
           )}

        {:error, _reason} = error ->
          error

        acc ->
          receive_response(conn, ref, acc, deadline)
      end
    else
      {:error, _conn, error, _responses} -> {:error, error}
      {:error, _reason} = error -> error
    end
  end

  @spec remaining(integer()) :: {:ok, non_neg_integer()} | {:error, Mint.TransportError.t()}
  defp remaining(deadline) do
    case deadline - now() do
      timeout when timeout > 0 -> {:ok, timeout}
      _ -> {:error, %Mint.TransportError{reason: :timeout}}
    end
  end

  @spec now() :: integer()
  defp now, do: System.monotonic_time(:millisecond)

  @spec collect(tuple(), Mint.Types.request_ref(), map() | {:done, map()} | {:error, term()}) ::
          map() | {:done, map()} | {:error, term()}
  defp collect(_response, _ref, {:done, _acc} = done), do: done
  defp collect(_response, _ref, {:error, _reason} = error), do: error
  defp collect({:status, ref, status}, ref, acc), do: %{acc | status: status}
  defp collect({:headers, ref, headers}, ref, acc), do: %{acc | headers: acc.headers ++ headers}

  defp collect({:data, ref, data}, ref, acc) do
    size = acc.size + byte_size(data)

    if size > acc.limit,
      do: {:error, RuntimeError.exception("response body is larger than #{acc.limit} bytes")},
      else: %{acc | body: [data | acc.body], size: size}
  end

  defp collect({:done, ref}, ref, acc), do: {:done, acc}
  defp collect(_response, _ref, acc), do: acc

  @spec request_target(URI.t()) :: String.t()
  defp request_target(%URI{path: path, query: nil}), do: path || "/"
  defp request_target(%URI{path: path, query: query}), do: "#{path || "/"}?#{query}"
end
