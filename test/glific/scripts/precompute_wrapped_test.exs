defmodule Glific.Scripts.PrecomputeWrappedTest do
  use Glific.DataCase
  import Mock

  alias Glific.{BigQuery, Fixtures, Scripts.PrecomputeWrapped, Stats, Wrapped}

  @year 2025

  setup do
    {:ok, _stat} =
      Stats.create_stat(%{
        organization_id: 1,
        period: "day",
        date: ~D[2025-07-01],
        messages: 300,
        hour: 0
      })

    :ok
  end

  test "run_all/2 stores the year in review for every active organization" do
    other = Fixtures.organization_fixture(%{name: "Other", shortcode: "other"})

    summary = PrecomputeWrapped.run_all(@year)

    assert summary.stored >= 2
    assert summary.incomplete == []
    assert summary.failed == []
    assert Wrapped.get(1, @year).messages == 300
    assert Wrapped.get(other.id, @year).messages == 0
  end

  test "run_all/2 skips organizations that already have a complete result" do
    PrecomputeWrapped.run_all(@year)

    summary = PrecomputeWrapped.run_all(@year)

    assert summary.stored == 0
    assert summary.skipped >= 1
  end

  test "run/3 recomputes a complete result only when forced" do
    assert PrecomputeWrapped.run(1, @year) == :stored
    assert PrecomputeWrapped.run(1, @year) == :skipped
    assert PrecomputeWrapped.run(1, @year, force: true) == :stored
  end

  test "run/3 reports an incomplete result, which the next run retries" do
    with_mock BigQuery, [:passthrough],
      fetch_bigquery_credentials: fn _organization_id -> {:error, "BigQuery is down"} end do
      assert PrecomputeWrapped.run(1, @year) == :incomplete
      assert %{incomplete: [1 | _rest]} = PrecomputeWrapped.run_all(@year)
    end

    assert PrecomputeWrapped.run(1, @year) == :stored
  end

  test "run/3 reports an organization it couldn't store" do
    with_mock Wrapped, [:passthrough], store: fn _organization_id, _year -> raise "boom" end do
      assert PrecomputeWrapped.run(1, @year) == {:error, "boom"}
      assert %{failed: [{1, "boom"} | _rest]} = PrecomputeWrapped.run_all(@year)
    end

    with_mock Wrapped, [:passthrough],
      store: fn _organization_id, _year -> {:error, :invalid} end do
      assert PrecomputeWrapped.run(1, @year) == {:error, ":invalid"}
    end
  end
end
