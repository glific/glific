defmodule GlificWeb.Resolvers.Extensions do
  @moduledoc """
  Extensions Resolver which sits between the GraphQL schema and Glific Extensions API.
  """
  alias Glific.{Extensions.Extension, Repo}

  @doc """
  Get a specific extension by id
  """
  @spec extension(Absinthe.Resolution.t(), map(), %{context: map()}) ::
          {:ok, any} | {:error, any}
  def extension(_, %{id: id}, _) do
    with {:ok, extension} <-
           Repo.fetch_by(Extension, %{id: id}, skip_organization_id: true),
         do: {:ok, %{extension: extension}}
  end

  @doc false
  @spec get_organization_extension(Absinthe.Resolution.t(), map(), %{context: map()}) ::
          {:ok, any} | {:error, any}
  def get_organization_extension(_, %{client_id: client_id}, _) do
    with {:ok, extension} <-
           Repo.fetch_by(Extension, %{organization_id: client_id}, skip_organization_id: true),
         do: {:ok, %{extension: extension}}
  end
end
