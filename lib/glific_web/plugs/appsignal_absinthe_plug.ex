defmodule GlificWeb.Plugs.AppsignalAbsinthePlug do
  @moduledoc false

  @doc false
  def init(opts), do: opts

  @paths ["/api", "/api/"]

  @doc false
  def call(%Plug.Conn{request_path: path, method: "POST"} = conn, _opts) when path in @paths do
    Appsignal.Plug.put_name(conn, "GraphQL: /api")
  end

  @doc false
  def call(conn, _), do: conn
end
