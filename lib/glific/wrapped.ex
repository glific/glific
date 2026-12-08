defmodule Glific.Wrapped do
  @moduledoc """
  An organization's year in review: message and contact totals, busiest periods, and its
  top flows, templates, contact and staff member.

  Like Spotify Wrapped, a year covers 1 January to 30 November. Its numbers are final from
  2 December: 1 December leaves time for the last daily rollup and the BigQuery export to catch
  up, after which nothing in the window can change.

  Totals and busiest periods come from the `stats` rollups, which every org keeps for the whole
  year. Messages are purged from Postgres after two months, so the rankings that need raw
  messages come from the org's BigQuery export and stay `nil` for orgs without BigQuery.

  BigQuery queries are billed to the org, so the rankings are queried once per org and year,
  once the year is final, and kept in `organization_data`. The first request runs the queries in
  parallel; an advisory lock lets only one request query at a time, and the others report
  `:bigquery_pending`. A failed run is recorded and not retried for an hour. The full result is
  also cached, briefly when partial or empty.
  """

  import Ecto.Query

  alias Glific.{
    BigQuery,
    Caches,
    Partners,
    Partners.OrganizationData,
    Repo,
    RepoReplica,
    SafeLog,
    Stats.Stat,
    Templates.SessionTemplate
  }

  alias GoogleApi.BigQuery.V2.Api.Jobs

  @complete_ttl :timer.hours(24 * 7)
  @partial_ttl :timer.hours(1)
  @pending_ttl :timer.minutes(1)
  @retry_after_seconds 60 * 60
  @query_timeout_ms 20_000
  @top_limit 5

  @empty_rankings %{
    contacts_reached: nil,
    contacts_responded: nil,
    top_flows: nil,
    top_templates: nil,
    top_contact: nil,
    top_staff: nil,
    busiest_hour: nil
  }

  @doc """
  Returns the year in review for an organization, computing and caching it on first call.
  """
  @spec get(non_neg_integer, non_neg_integer) :: map()
  def get(organization_id, year) do
    case Caches.get(organization_id, {:wrapped, year}, refresh_cache: false) do
      {:ok, false} ->
        wrapped = build(organization_id, year)
        Caches.set(organization_id, {:wrapped, year}, wrapped, ttl: cache_ttl(wrapped))
        wrapped

      {:ok, wrapped} ->
        wrapped
    end
  end

  @spec cache_ttl(map()) :: non_neg_integer
  defp cache_ttl(%{source: :bigquery_pending}), do: @pending_ttl
  defp cache_ttl(%{complete: true, messages: messages}) when messages > 0, do: @complete_ttl
  defp cache_ttl(_partial), do: @partial_ttl

  @doc """
  Computes the year in review without reading or writing the cache.
  """
  @spec build(non_neg_integer, non_neg_integer) :: map()
  def build(organization_id, year) do
    stats = stats_summary(organization_id, year)
    final = final?(organization_id, year)
    {source, rankings} = rankings(organization_id, year, stats.messages, final)

    %{year: year, source: source, complete: final and source in [:stats, :bigquery]}
    |> Map.merge(stats)
    |> Map.merge(rankings, fn
      :busiest_hour, stats_hour, nil -> stats_hour
      _key, _stats_value, rankings_value -> rankings_value
    end)
  end

  # Daily rows, not monthly ones: the current month only gets its monthly row once it ends.
  @spec stats_summary(non_neg_integer, non_neg_integer) :: map()
  defp stats_summary(organization_id, year) do
    {first_day, last_day} = year_range(year)

    days =
      Stat
      |> where([s], s.period == "day" and s.date >= ^first_day and s.date <= ^last_day)
      |> where([s], s.organization_id == ^organization_id)
      |> select([s], %{
        date: s.date,
        messages: s.messages,
        inbound: s.inbound,
        outbound: s.outbound,
        hsm: s.hsm,
        contacts: s.contacts,
        flows_started: s.flows_started,
        flows_completed: s.flows_completed
      })
      |> RepoReplica.all(organization_id: organization_id)

    total = fn rows, key -> rows |> Enum.map(&(Map.get(&1, key) || 0)) |> Enum.sum() end
    messages = total.(days, :messages)

    busiest_month =
      days
      |> Enum.group_by(&Date.beginning_of_month(&1.date))
      |> Enum.map(fn {month, rows} -> %{date: month, messages: total.(rows, :messages)} end)
      |> busiest()

    busiest_day = days |> Enum.map(&%{date: &1.date, messages: &1.messages || 0}) |> busiest()

    %{
      messages: messages,
      inbound: total.(days, :inbound),
      outbound: total.(days, :outbound),
      hsm: total.(days, :hsm),
      new_contacts: total.(days, :contacts),
      flows_started: total.(days, :flows_started),
      flows_completed: total.(days, :flows_completed),
      busiest_month: busiest_month && busiest_month.date,
      busiest_month_messages: busiest_month && busiest_month.messages,
      busiest_day: busiest_day && busiest_day.date,
      busiest_day_messages: busiest_day && busiest_day.messages,
      busiest_hour: busiest_hour(organization_id, first_day, last_day),
      messages_percentile: messages_percentile(messages, first_day, last_day)
    }
  end

  @spec busiest([map()]) :: map() | nil
  defp busiest(periods) do
    periods
    |> Enum.filter(&(&1.messages > 0))
    |> Enum.sort_by(&{-&1.messages, Date.to_gregorian_days(&1.date)})
    |> List.first()
  end

  # Hourly stats are bucketed by UTC date and hour. Each one is shifted with its own date's
  # offset, so daylight saving changes during the year are respected.
  @spec busiest_hour(non_neg_integer, Date.t(), Date.t()) :: non_neg_integer | nil
  defp busiest_hour(organization_id, first_day, last_day) do
    timezone = Partners.organization_timezone(organization_id)

    Stat
    |> where([s], s.period == "hour" and s.date >= ^first_day and s.date <= ^last_day)
    |> where([s], s.organization_id == ^organization_id)
    |> group_by([s], [s.date, s.hour])
    |> select([s], {s.date, s.hour, sum(s.messages)})
    |> RepoReplica.all(organization_id: organization_id)
    |> Enum.reduce(%{}, fn {date, hour, messages}, by_hour ->
      local_hour = date |> NaiveDateTime.new!(Time.new!(hour, 0, 0)) |> to_local_hour(timezone)
      Map.update(by_hour, local_hour, messages || 0, &(&1 + (messages || 0)))
    end)
    |> Enum.filter(fn {_hour, messages} -> messages > 0 end)
    |> Enum.sort_by(fn {hour, messages} -> {-messages, hour} end)
    |> case do
      [{hour, _messages} | _rest] -> hour
      [] -> nil
    end
  end

  @spec to_local_hour(NaiveDateTime.t(), String.t()) :: non_neg_integer
  defp to_local_hour(utc_time, timezone) do
    utc_time
    |> Timex.to_datetime("Etc/UTC")
    |> Timex.Timezone.convert(timezone)
    |> Map.get(:hour)
  end

  @spec messages_percentile(non_neg_integer, Date.t(), Date.t()) :: non_neg_integer | nil
  defp messages_percentile(0, _first_day, _last_day), do: nil

  defp messages_percentile(messages, first_day, last_day) do
    org_totals =
      Stat
      |> where([s], s.period == "day" and s.date >= ^first_day and s.date <= ^last_day)
      |> group_by([s], s.organization_id)
      |> having([s], sum(s.messages) > 0)
      |> select([s], sum(s.messages))
      |> RepoReplica.all(skip_organization_id: true)

    case org_totals do
      [] -> nil
      totals -> round(Enum.count(totals, &(&1 < messages)) * 100 / length(totals))
    end
  end

  @spec final?(non_neg_integer, non_neg_integer) :: boolean
  defp final?(organization_id, year) do
    {_first_day, last_day} = year_range(year)

    organization_id
    |> Partners.organization_timezone()
    |> Timex.now()
    |> DateTime.to_date()
    |> Date.diff(last_day) > 1
  end

  @spec rankings(non_neg_integer, non_neg_integer, non_neg_integer, boolean) :: {atom(), map()}
  defp rankings(_organization_id, _year, 0, _final), do: {:stats, @empty_rankings}
  defp rankings(_organization_id, _year, _messages, false), do: {:stats, @empty_rankings}

  defp rankings(organization_id, year, _messages, true) do
    cond do
      rankings = stored_rankings(organization_id, year) -> {:bigquery, rankings}
      not bigquery_active?(organization_id) -> {:stats, @empty_rankings}
      recently_failed?(organization_id, year) -> {:bigquery_error, @empty_rankings}
      true -> query_rankings(organization_id, year)
    end
  end

  @spec bigquery_active?(non_neg_integer) :: boolean
  defp bigquery_active?(organization_id),
    do: Partners.organization(organization_id).services["bigquery"] != nil

  # The lock is held for the transaction, so a request that dies mid-query releases it.
  @spec query_rankings(non_neg_integer, non_neg_integer) :: {atom(), map()}
  defp query_rankings(organization_id, year) do
    fn ->
      case Repo.query!("SELECT pg_try_advisory_xact_lock($1, $2)", [organization_id, year]) do
        %{rows: [[true]]} -> store_bigquery_rankings(organization_id, year)
        _locked -> :locked
      end
    end
    |> Repo.transaction(timeout: @query_timeout_ms * 2)
    |> case do
      {:ok, {:ok, rankings}} -> {:bigquery, rankings}
      {:ok, :locked} -> {:bigquery_pending, @empty_rankings}
      _failed -> {:bigquery_error, @empty_rankings}
    end
  end

  @spec recently_failed?(non_neg_integer, non_neg_integer) :: boolean
  defp recently_failed?(organization_id, year) do
    retry_from = DateTime.add(DateTime.utc_now(), -@retry_after_seconds)

    OrganizationData
    |> where([d], d.key == ^failure_key(year) and d.updated_at > ^retry_from)
    |> Repo.exists?(organization_id: organization_id)
  end

  @spec record_failure(non_neg_integer, non_neg_integer) :: :ok
  defp record_failure(organization_id, year) do
    clear_failure(organization_id, year)

    {:ok, _failure} =
      Partners.create_organization_data(%{
        key: failure_key(year),
        organization_id: organization_id,
        description: "Last failed Glific Wrapped rankings query",
        json: %{"status" => "failed"}
      })

    :ok
  end

  @spec clear_failure(non_neg_integer, non_neg_integer) :: :ok
  defp clear_failure(organization_id, year) do
    OrganizationData
    |> where([d], d.key == ^failure_key(year))
    |> Repo.delete_all(organization_id: organization_id)

    :ok
  end

  @spec failure_key(non_neg_integer) :: String.t()
  defp failure_key(year), do: "wrapped_rankings_failed_#{year}"

  @spec rankings_key(non_neg_integer) :: String.t()
  defp rankings_key(year), do: "wrapped_rankings_#{year}"

  @spec stored_rankings(non_neg_integer, non_neg_integer) :: map() | nil
  defp stored_rankings(organization_id, year) do
    OrganizationData
    |> where([d], d.key == ^rankings_key(year))
    |> where([d], fragment("?->>'status' = 'done'", d.json))
    |> order_by([d], asc: d.id)
    |> limit(1)
    |> select([d], d.json["rankings"])
    |> Repo.one(organization_id: organization_id)
    |> case do
      nil -> nil
      rankings -> decode_rankings(rankings)
    end
  end

  # Checks the stored rankings again: another request may have stored them before this one
  # took the lock.
  @spec store_bigquery_rankings(non_neg_integer, non_neg_integer) ::
          {:ok, map()} | {:error, any()}
  defp store_bigquery_rankings(organization_id, year) do
    with nil <- stored_rankings(organization_id, year),
         {:ok, %{conn: _, project_id: _, dataset_id: _} = credentials} <-
           BigQuery.fetch_bigquery_credentials(organization_id),
         {:ok, rankings} <- bigquery_rankings(credentials, organization_id, year),
         {:ok, _stored} <-
           Partners.create_organization_data(%{
             key: rankings_key(year),
             organization_id: organization_id,
             description: "Glific Wrapped rankings from BigQuery",
             json: %{"status" => "done", "rankings" => rankings}
           }) do
      clear_failure(organization_id, year)
      {:ok, rankings}
    else
      %{} = rankings ->
        {:ok, rankings}

      {:ok, not_active} ->
        record_failure(organization_id, year)
        {:error, not_active}

      {:error, reason} ->
        record_failure(organization_id, year)
        {:error, reason}
    end
  end

  @spec decode_rankings(map()) :: map()
  defp decode_rankings(rankings) do
    %{
      contacts_reached: rankings["contacts_reached"],
      contacts_responded: rankings["contacts_responded"],
      top_flows:
        Enum.map(rankings["top_flows"] || [], &atomize(&1, ~w(id name contacts messages))),
      top_templates: Enum.map(rankings["top_templates"] || [], &atomize(&1, ~w(label sends))),
      top_contact: atomize(rankings["top_contact"], ~w(name phone messages)),
      top_staff: atomize(rankings["top_staff"], ~w(name messages)),
      busiest_hour: rankings["busiest_hour"]
    }
  end

  @spec atomize(map() | nil, [String.t()]) :: map() | nil
  defp atomize(nil, _fields), do: nil
  defp atomize(row, fields), do: Map.new(fields, &{String.to_existing_atom(&1), row[&1]})

  @spec bigquery_rankings(map(), non_neg_integer, non_neg_integer) ::
          {:ok, map()} | {:error, any()}
  defp bigquery_rankings(credentials, organization_id, year) do
    table = "`#{credentials.project_id}.#{credentials.dataset_id}.messages`"
    # A range on the partition column lets BigQuery scan only the window's partitions.
    in_year =
      "inserted_at >= DATETIME '#{year}-01-01' AND inserted_at < DATETIME '#{year}-12-01'"

    sqls = [
      reach_sql(table, in_year),
      top_flows_sql(table, in_year),
      top_templates_sql(table, in_year),
      top_contact_sql(table, in_year),
      top_staff_sql(table, in_year),
      busiest_hour_sql(table, in_year)
    ]

    [reach_result, flow_result, template_result, contact_result, staff_result, hour_result] =
      sqls
      |> Glific.Task.Supervisor.async_stream_nolink(&query(credentials, &1),
        max_concurrency: length(sqls),
        timeout: @query_timeout_ms + 5_000,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, reason} -> {:error, reason}
      end)

    with {:ok, [reach]} <- reach_result,
         {:ok, flows} <- flow_result,
         {:ok, templates} <- template_result,
         {:ok, contacts} <- contact_result,
         {:ok, staff} <- staff_result,
         {:ok, hours} <- hour_result do
      {:ok,
       %{
         contacts_reached: to_int(reach["reached"]),
         contacts_responded: to_int(reach["responded"]),
         top_flows: Enum.map(flows, &flow_row/1),
         top_templates: template_rows(templates, organization_id),
         top_contact: contacts |> List.first() |> contact_row(),
         top_staff: staff |> List.first() |> staff_row(),
         busiest_hour: hours |> List.first() |> hour_row()
       }}
    else
      error ->
        Glific.log_error(
          "Wrapped BigQuery query failed for org_id: #{organization_id}: #{SafeLog.safe_inspect(error)}"
        )

        case error do
          {:error, reason} -> {:error, reason}
          unexpected -> {:error, unexpected}
        end
    end
  end

  @spec reach_sql(String.t(), String.t()) :: String.t()
  defp reach_sql(table, in_year) do
    """
    SELECT COUNT(DISTINCT contact_phone) AS reached,
      COUNT(DISTINCT IF(flow = 'inbound', contact_phone, NULL)) AS responded
    FROM #{table} WHERE #{in_year}
    """
  end

  @spec top_flows_sql(String.t(), String.t()) :: String.t()
  defp top_flows_sql(table, in_year) do
    """
    SELECT flow_uuid, ANY_VALUE(flow_name) AS name,
      COUNT(DISTINCT contact_phone) AS contacts, COUNT(DISTINCT id) AS messages
    FROM #{table} WHERE #{in_year} AND flow_uuid IS NOT NULL
    GROUP BY flow_uuid ORDER BY contacts DESC, messages DESC LIMIT #{@top_limit}
    """
  end

  @spec top_templates_sql(String.t(), String.t()) :: String.t()
  defp top_templates_sql(table, in_year) do
    """
    SELECT template_uuid, COUNT(DISTINCT id) AS sends
    FROM #{table} WHERE #{in_year} AND is_hsm AND template_uuid IS NOT NULL
    GROUP BY template_uuid ORDER BY sends DESC LIMIT #{@top_limit}
    """
  end

  @spec top_contact_sql(String.t(), String.t()) :: String.t()
  defp top_contact_sql(table, in_year) do
    """
    SELECT contact_phone, ANY_VALUE(contact_name) AS name, COUNT(DISTINCT id) AS messages
    FROM #{table} WHERE #{in_year} AND flow = 'inbound'
    GROUP BY contact_phone ORDER BY messages DESC LIMIT 1
    """
  end

  # Flow and broadcast messages also carry a user, so only manual sends count as staff work.
  # Staff names aren't unique, so group by phone and show the name.
  @spec top_staff_sql(String.t(), String.t()) :: String.t()
  defp top_staff_sql(table, in_year) do
    """
    SELECT user_phone, ANY_VALUE(user_name) AS name, COUNT(DISTINCT id) AS messages
    FROM #{table} WHERE #{in_year} AND flow = 'outbound' AND user_phone IS NOT NULL
      AND flow_uuid IS NULL AND message_broadcast_id IS NULL
    GROUP BY user_phone ORDER BY messages DESC LIMIT 1
    """
  end

  # BigQuery datetimes are already in the org's timezone.
  @spec busiest_hour_sql(String.t(), String.t()) :: String.t()
  defp busiest_hour_sql(table, in_year) do
    """
    SELECT EXTRACT(HOUR FROM inserted_at) AS hour, COUNT(DISTINCT id) AS messages
    FROM #{table} WHERE #{in_year}
    GROUP BY hour ORDER BY messages DESC LIMIT 1
    """
  end

  @spec query(map(), String.t()) :: {:ok, [map()]} | {:error, any()}
  defp query(%{conn: conn, project_id: project_id}, sql) do
    case Jobs.bigquery_jobs_query(conn, project_id,
           body: %{query: sql, useLegacySql: false, timeoutMs: @query_timeout_ms}
         ) do
      {:ok, %{jobComplete: true} = response} -> {:ok, decode_rows(response)}
      {:ok, _incomplete} -> {:error, :timeout}
      {:error, error} -> {:error, error}
    end
  end

  @spec decode_rows(map()) :: [map()]
  defp decode_rows(%{rows: rows, schema: %{fields: fields}}) when is_list(rows) do
    names = Enum.map(fields, & &1.name)

    Enum.map(rows, fn row ->
      row.f
      |> Enum.map(& &1.v)
      |> then(&Enum.zip(names, &1))
      |> Map.new()
    end)
  end

  defp decode_rows(_empty), do: []

  @spec flow_row(map()) :: map()
  defp flow_row(row) do
    %{
      id: row["flow_uuid"],
      name: row["name"],
      contacts: to_int(row["contacts"]),
      messages: to_int(row["messages"])
    }
  end

  @spec template_rows([map()], non_neg_integer) :: [map()]
  defp template_rows(rows, organization_id) do
    uuids = Enum.map(rows, & &1["template_uuid"])

    labels =
      SessionTemplate
      |> where([t], t.uuid in ^Enum.flat_map(uuids, &cast_uuid/1))
      |> select([t], {t.uuid, t.label})
      |> Repo.all(organization_id: organization_id)
      |> Map.new()

    Enum.map(rows, fn row ->
      %{label: Map.get(labels, row["template_uuid"]), sends: to_int(row["sends"])}
    end)
  end

  @spec cast_uuid(String.t() | nil) :: [Ecto.UUID.t()]
  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> [uuid]
      :error -> []
    end
  end

  @spec contact_row(map() | nil) :: map() | nil
  defp contact_row(nil), do: nil

  defp contact_row(row) do
    %{
      name: row["name"],
      phone: Glific.mask_phone_number(row["contact_phone"]),
      messages: to_int(row["messages"])
    }
  end

  @spec staff_row(map() | nil) :: map() | nil
  defp staff_row(nil), do: nil
  defp staff_row(row), do: %{name: row["name"], messages: to_int(row["messages"])}

  @spec hour_row(map() | nil) :: non_neg_integer | nil
  defp hour_row(nil), do: nil
  defp hour_row(row), do: to_int(row["hour"])

  @spec to_int(String.t() | integer | nil) :: integer | nil
  defp to_int(nil), do: nil
  defp to_int(value) when is_integer(value), do: value
  defp to_int(value), do: String.to_integer(value)

  @spec year_range(non_neg_integer) :: {Date.t(), Date.t()}
  defp year_range(year), do: {Date.new!(year, 1, 1), Date.new!(year, 11, 30)}
end
