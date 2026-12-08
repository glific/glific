defmodule Glific.WrappedTest do
  use Glific.DataCase
  import Mock

  alias Glific.{
    Caches,
    Fixtures,
    Partners,
    Partners.OrganizationData,
    Repo,
    Stats,
    Wrapped
  }

  @year 2025

  setup do
    Caches.remove(1, [{:wrapped, @year}])
    :ok
  end

  defp create_stat(attrs) do
    {:ok, stat} =
      %{organization_id: 1, hour: 0}
      |> Map.merge(attrs)
      |> Stats.create_stat()

    stat
  end

  defp seed_year_stats do
    create_stat(%{
      period: "day",
      date: ~D[2025-03-02],
      messages: 100,
      inbound: 40,
      outbound: 60,
      hsm: 10,
      contacts: 5,
      flows_started: 20,
      flows_completed: 15
    })

    create_stat(%{
      period: "day",
      date: ~D[2025-07-14],
      messages: 90,
      inbound: 30,
      outbound: 60,
      hsm: 10,
      contacts: 3,
      flows_started: 10,
      flows_completed: 10
    })

    create_stat(%{
      period: "day",
      date: ~D[2025-07-20],
      messages: 80,
      inbound: 40,
      outbound: 40,
      hsm: 10,
      contacts: 2,
      flows_started: 10,
      flows_completed: 10
    })

    create_stat(%{period: "day", date: ~D[2024-12-31], messages: 9999})
    create_stat(%{period: "month", date: ~D[2025-01-01], messages: 5000})
    create_stat(%{period: "hour", date: ~D[2025-07-14], hour: 10, messages: 70})
    create_stat(%{period: "hour", date: ~D[2025-07-15], hour: 10, messages: 20})
    create_stat(%{period: "hour", date: ~D[2025-07-14], hour: 3, messages: 50})
  end

  defp local_hour(date, utc_hour) do
    date
    |> NaiveDateTime.new!(Time.new!(utc_hour, 0, 0))
    |> Timex.to_datetime("Etc/UTC")
    |> Timex.Timezone.convert(Partners.organization_timezone(1))
    |> Map.get(:hour)
  end

  defp refuse_bigquery_queries do
    Tesla.Mock.mock_global(fn %{url: url} = env ->
      if String.ends_with?(url, "/queries"),
        do: flunk("BigQuery was queried"),
        else: %{env | status: 200, body: "{}"}
    end)
  end

  # Another request holds the lock: the sandbox shares one connection, so it can't be taken for real.
  defp with_lock_taken(fun) do
    with_mock Repo, [:passthrough],
      query!: fn
        "SELECT pg_try_advisory_xact_lock" <> _rest, _params -> %Postgrex.Result{rows: [[false]]}
        sql, params -> :meck.passthrough([sql, params])
      end do
      fun.()
    end
  end

  defp failures do
    OrganizationData
    |> Ecto.Query.where([d], d.key == ^"wrapped_rankings_failed_#{@year}")
    |> Repo.all()
  end

  defp age_failures do
    OrganizationData
    |> Ecto.Query.where([d], d.key == ^"wrapped_rankings_failed_#{@year}")
    |> Repo.update_all(set: [updated_at: DateTime.add(DateTime.utc_now(), -2 * 3600)])
  end

  defp stored_rankings do
    OrganizationData
    |> Ecto.Query.where([d], d.key == ^"wrapped_rankings_#{@year}")
    |> Repo.all()
  end

  defp enable_bigquery do
    service_account =
      ~s({"project_id": "WRAPPEDPROJECT", "private_key": "KEY", "client_email": "bq@example.com"})

    {:ok, _credential} =
      Partners.create_credential(%{
        secrets: %{"service_account" => service_account},
        is_active: true,
        shortcode: "bigquery",
        organization_id: 1
      })
  end

  defp query_response(columns, rows) do
    %Tesla.Env{
      status: 200,
      body:
        Jason.encode!(%{
          "jobComplete" => true,
          "totalRows" => to_string(length(rows)),
          "schema" => %{"fields" => Enum.map(columns, &%{"name" => &1, "type" => "STRING"})},
          "rows" => Enum.map(rows, fn row -> %{"f" => Enum.map(row, &%{"v" => &1})} end)
        })
    }
  end

  defp mock_bigquery(template_uuid) do
    Tesla.Mock.mock_global(fn
      %{method: :post, url: url, body: body} = env ->
        if String.ends_with?(url, "/queries"),
          do: bigquery_rows(Jason.decode!(body)["query"], template_uuid),
          else: %{env | status: 200, body: "{}"}

      env ->
        %{env | status: 200, body: "{}"}
    end)
  end

  defp bigquery_rows(query, template_uuid) do
    cond do
      query =~ "AS reached" ->
        query_response(["reached", "responded"], [["900", "600"]])

      query =~ "flow_name" ->
        query_response(["flow_uuid", "name", "contacts", "messages"], [
          ["12", "Registration", "420", "3810"],
          ["7", "Quiz", "100", "900"]
        ])

      query =~ "template_uuid" ->
        query_response(["template_uuid", "sends"], [
          [template_uuid, "98"],
          ["not-a-uuid", "3"]
        ])

      query =~ "contact_phone" ->
        query_response(["contact_phone", "name", "messages"], [["919876543210", "Asha", "41"]])

      query =~ "user_name" ->
        query_response(["user_phone", "name", "messages"], [["919800000000", "Ravi", "230"]])

      query =~ "EXTRACT(HOUR" ->
        query_response(["hour", "messages"], [["19", "500"]])
    end
  end

  defp with_goth_token(fun) do
    with_mock Goth.Token, [:passthrough],
      fetch: fn _source ->
        {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
      end do
      fun.()
    end
  end

  test "build/2 totals the year's stats and leaves rankings empty without BigQuery" do
    seed_year_stats()

    wrapped = Wrapped.build(1, @year)

    assert wrapped.source == :stats
    assert wrapped.complete
    assert wrapped.messages == 270
    assert wrapped.inbound == 110
    assert wrapped.outbound == 160
    assert wrapped.hsm == 30
    assert wrapped.new_contacts == 10
    assert wrapped.flows_started == 40
    assert wrapped.flows_completed == 35
    assert wrapped.busiest_month == ~D[2025-07-01]
    assert wrapped.busiest_month_messages == 170
    assert wrapped.busiest_day == ~D[2025-03-02]
    assert wrapped.busiest_day_messages == 100
    assert wrapped.busiest_hour == local_hour(~D[2025-07-14], 10)
    assert wrapped.top_flows == nil
    assert wrapped.top_contact == nil
  end

  test "build/2 returns empty totals for a year with no stats" do
    wrapped = Wrapped.build(1, 2021)

    assert wrapped.messages == 0
    assert wrapped.busiest_month == nil
    assert wrapped.busiest_day == nil
    assert wrapped.busiest_hour == nil
    assert wrapped.messages_percentile == nil
  end

  test "build/2 ranks the organization's messages against other organizations" do
    seed_year_stats()
    quieter = Fixtures.organization_fixture(%{name: "Quieter", shortcode: "quieter"})
    busier = Fixtures.organization_fixture(%{name: "Busier", shortcode: "busier"})

    create_stat(%{
      organization_id: quieter.id,
      period: "day",
      date: ~D[2025-05-01],
      messages: 50
    })

    create_stat(%{
      organization_id: busier.id,
      period: "day",
      date: ~D[2025-05-01],
      messages: 900
    })

    assert Wrapped.build(1, @year).messages_percentile == 33
  end

  test "build/2 fills the rankings from BigQuery and stores them" do
    seed_year_stats()
    template = Fixtures.session_template_fixture(%{label: "Weekly reminder"})

    {:ok, _old_failure} =
      Partners.create_organization_data(%{
        key: "wrapped_rankings_failed_#{@year}",
        organization_id: 1,
        json: %{"status" => "failed"}
      })

    age_failures()

    wrapped =
      with_goth_token(fn ->
        mock_bigquery(template.uuid)
        enable_bigquery()
        Wrapped.build(1, @year)
      end)

    assert wrapped.source == :bigquery
    assert wrapped.complete
    assert wrapped.messages == 270
    assert wrapped.contacts_reached == 900
    assert wrapped.contacts_responded == 600

    assert [%{id: "12", name: "Registration", contacts: 420, messages: 3810}, %{id: "7"}] =
             wrapped.top_flows

    assert [%{label: "Weekly reminder", sends: 98}, %{label: nil, sends: 3}] =
             wrapped.top_templates

    assert wrapped.top_contact == %{name: "Asha", phone: "9198765*****", messages: 41}
    assert wrapped.top_staff == %{name: "Ravi", messages: 230}
    assert wrapped.busiest_hour == 19
    assert [_stored] = stored_rankings()
    assert failures() == []

    refuse_bigquery_queries()
    rebuilt = with_goth_token(fn -> Wrapped.build(1, @year) end)

    assert rebuilt.source == :bigquery
    assert rebuilt.top_flows == wrapped.top_flows
    assert rebuilt.top_staff == wrapped.top_staff
  end

  test "build/2 reports pending while another request is querying BigQuery" do
    seed_year_stats()
    Tesla.Mock.mock_global(fn env -> %{env | status: 200, body: "{}"} end)
    with_goth_token(&enable_bigquery/0)
    refuse_bigquery_queries()

    wrapped = with_lock_taken(fn -> Wrapped.build(1, @year) end)

    assert wrapped.source == :bigquery_pending
    refute wrapped.complete
    assert wrapped.messages == 270
    assert stored_rankings() == []
  end

  test "get/2 caches a pending result only briefly" do
    seed_year_stats()
    Tesla.Mock.mock_global(fn env -> %{env | status: 200, body: "{}"} end)
    with_goth_token(&enable_bigquery/0)

    assert with_lock_taken(fn -> Wrapped.get(1, @year) end).source == :bigquery_pending
    {:ok, ttl} = Cachex.ttl(:glific_cache, {1, {:wrapped, @year}})
    assert ttl <= :timer.minutes(1)
  end

  test "build/2 skips BigQuery for a year with no messages" do
    Tesla.Mock.mock_global(fn env -> %{env | status: 200, body: "{}"} end)
    with_goth_token(&enable_bigquery/0)
    refuse_bigquery_queries()

    assert Wrapped.build(1, @year).source == :stats
  end

  test "build/2 leaves the rankings out until the year is final on 2 December" do
    seed_year_stats()
    Tesla.Mock.mock_global(fn env -> %{env | status: 200, body: "{}"} end)
    with_goth_token(&enable_bigquery/0)
    refuse_bigquery_queries()

    wrapped =
      with_mock Timex, [:passthrough],
        now: fn timezone -> Timex.to_datetime(~N[2025-12-01 23:00:00], timezone) end do
        Wrapped.build(1, @year)
      end

    assert wrapped.source == :stats
    refute wrapped.complete
    assert wrapped.messages == 270
  end

  test "build/2 counts only January to November" do
    create_stat(%{period: "day", date: ~D[2025-11-30], messages: 10})
    create_stat(%{period: "day", date: ~D[2025-12-01], messages: 500})

    assert Wrapped.build(1, @year).messages == 10
  end

  test "build/2 reports an error for an hour after BigQuery fails, then tries again" do
    seed_year_stats()

    failed =
      with_goth_token(fn ->
        Tesla.Mock.mock_global(fn %{url: url} = env ->
          if String.ends_with?(url, "/queries"),
            do: %{env | status: 500, body: "{}"},
            else: %{env | status: 200, body: "{}"}
        end)

        enable_bigquery()
        Wrapped.build(1, @year)
      end)

    assert failed.source == :bigquery_error
    refute failed.complete
    assert failed.messages == 270
    assert failed.top_flows == nil
    assert stored_rankings() == []
    assert [_failure] = failures()

    refuse_bigquery_queries()
    assert with_goth_token(fn -> Wrapped.build(1, @year) end).source == :bigquery_error

    age_failures()

    template = Fixtures.session_template_fixture(%{label: "Weekly reminder"})
    mock_bigquery(template.uuid)
    assert with_goth_token(fn -> Wrapped.build(1, @year) end).source == :bigquery
    assert failures() == []
  end

  test "build/2 handles a year BigQuery has no rows for" do
    create_stat(%{period: "day", date: ~D[2025-05-01], messages: 40})

    wrapped =
      with_goth_token(fn ->
        Tesla.Mock.mock_global(fn %{url: url, body: body} = env ->
          cond do
            not String.ends_with?(url, "/queries") ->
              %{env | status: 200, body: "{}"}

            Jason.decode!(body)["query"] =~ "AS reached" ->
              query_response(["reached", "responded"], [[nil, nil]])

            true ->
              %Tesla.Env{status: 200, body: Jason.encode!(%{"jobComplete" => true})}
          end
        end)

        enable_bigquery()
        Wrapped.build(1, @year)
      end)

    assert wrapped.source == :bigquery
    assert wrapped.contacts_reached == nil
    assert wrapped.top_flows == []
    assert wrapped.top_contact == nil
    assert wrapped.top_staff == nil
    assert wrapped.busiest_hour == nil

    rebuilt = with_goth_token(fn -> Wrapped.build(1, @year) end)
    assert rebuilt.top_contact == nil
  end

  test "build/2 reports an error when a BigQuery query doesn't finish in time" do
    seed_year_stats()

    wrapped =
      with_goth_token(fn ->
        Tesla.Mock.mock_global(fn %{url: url} = env ->
          if String.ends_with?(url, "/queries"),
            do: %Tesla.Env{status: 200, body: Jason.encode!(%{"jobComplete" => false})},
            else: %{env | status: 200, body: "{}"}
        end)

        enable_bigquery()
        Wrapped.build(1, @year)
      end)

    assert wrapped.source == :bigquery_error
    assert [_failure] = failures()
  end

  test "build/2 reports an error when the BigQuery token can't be fetched" do
    seed_year_stats()
    Tesla.Mock.mock_global(fn env -> %{env | status: 200, body: "{}"} end)
    with_goth_token(&enable_bigquery/0)

    wrapped =
      with_mock Partners, [:passthrough],
        get_goth_token: fn _organization_id, _shortcode -> nil end do
        Wrapped.build(1, @year)
      end

    assert wrapped.source == :bigquery_error
    refute wrapped.complete
    assert [_failure] = failures()
  end

  test "get/2 caches the result per organization and year" do
    seed_year_stats()

    assert Wrapped.get(1, @year).messages == 270

    create_stat(%{period: "day", date: ~D[2025-09-01], messages: 1000})

    assert Wrapped.get(1, @year).messages == 270
    assert Wrapped.build(1, @year).messages == 1270
  end
end
