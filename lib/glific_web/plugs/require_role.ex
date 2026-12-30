defmodule GlificWeb.Plugs.RequireRole do
  @moduledoc """
  Halts a REST request with 403 unless the signed-in user holds at least the given role.

  Uses the same hierarchy as the GraphQL `Authorize` middleware, so a REST endpoint and the
  GraphQL field behind the same screen agree on who may call them.

      plug GlificWeb.Plugs.RequireRole, :manager
  """
  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias GlificWeb.Schema.Middleware.Authorize

  @doc false
  @spec init(atom()) :: atom()
  def init(role), do: role

  @doc false
  @spec call(Plug.Conn.t(), atom()) :: Plug.Conn.t()
  def call(conn, role) do
    case conn.assigns[:current_user] do
      %{roles: roles} when is_list(roles) ->
        if Authorize.valid_role?(roles, role), do: conn, else: forbidden(conn)

      _ ->
        forbidden(conn)
    end
  end

  @spec forbidden(Plug.Conn.t()) :: Plug.Conn.t()
  defp forbidden(conn) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: %{code: 403, message: "Unauthorized"}})
    |> halt()
  end
end
