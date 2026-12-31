defmodule Glific.DnsResolverStub do
  @moduledoc """
  Offline stand-in for `:inet.getaddrs/3`, so tests that import from a URL never do a real DNS
  lookup. `localhost` and `internal.example` resolve to internal addresses, `mixed.example` to
  one public and one internal address, `ipv6-internal.example` to a public IPv4 and an internal
  IPv6 address, `missing.example` to nothing; every other host resolves to a public address.
  """

  @doc "Resolves `host` to fixed addresses without touching the network."
  @spec getaddrs(charlist(), :inet | :inet6, timeout()) ::
          {:ok, [:inet.ip_address()]} | {:error, atom()}
  def getaddrs(~c"localhost", :inet, _timeout), do: {:ok, [{127, 0, 0, 1}]}
  def getaddrs(~c"internal.example", :inet, _timeout), do: {:ok, [{10, 0, 0, 1}]}
  def getaddrs(~c"mixed.example", :inet, _timeout), do: {:ok, [{93, 184, 216, 34}, {10, 0, 0, 1}]}

  def getaddrs(~c"ipv6-internal.example", :inet6, _timeout),
    do: {:ok, [{0xFD00, 0, 0, 0, 0, 0, 0, 1}]}

  def getaddrs(~c"missing.example", _family, _timeout), do: {:error, :nxdomain}
  def getaddrs(_host, :inet, _timeout), do: {:ok, [{93, 184, 216, 34}]}
  def getaddrs(_host, :inet6, _timeout), do: {:error, :nxdomain}
end
