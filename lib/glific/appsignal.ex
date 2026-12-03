defmodule Glific.Appsignal do
  @moduledoc """
  A simple interface that connect Oban job status to Appsignal
  """

  require Logger

  alias Glific.Repo

  @tracer Appsignal.Tracer
  @span Appsignal.Span

  @messaging_queues ~w(gupshup_inbound gupshup gupshup_high_tps)

  @doc """
  Telemetry callback for the Oban, Tesla and Ecto repo events attached in `Glific.Application`.
  """
  @spec handle_event(list(), any(), any(), any()) :: any()
  def handle_event([:oban, action, :exception], measurement, meta, _) do
    time = :os.system_time()
    span = record_event(action, measurement, meta, time)

    if meta.attempt >= meta.max_attempts do
      error = Glific.SafeLog.safe_inspect(meta.error)
      @span.add_error(span, meta.kind, error, meta.stacktrace)
    end

    record_messaging_queue_latency(measurement, meta)
    record_inbound_hold_time(meta)
    @tracer.close_span(span, end_time: time)
  end

  def handle_event([:oban, :job, :stop], measurement, meta, _) do
    # sampling only x% of the total jobs processed to reduce cost and noise.
    sampling_rate =
      Application.get_env(:glific, :appsignal_sampling_rate) |> Glific.parse_maybe_integer!()

    if :rand.uniform() < sampling_rate / 100 do
      # oban telemetry measurements are in microseconds
      tags = %{
        queue: meta.queue,
        worker: meta.worker,
        organization_id: organization_id_tag(meta.args)
      }

      # queue_time is how long the job waited before running; duration is how long
      # it actually ran. Both come free here for every queued worker.
      Appsignal.add_distribution_value(
        "oban_job_latency",
        Float.ceil(measurement.queue_time / 1_000_000, 2),
        tags
      )

      Appsignal.add_distribution_value(
        "oban_job_duration",
        Float.ceil(measurement.duration / 1_000_000, 2),
        tags
      )
    end

    record_messaging_queue_latency(measurement, meta)
    record_inbound_hold_time(meta)
  end

  # A rate limit on a quota the organization owns is its limit, not a platform failure: it is kept
  # out of tesla_request_error_count, and counted and logged on every request so it can be traced.
  def handle_event(
        [:tesla, :request, :stop],
        _measurement,
        %{env: %{status: 429}, quota: :organization} = meta,
        _
      ) do
    tags =
      %{
        provider: meta[:provider],
        method: meta.env.method,
        organization_id: to_string(meta[:organization_id])
      }
      |> put_url_template(meta)

    Appsignal.increment_counter("tesla_request_rate_limited_count", 1, tags)

    Logger.info(
      "#{meta[:provider]} rate limited organization #{meta[:organization_id]}: " <>
        "#{meta.env.method} #{get_template_url(meta.env)}"
    )
  end

  def handle_event([:tesla, :request, :stop], measurement, meta, _) do
    # sampling only x% of the total requests processed to reduce cost and noise.
    # The percentage is set as a config value.
    sampling_rate =
      Application.get_env(:glific, :appsignal_sampling_rate) |> Glific.parse_maybe_integer!()

    # sampling rate multiplier for the default sampling rate,
    # For ex for openai api,  sampling_scale is 5. For a default of 10% sampling rate,
    # 50% of openai requests will go to appsignal
    sampling_scale = meta[:sampling_scale] || 1

    request_duration_milliseconds =
      System.convert_time_unit(measurement.duration, :native, :millisecond)

    status = meta.env.status
    url = get_template_url(meta.env)

    if :rand.uniform() < sampling_rate * sampling_scale / 100 do
      cond do
        # Errors like timeout from tesla etc, status will be nil
        is_nil(status) && meta[:error] == :checkout_timeout ->
          Appsignal.increment_counter("hackney_pool_checkout_error", 1, %{
            provider: meta[:provider],
            url: url,
            method: meta.env.method
          })

        is_nil(status) ->
          Appsignal.increment_counter("tesla_request_error_count", 1, %{
            provider: meta[:provider],
            error: meta.error,
            url: url,
            method: meta.env.method
          })

        status >= 400 ->
          Appsignal.increment_counter("tesla_request_error_count", 1, %{
            provider: meta[:provider],
            error: status,
            url: url,
            method: meta.env.method
          })

        true ->
          Appsignal.add_distribution_value(
            "tesla_request_response",
            request_duration_milliseconds,
            %{
              method: meta.env.method,
              url: url,
              provider: meta[:provider]
            }
          )
      end
    end
  end

  def handle_event([:tesla, :request, :exception], measurement, meta, _) do
    time = :os.system_time()
    span = record_tesla_event(measurement, meta, time)

    error = Glific.SafeLog.safe_inspect(meta.reason)
    @span.add_error(span, meta.kind, error, meta.stacktrace)

    @tracer.close_span(span, end_time: time)
  end

  def handle_event([:glific, repo, :query], measurement, meta, _)
      when repo in [:repo, :repo_replica] do
    tags = %{repo: repo}
    query_tags = Map.put(tags, :command_type, get_command_type(meta))

    maybe_add_distribution_metric(measurement, :query_time, "glific.repo.query_time", query_tags)
    maybe_add_distribution_metric(measurement, :idle_time, "glific.repo.idle_time", tags)
    maybe_add_distribution_metric(measurement, :queue_time, "glific.repo.queue_time", tags)
    maybe_track_repo_query_count(measurement, query_tags)
    maybe_track_db_connection_error(repo, meta[:result])
  end

  def handle_event(_, _, _, _), do: nil

  # Unsampled and tagged by queue only, so it stays cheap while counting every messaging job.
  @spec record_messaging_queue_latency(map(), map()) :: :ok
  defp record_messaging_queue_latency(%{queue_time: queue_time}, %{queue: queue})
       when queue in @messaging_queues do
    queue_time_ms = System.convert_time_unit(queue_time, :native, :millisecond)

    Appsignal.add_distribution_value("oban_messaging_queue_latency", queue_time_ms, %{
      queue: queue
    })
  end

  defp record_messaging_queue_latency(_measurement, _meta), do: :ok

  # Oban Pro emits no telemetry event for chain holds, so the hold time is derived here. A
  # chained inbound job is parked with a far-future scheduled_at, and its release resets
  # scheduled_at to now, so the hold never shows up in queue_time. Inbound jobs are never
  # scheduled ahead, so scheduled_at - inserted_at is exactly the time spent held.
  @spec record_inbound_hold_time(map()) :: :ok
  defp record_inbound_hold_time(%{queue: "gupshup_inbound", job: %Oban.Job{} = job}) do
    hold_ms = DateTime.diff(job.scheduled_at, job.inserted_at, :millisecond)

    if hold_ms > 0,
      do:
        Appsignal.add_distribution_value(
          "inbound_job_hold_time",
          hold_ms,
          %{organization_id: organization_id_tag(job.args)}
        )

    :ok
  end

  defp record_inbound_hold_time(_meta), do: :ok

  @spec organization_id_tag(map() | nil) :: String.t()
  defp organization_id_tag(%{"organization_id" => org_id}) when not is_nil(org_id),
    do: to_string(org_id)

  defp organization_id_tag(%{"message" => %{"organization_id" => org_id}})
       when not is_nil(org_id),
       do: to_string(org_id)

  defp organization_id_tag(%{"media" => %{"organization_id" => org_id}}) when not is_nil(org_id),
    do: to_string(org_id)

  defp organization_id_tag(_), do: "unknown"

  @doc """
  Sends oban queue size metric to Appsignal
  """
  @spec send_oban_queue_size :: any()
  def send_oban_queue_size do
    get_oban_queue_data()
    |> Enum.each(fn [queue, state, organization_id, length] ->
      Appsignal.set_gauge("oban_queue_size", length, %{
        queue: queue,
        state: state,
        organization_id: organization_id || "unknown"
      })
    end)
  end

  @doc """
  Sends DB connection pool usage (connections in use, callers waiting for one) to Appsignal
  """
  @spec send_repo_pool_metrics :: :ok
  def send_repo_pool_metrics do
    Enum.each([{Repo, :repo}, {Glific.RepoReplica, :repo_replica}], fn {repo, tag} ->
      send_repo_pool_metrics(repo, tag)
    end)
  end

  @spec send_repo_pool_metrics(module(), atom()) :: :ok
  defp send_repo_pool_metrics(repo, tag) do
    %{pid: pool, opts: opts} = Ecto.Adapter.lookup_meta(repo)
    metrics = DBConnection.get_connection_metrics(pool, opts)
    ready = metrics |> Enum.map(& &1.ready_conn_count) |> Enum.sum()
    waiting = metrics |> Enum.map(& &1.checkout_queue_length) |> Enum.sum()
    in_use = opts |> Keyword.get(:pool_size, 0) |> Kernel.-(ready) |> max(0)

    # Distributions rather than gauges: a gauge keeps only the last sample of the minute,
    # which would hide the short spikes this is meant to catch.
    Appsignal.add_distribution_value("glific.repo.pool.in_use", in_use, %{repo: tag})

    Appsignal.add_distribution_value("glific.repo.pool.checkout_queue_length", waiting, %{
      repo: tag
    })
  catch
    # telemetry_poller drops a measurement for good once it raises, so a repo that is
    # restarting must not take the metric down with it.
    _kind, _reason -> :ok
  end

  @spec record_event(atom(), any(), any(), integer()) :: any()
  defp record_event(:job, measurement, meta, time) do
    metadata = %{"id" => meta.id, "queue" => meta.queue, "attempt" => meta.attempt}

    "oban_job"
    |> @tracer.create_span(@tracer.current_span(), start_time: time - measurement.duration)
    |> @span.set_name("Oban #{meta.worker}#perform")
    |> @span.set_attribute("appsignal:category", "oban.worker")
    |> @span.set_sample_data("meta.data", metadata)
    |> @span.set_sample_data("meta.args", meta.args)
  end

  @ignore_plugins [
    Elixir.Oban.Plugins.Stager,
    Elixir.Oban.Pro.Plugins.DynamicLifeline,
    Elixir.Oban.Plugins.Pruner,
    Elixir.Oban.Plugins.Reindexer
  ]

  # ignore some internal Oban plugins which execute quite often
  defp record_event(:plugin, _m, %{plugin: plugin}, _t) when plugin in @ignore_plugins,
    do: nil

  defp record_event(:plugin, measurement, meta, time) do
    metadata = %{"plugin" => meta.plugin}

    "oban_plugin"
    |> @tracer.create_span(@tracer.current_span(), start_time: time - measurement.duration)
    |> @span.set_name("Oban #{meta.plugin}")
    |> @span.set_attribute("appsignal:category", "oban.plugin")
    |> @span.set_sample_data("meta.data", metadata)
  end

  defp record_event(_, _measurement, _meta, _time), do: nil

  @doc """
  Use to set namespace to current appsignal process from anywhere.
  """
  @spec set_namespace(String.t()) :: any()
  def set_namespace(namespace) do
    Appsignal.Span.set_namespace(Appsignal.Tracer.root_span(), namespace)
  end

  @spec get_oban_queue_data :: list()
  defp get_oban_queue_data do
    {:ok, %{rows: rows}} =
      """
      SELECT queue, state,
        COALESCE(args->>'organization_id', args->'message'->>'organization_id', args->'media'->>'organization_id') AS organization_id,
        count(id)
      from global.oban_jobs
      where state in ('executing', 'available', 'scheduled', 'retryable')
      group by queue, state,
        COALESCE(args->>'organization_id', args->'message'->>'organization_id', args->'media'->>'organization_id')
      """
      |> Repo.query([], skip_organization_id: true)

    rows
  end

  @spec get_template_url(Tesla.Env.t()) :: String.t()
  defp get_template_url(%Tesla.Env{opts: opts, url: url}) do
    case Keyword.get(opts, :req_url) do
      nil -> url
      req_url -> req_url
    end
  end

  # The full URL holds ids, one series per resource; a provider can pass a template of it instead.
  @spec put_url_template(map(), map()) :: map()
  defp put_url_template(tags, %{url_template: url_template, env: env}),
    do: Map.put(tags, :url, url_template.(env.url))

  defp put_url_template(tags, _meta), do: tags

  @spec record_tesla_event(any(), any(), integer()) :: any()
  defp record_tesla_event(measurement, meta, time) do
    metadata = %{method: meta.env.method, url: get_template_url(meta.env)}

    request_duration_microseconds =
      System.convert_time_unit(measurement.duration, :native, :microsecond)

    host = URI.parse(metadata.url).host

    "tesla_request"
    |> @tracer.create_span(@tracer.current_span(),
      start_time: time - request_duration_microseconds
    )
    |> @span.set_name("Tesla #{metadata.method} #{host}")
    |> @span.set_attribute("appsignal:category", "tesla.request")
  end

  @spec maybe_track_db_connection_error(atom(), term()) :: :ok
  defp maybe_track_db_connection_error(repo, {:error, %DBConnection.ConnectionError{} = err}) do
    Appsignal.increment_counter("glific.repo.db_connection_error", 1, %{
      repo: repo,
      reason: classify_db_connection_error(err)
    })
  end

  defp maybe_track_db_connection_error(_repo, _result), do: :ok

  @spec classify_db_connection_error(DBConnection.ConnectionError.t()) :: String.t()
  defp classify_db_connection_error(%DBConnection.ConnectionError{reason: reason})
       when is_atom(reason) and not is_nil(reason),
       do: Atom.to_string(reason)

  defp classify_db_connection_error(%DBConnection.ConnectionError{reason: reason})
       when not is_nil(reason),
       do: to_string(reason)

  # Fallback clause if reason is not present in struct (legacy/older DBConnection)
  defp classify_db_connection_error(%DBConnection.ConnectionError{message: msg}) do
    cond do
      String.contains?(msg, "queue timeout") -> "queue_timeout"
      String.contains?(msg, "checkout timeout") -> "checkout_timeout"
      String.contains?(msg, "connection not available") -> "connection_not_available"
      true -> "other"
    end
  end

  @spec maybe_track_repo_query_count(map(), map()) :: :ok
  defp maybe_track_repo_query_count(%{query_time: _} = _measurement, tags) do
    Appsignal.increment_counter("glific.repo.query_count", 1, tags)
  end

  defp maybe_track_repo_query_count(_measurement, _tags), do: :ok

  @spec maybe_add_distribution_metric(map(), atom(), String.t(), map()) :: :ok
  defp maybe_add_distribution_metric(measurement, key, metric_name, tags) do
    case Map.fetch(measurement, key) do
      {:ok, value} ->
        value_in_milliseconds = System.convert_time_unit(value, :native, :millisecond)
        Appsignal.add_distribution_value(metric_name, value_in_milliseconds, tags)

      :error ->
        :ok
    end
  end

  @spec get_command_type(map()) :: String.t()
  defp get_command_type(meta) do
    meta
    |> Map.get(:query, "")
    |> String.trim_leading()
    |> String.split(~r/\s+/, parts: 2)
    |> List.first()
    |> case do
      nil -> "unknown"
      "" -> "unknown"
      command -> String.upcase(command)
    end
  end
end
