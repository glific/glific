defmodule GlificWeb.Resolvers.Wrapped do
  @moduledoc """
  Wrapped Resolver which sits between the GraphQL schema and the Glific Wrapped context.
  """

  alias Glific.{Partners, Wrapped}

  @first_year 2020

  @doc """
  Get the stored year in review for the current user's organization, or nil before it's computed
  """
  @spec wrapped(Absinthe.Resolution.t(), map(), %{context: map()}) ::
          {:ok, map() | nil} | {:error, String.t()}
  def wrapped(_, args, %{context: %{current_user: user}}) do
    current_year =
      user.organization_id
      |> Partners.organization_timezone()
      |> Timex.now()
      |> Map.get(:year)

    year = args[:year] || current_year

    if year in @first_year..current_year do
      {:ok, Wrapped.get(user.organization_id, year)}
    else
      {:error, "Year must be between #{@first_year} and #{current_year}"}
    end
  end
end
