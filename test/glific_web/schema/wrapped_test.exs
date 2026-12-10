defmodule GlificWeb.Schema.WrappedTest do
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  alias Glific.{Fixtures, Partners, Stats, Wrapped}

  load_gql(:get, GlificWeb.Schema, "assets/gql/wrapped/get.gql")

  setup do
    {:ok, _stat} =
      Stats.create_stat(%{
        organization_id: 1,
        period: "day",
        date: ~D[2025-07-01],
        messages: 300,
        inbound: 100,
        outbound: 200
      })

    {:ok, _wrapped} = Wrapped.store(1, 2025)
    :ok
  end

  test "staff get the year in review", %{staff: user} do
    result = auth_query_gql_by(:get, user, variables: %{"year" => 2025})
    assert {:ok, query_data} = result

    wrapped = get_in(query_data, [:data, "wrapped"])
    assert wrapped["year"] == 2025
    assert wrapped["source"] == "stats"
    assert wrapped["messages"] == 300
    assert wrapped["busiestMonth"] == "2025-07-01"
    assert wrapped["topFlows"] == nil
  end

  test "the year in review is null until it has been computed", %{staff: user} do
    result = auth_query_gql_by(:get, user, variables: %{"year" => 2024})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "wrapped"]) == nil
    assert get_in(query_data, [:errors]) == nil
  end

  test "the year defaults to the current year", %{staff: user} do
    current_year = Timex.now(Partners.organization_timezone(1)).year
    {:ok, _wrapped} = Wrapped.store(1, current_year)

    result = auth_query_gql_by(:get, user)
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "wrapped", "year"]) == current_year

    result = auth_query_gql_by(:get, user, variables: %{"year" => nil})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "wrapped", "year"]) == current_year
  end

  test "a year outside the allowed range is rejected", %{staff: user} do
    result = auth_query_gql_by(:get, user, variables: %{"year" => 2019})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:errors, Access.at(0), :message]) =~ "Year must be between 2020"
  end

  test "a user without the staff role is rejected" do
    user = Fixtures.user_fixture(%{roles: ["none"]})
    result = auth_query_gql_by(:get, user, variables: %{"year" => 2025})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:errors, Access.at(0), :message]) == "Unauthorized"
  end
end
