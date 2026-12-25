defmodule Glific.Flows.Webhook do
  @moduledoc """
  Lets wrap all webhook functionality here as we try and get
  a better handle on the breadth and depth of webhooks.
  """
  use Gettext, backend: GlificWeb.Gettext
  require Logger

  alias Glific.{
    Contacts.Contact,
    GCS.GcsWorker,
    LlmCalls,
    Messages,
    Partners,
    PinnedAdapter,
    Repo,
    SafeLog
  }

  alias Glific.Flows.{Action, FlowContext, WebhookLog}

  alias Glific.Flows.Webhooks.{
    Dispatcher,
    Instrumentation,
    KaapiChain,
    Registry,
    Request
  }

  use Oban.Worker,
    queue: :webhook,
    max_attempts: 2,
    priority: 0,
    unique: [
      period: 60,
      fields: [:args, :worker],
      keys: [:context_id, :url, :action_id],
      states: [:available, :scheduled, :executing, :completed, :retryable]
    ]

  defmodule Error do
    @moduledoc """
    Custom error for Kaapi webhook failures, reported to AppSignal since Kaapi is a backend
    service NGOs can't act on directly.
    """
    defexception [:message, :reason, :organization_id]
  end

  @non_unique_urls [
    "parse_via_gpt_vision",
    "parse_via_chat_gpt",
    "filesearch-gpt",
    "voice-filesearch-gpt",
    "speech_to_text",
    "text_to_speech"
  ]

  @timeout_error "Timeout: taking long to process response"

  @http_timeout 10_000
  @dns_timeout 5_000

  @doc """
  Execute a webhook action, could be either get or post for now
  """
  @spec execute(Action.t(), FlowContext.t()) :: nil | {:error, String.t()}
  def execute(action, context) do
    Glific.Metrics.increment("Webhook", context.organization_id)

    result =
      case String.downcase(action.method) do
        "get" -> method(action, context)
        "post" -> method(action, context)
        "function" -> method(action, context)
      end

    case result do
      {:error, _reason} = error -> error
      _ -> nil
    end
  end

  @doc "Record that the flow stopped waiting for this async webhook's callback."
  @spec mark_timeout(non_neg_integer()) ::
          {:ok, WebhookLog.t()} | {:error, Ecto.Changeset.t()}
  def mark_timeout(webhook_log_id), do: update_log(webhook_log_id, @timeout_error)

  # Async callbacks without a webhook_log_id (e.g. non-Kaapi resumes) skip the log write.
  @spec maybe_update_log(non_neg_integer() | nil, map() | binary()) :: any()
  defp maybe_update_log(nil, _message), do: :ok
  defp maybe_update_log(webhook_log_id, message), do: update_log(webhook_log_id, message)

  @doc """
  Update a webhook log with the given message.
  """
  @spec update_log(WebhookLog.t() | non_neg_integer, map() | binary()) ::
          {:ok, WebhookLog.t()} | {:error, Ecto.Changeset.t()}
  def update_log(webhook_log_id, message) when is_integer(webhook_log_id) do
    webhook_log = Repo.get!(WebhookLog, webhook_log_id)
    update_log(webhook_log, message)
  end

  def update_log(webhook_log, %{body: body} = message) when is_map(message) and body != nil do
    json_body =
      case Jason.decode(body) do
        {:ok, json_body} ->
          json_body

        _ ->
          nil
      end

    attrs = %{
      response_json: json_body,
      status_code: message.status
    }

    webhook_log |> WebhookLog.update_webhook_log(attrs)
  end

  # An application-level failure map (%{success: false, ...}) records a non-200 status + reason.
  def update_log(webhook_log, %{success: false} = result) do
    reason =
      Map.get(result, :reason) || Map.get(result, :error) || Map.get(result, :message)

    # reason can be a non-binary term (e.g. a decoded JSON map); to_string/1 would raise, so
    # inspect defensively via safe_inspect.
    error =
      cond do
        is_binary(reason) -> reason
        is_nil(reason) -> "Webhook failure"
        true -> Glific.SafeLog.safe_inspect(reason)
      end

    attrs = %{response_json: result, status_code: 400, error: error}

    webhook_log
    |> WebhookLog.update_webhook_log(attrs)
  end

  def update_log(webhook_log, result) when is_map(result) do
    attrs = %{response_json: result, status_code: 200}

    webhook_log
    |> WebhookLog.update_webhook_log(attrs)
  end

  def update_log(webhook_log, error_message) do
    attrs = %{
      error: error_message,
      status_code: 400
    }

    webhook_log
    |> WebhookLog.update_webhook_log(attrs)
  end

  @blank_url_error "Webhook URL can't be blank"

  @spec method(Action.t(), FlowContext.t()) :: nil | {:error, String.t()}
  defp method(action, context) do
    case Request.create_body(context, action.body) do
      {:error, message} ->
        record_enqueue_failure(action, context, %{}, action.headers, message)
        {:error, message}

      {map, body} ->
        do_oban(action, context, {map, body})
    end
  end

  @spec do_oban(Action.t(), FlowContext.t(), tuple()) :: nil | {:error, String.t()}
  defp do_oban(action, context, {map, body}) do
    parsed_attrs = Request.parse_header_and_url(action, context)

    headers = Request.add_signature(parsed_attrs.header, context.organization_id, body)
    action = Map.put(action, :url, parsed_attrs.url)

    # FUNCTION nodes use `url` as the function name; GET/POST use it as the HTTP URL.
    # A blank value is a flow-author misconfiguration. create_log/4 persists a sentinel URL
    # so MessageWorker does not MatchError; the Oban job then fails and takes Failure.
    case Request.create_log(action, map, parsed_attrs.header, context) do
      {:ok, webhook_log} ->
        if Request.blank_url?(parsed_attrs.url) do
          update_log(webhook_log, @blank_url_error)
        end

        case insert_webhook_job(action, context, body, headers, parsed_attrs, webhook_log) do
          {:ok, _job} ->
            nil

          {:error, reason} ->
            update_log(webhook_log, reason)
            {:error, reason}
        end

      {:error, changeset} ->
        reason = "Failed to create webhook log: #{inspect(changeset.errors)}"
        Glific.log_error(reason, false)
        {:error, reason}
    end
  end

  @spec insert_webhook_job(
          Action.t(),
          FlowContext.t(),
          String.t(),
          map(),
          map(),
          WebhookLog.t()
        ) :: {:ok, any()} | {:error, String.t()}
  defp insert_webhook_job(action, context, body, headers, parsed_attrs, webhook_log) do
    payload =
      %{
        method: String.downcase(action.method),
        url: parsed_attrs.url,
        result_name: action.result_name,
        body: body,
        headers: headers,
        webhook_log_id: webhook_log.id,
        flow_id: context.flow_id,
        contact_id: context.contact_id,
        # for job uniqueness
        context_id: context.id,
        context: %{id: context.id, delay: context.delay, uuids_seen: context.uuids_seen},
        organization_id: context.organization_id,
        action_id: action.uuid
      }

    create_oban_changeset(payload)
    |> Oban.insert()
    |> case do
      {:ok, %Job{conflict?: true} = response} ->
        error =
          "Message received while executing webhook. context: #{context.id} and url: #{parsed_attrs.url}"

        Glific.log_error(error, false)

        {:ok, response}

      {:ok, response} ->
        {:ok, response}

      response ->
        reason = "Failed to enqueue webhook job: #{enqueue_failure_reason(response)}"
        Glific.log_error(reason, true)
        {:error, reason}
    end
  end

  # A failed Oban insert can carry the job changeset or job args, and the args hold
  # the outbound webhook headers (including the signature). Format only a bounded
  # error kind (an atom, or the names of the changeset fields that failed) so neither
  # credentials nor request data reach Logger, AppSignal or webhook_logs.error.
  # Binary reasons and field error messages are not echoed.
  @spec enqueue_failure_reason(term()) :: String.t()
  defp enqueue_failure_reason({:error, %Ecto.Changeset{errors: errors}}),
    do: "invalid fields #{inspect(Keyword.keys(errors))}"

  defp enqueue_failure_reason({:error, reason}) when is_atom(reason), do: inspect(reason)

  defp enqueue_failure_reason({:error, reason})
       when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)),
       do: inspect(elem(reason, 0))

  defp enqueue_failure_reason(_response), do: "unknown error"

  # Persists the failure on a webhook log when possible. Uses the sentinel URL from
  # Request.create_log/4 so a blank action URL still produces an auditable row.
  @spec record_enqueue_failure(Action.t(), FlowContext.t(), map(), map(), String.t()) :: :ok
  defp record_enqueue_failure(action, context, body, headers, reason) do
    case Request.create_log(action, body, headers, context) do
      {:ok, webhook_log} ->
        update_log(webhook_log, reason)
        :ok

      {:error, changeset} ->
        Glific.log_error(
          "#{reason}; also failed creating webhook log: #{inspect(changeset.errors)}",
          false
        )

        :ok
    end
  end

  @spec do_action(String.t(), String.t(), map() | String.t(), list()) :: any
  defp do_action(method, url, body, headers) do
    if Request.blank_url?(url) do
      {:error, @blank_url_error}
    else
      do_action_dispatch(method, url, body, headers)
    end
  end

  @spec do_action_dispatch(String.t(), String.t(), map() | String.t(), list()) :: any
  defp do_action_dispatch("post", url, body, headers),
    do: public_request(:post, url, headers, body)

  # Tesla.build_url keeps the nested `a[b]=c` query encoding webhooks have always sent.
  defp do_action_dispatch("get", url, body, headers) do
    query = Enum.into(Jason.decode!(body), [])
    public_request(:get, Tesla.build_url(url, query), headers, nil)
  end

  defp do_action_dispatch("function", function, fields, headers) do
    {
      :ok,
      :function,
      dispatch_function(function, fields, headers)
    }
  rescue
    error ->
      # Webhook name is safe to log; the request payload is omitted to avoid leaking user data.
      Glific.log_exception(error)

      {:error,
       "Calling webhook function #{SafeLog.safe_inspect(function)} threw: #{Exception.message(error)}"}
  end

  # Routes a function-type webhook to the central Dispatcher when registered, else falls back to
  # Glific.Clients.webhook/2 (per-org client modules).
  @spec dispatch_function(String.t(), map(), list()) :: any()
  defp dispatch_function(function, fields, headers) do
    case Registry.lookup(function) do
      module when not is_nil(module) and is_atom(module) ->
        Dispatcher.dispatch(function, fields, headers)

      _ ->
        function |> Glific.Clients.webhook(fields) |> wrap_legacy_result()
    end
  end

  # Per-org client webhooks return a bare map; wrap it in the same typed shape registered nodes
  # use so routing and logging stay uniform. A non-map (shouldn't happen) still routes to Failure
  # via handle/3's `is_map` guard.
  @spec wrap_legacy_result(map()) :: {:ok, map()}
  defp wrap_legacy_result(value), do: {:ok, value}

  @doc """
  Standard perform method to use Oban worker
  """
  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok | {:error, String.t()} | {:snooze, pos_integer()}
  def perform(
        %Oban.Job{
          attempt: attempt,
          args:
            %{
              "method" => method,
              "url" => url,
              "result_name" => result_name,
              "body" => body,
              "headers" => headers,
              "webhook_log_id" => webhook_log_id,
              "context" => context,
              "organization_id" => organization_id
            } = args
        } = _job
      ) do
    Repo.put_process_state(organization_id)

    headers = Enum.reduce(headers, [], fn {k, v}, acc -> acc ++ [{k, v}] end)

    # Function webhooks get the decoded body enriched with flow metadata; POST/GET keep the raw
    # body string.
    enrichment = %{
      "flow_id" => args["flow_id"],
      "contact_id" => args["contact_id"],
      "webhook_log_id" => webhook_log_id,
      "result_name" => result_name
    }

    result =
      with true <- attempt > 1,
           {:ok, webhook_log} <- Repo.fetch(WebhookLog, webhook_log_id),
           true <- webhook_already_succeeded?(webhook_log) do
        {:ok, webhook_log.response_json}
      else
        _ ->
          input = action_input(method, body, enrichment)

          method
          |> do_action(url, input, headers)
          |> handle_action_response(webhook_log_id)
      end

    case result do
      {:snooze, seconds} -> {:snooze, seconds}
      _ -> handle_webhook_result(result, context, result_name, url, organization_id)
    end
  end

  # A retry only runs after something raised. Once the call's success is logged, its side effect
  # (a sent message, an external POST) already happened, so resume on the logged result instead
  # of repeating the call.
  @spec webhook_already_succeeded?(WebhookLog.t()) :: boolean()
  defp webhook_already_succeeded?(%WebhookLog{status_code: status, response_json: response}),
    do: status in 200..299 and is_map(response)

  @spec handle_action_response(any(), non_neg_integer()) :: any()
  # Propagate a rate-limit snooze to Oban without logging or routing the flow.
  defp handle_action_response({:ok, :function, {:snooze, _seconds} = snooze}, _webhook_log_id),
    do: snooze

  defp handle_action_response({:ok, :function, function_result}, webhook_log_id) do
    log_function_result(webhook_log_id, function_result)
    function_result
  end

  defp handle_action_response({:ok, %Req.Response{status: status} = message}, webhook_log_id)
       when status in 200..299,
       do: decode_success_response(message, webhook_log_id)

  defp handle_action_response({:ok, %Req.Response{} = message}, webhook_log_id) do
    update_log(webhook_log_id, "Did not return a 200..299 status code" <> message.body)
    {:error, :unknown, "Webhook did not return a 200..299 status code"}
  end

  defp handle_action_response({:error, %ReqSSRF.BlockedError{reason: reason}}, webhook_log_id)
       when reason not in [:unresolvable_host, :resolution_failed] do
    message = "Webhook URL must be a public http or https address"
    update_log(webhook_log_id, message)
    {:error, :unknown, message}
  end

  defp handle_action_response({:error, %{__exception__: true} = exception}, webhook_log_id) do
    reason = Exception.message(exception)
    update_log(webhook_log_id, reason)
    {:error, :unknown, reason}
  end

  defp handle_action_response({:error, error_message}, webhook_log_id) do
    reason = SafeLog.safe_inspect(error_message)
    update_log(webhook_log_id, reason)
    {:error, :unknown, reason}
  end

  # Logs the unwrapped value of a function webhook's typed result (registered node or wrapped
  # per-org client) to the WebhookLog. A snooze is not logged — the job just reschedules.
  @spec log_function_result(non_neg_integer(), any()) :: any()
  defp log_function_result(webhook_log_id, {:ok, value}), do: update_log(webhook_log_id, value)

  defp log_function_result(webhook_log_id, {:error, _type, reason}),
    do: update_log(webhook_log_id, reason)

  defp log_function_result(_webhook_log_id, {:snooze, _seconds}), do: :ok

  # Decodes a 2xx POST/GET response body into a typed `{:ok, map} | {:error, ...}`. A JSON list is
  # indexed into a map; an undecodable body or non-object routes the flow to Failure.
  @spec decode_success_response(Req.Response.t(), non_neg_integer() | nil) :: any()
  defp decode_success_response(message, webhook_log_id) do
    case Jason.decode(message.body) do
      {:ok, list_response} when is_list(list_response) ->
        list_response = format_response(list_response)
        updated_message = Map.put(message, :body, Jason.encode!(list_response))
        update_log(webhook_log_id, updated_message)
        {:ok, list_response}

      {:ok, json_response} ->
        update_log(webhook_log_id, message)
        wrap_decoded_response(format_response(json_response))

      {:error, _error} ->
        update_log(webhook_log_id, "Could not decode message body: " <> message.body)
        {:error, :unknown, "Webhook response body could not be decoded"}
    end
  end

  # ReqSSRF checks the URL and PinnedAdapter connects only to the public address it resolved, so a
  # flow cannot reach loopback, private networks or cloud metadata, even through DNS rebinding.
  # Redirects are not followed and certificates are not verified, as with the Tesla client before.
  @spec public_request(:get | :post, String.t(), list(), String.t() | nil) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  defp public_request(method, url, headers, body) do
    options = Application.get_env(:glific, :webhook_request, [])
    ssrf_options = Keyword.merge([timeout: @dns_timeout], Keyword.get(options, :ssrf, []))

    [
      method: method,
      url: url,
      headers: headers,
      body: body,
      adapter: PinnedAdapter,
      decode_body: false,
      retry: false,
      redirect: false
    ]
    |> Keyword.merge(Keyword.get(options, :req, []))
    |> Req.new()
    |> PinnedAdapter.put_options(
      [verify: :verify_none, receive_timeout: @http_timeout, dns_timeout: @dns_timeout] ++
        Keyword.take(ssrf_options, [:resolver])
    )
    |> ReqSSRF.attach(ssrf_options)
    |> Req.request()
  end

  # format_response can yield a non-map (a scalar JSON body); only a map routes to Success.
  @spec wrap_decoded_response(any()) :: {:ok, map()} | {:error, atom(), String.t()}
  defp wrap_decoded_response(response) when is_map(response), do: {:ok, response}

  defp wrap_decoded_response(_response),
    do: {:error, :unknown, "Webhook response was not a JSON object"}

  @spec action_input(String.t(), String.t(), map()) :: map() | String.t()
  defp action_input("function", body, enrichment),
    do: body |> Jason.decode!() |> Map.merge(enrichment)

  defp action_input(_method, body, _enrichment), do: body

  # For async webhooks a successful ack leaves the flow parked (the callback resumes it via
  # FlowResumeController); a failure wakes it on the Failure branch. Sync webhooks resume now.
  @spec handle_webhook_result(any(), map(), String.t(), String.t(), non_neg_integer()) :: :ok
  defp handle_webhook_result(result, context, result_name, url, organization_id) do
    if Registry.async?(url) do
      case result do
        {:ok, _ack} -> :ok
        _ -> wake_with_failure(context, organization_id)
      end
    else
      handle(result, context, result_name)
    end
  end

  # Wakes a parked flow on the Failure branch (used when an async webhook fails to dispatch).
  @spec wake_with_failure(map(), non_neg_integer()) :: :ok
  defp wake_with_failure(context_data, organization_id) do
    context =
      Repo.get!(FlowContext, context_data["id"])
      |> Repo.preload(:flow)
      |> Map.put(:delay, context_data["delay"] || 0)
      |> Map.put(:uuids_seen, context_data["uuids_seen"])

    message = Messages.create_temp_message(organization_id, "Failure")
    FlowContext.wakeup_one(context, message)
    :ok
  end

  # Routes a sync webhook result: `{:ok, map}` (with a result_name) stores the map and takes the
  # Success branch; every other shape takes Failure.
  @spec handle(any(), map(), String.t() | nil) :: :ok
  defp handle(result, context_data, result_name) do
    context_id = context_data["id"]

    context =
      Repo.get!(FlowContext, context_id)
      |> Repo.preload(:flow)
      |> Map.put(:delay, context_data["delay"] || 0)
      |> Map.put(:uuids_seen, context_data["uuids_seen"])

    {context, message} =
      case result do
        {:ok, value} when is_map(value) and not is_nil(result_name) ->
          {
            FlowContext.update_results(
              context,
              %{result_name => Map.put(value, :inserted_at, DateTime.utc_now())}
            ),
            Messages.create_temp_message(context.organization_id, "Success")
          }

        _ ->
          {context, Messages.create_temp_message(context.organization_id, "Failure")}
      end

    FlowContext.wakeup_one(context, message)
    :ok
  end

  @spec format_response(any()) :: any()
  defp format_response(response_json) when is_list(response_json) do
    Enum.with_index(response_json)
    |> Enum.map(fn {value, index} ->
      {index, format_response(value)}
    end)
    |> Enum.into(%{})
  end

  defp format_response(response_json) when is_map(response_json) do
    response_json
    |> Enum.map(fn {key, value} -> {key, format_response(value)} end)
    |> Enum.into(%{})
  end

  defp format_response(response_json), do: response_json

  @spec create_oban_changeset(map()) :: Oban.Job.changeset()
  defp create_oban_changeset(%{url: "create_certificate"} = payload) do
    __MODULE__.new(payload,
      queue: :custom_certificate
    )
  end

  defp create_oban_changeset(%{url: url} = payload) when url in @non_unique_urls do
    __MODULE__.new(payload,
      queue: :gpt_webhook_queue,
      unique: nil
    )
  end

  defp create_oban_changeset(payload), do: __MODULE__.new(payload)

  # --------------------------------------------------------------------------
  # Async callback resume — the inbound counterpart of execute/2 + perform/1. The controller
  # parses the callback and uploads any TTS audio, then hands off to resume/3; validation,
  # logging, telemetry and the actual flow resume all live here.
  # --------------------------------------------------------------------------

  @doc """
  Resume a flow parked on any async webhook, from the parsed Kaapi callback.

  The caller must have checked the callback with `valid_callback?/2` first -- this function
  trusts `response` and does not re-verify the signature.
  """
  @spec resume(non_neg_integer(), map(), map()) :: :ok
  def resume(organization_id, result, response) do
    with_contact(organization_id, response, fn contact ->
      resume(organization_id, result, response, contact)
    end)
  end

  @doc "Check the HMAC signature on a parsed async callback, logging any rejection."
  @spec valid_callback?(non_neg_integer(), map()) :: boolean()
  def valid_callback?(organization_id, response) do
    if validate_request(organization_id, response) do
      true
    else
      Logger.warning(
        "Flow resume validation failed: organization_id=#{organization_id}, " <>
          "flow_id=#{SafeLog.safe_inspect(response["flow_id"])}, " <>
          "contact_id=#{SafeLog.safe_inspect(response["contact_id"])}"
      )

      false
    end
  end

  # Restores tenant context and resolves the contact before running `fun`. The signature is
  # checked by the caller via valid_callback?/2, ahead of any expensive work.
  @spec with_contact(non_neg_integer(), map(), (Contact.t() -> any())) :: :ok
  defp with_contact(organization_id, response, fun) do
    Repo.put_process_state(organization_id)
    organization = Partners.organization(organization_id)

    case Repo.fetch_by(Contact, %{
           id: response["contact_id"],
           organization_id: organization.id
         }) do
      {:ok, contact} ->
        fun.(contact)

      {:error, reason} ->
        Logger.warning("Flow resume contact lookup failed: #{SafeLog.safe_inspect(reason)}")
    end

    :ok
  end

  # A callback resumes only the context still parked on its own call. A late, duplicate or stale
  # callback is dropped whole, or it would hand its result to whichever async call the contact's
  # flow is parked on now.
  @spec resume(non_neg_integer(), map(), map(), Contact.t()) :: :ok
  defp resume(organization_id, result, response, contact) do
    webhook_log_id = response["webhook_log_id"]

    case awaiting_context(organization_id, contact, response, webhook_log_id) do
      nil ->
        Instrumentation.track_dropped_callback(response["webhook_name"])

        Logger.info(
          "Dropping async webhook callback with no flow awaiting it: webhook_log_id=#{webhook_log_id}"
        )

        maybe_record_llm_call(organization_id, result, response)

      context ->
        resume_flow(organization_id, result, response, contact, context)
    end

    :ok
  end

  # A callback without a webhook_log_id (anything other than Kaapi) may resume only a flow that
  # is not waiting on an async call, so it can never answer a Kaapi call it did not make.
  @spec awaiting_context(non_neg_integer(), Contact.t(), map(), non_neg_integer() | nil) ::
          FlowContext.t() | nil
  defp awaiting_context(organization_id, contact, response, nil) do
    Instrumentation.track_callback_without_log_id(organization_id, response["webhook_name"])
    FlowContext.await_result_context(contact.id, response["flow_id"])
  end

  defp awaiting_context(_organization_id, contact, response, webhook_log_id),
    do: FlowContext.await_webhook_context(contact.id, response["flow_id"], webhook_log_id)

  @spec resume_flow(non_neg_integer(), map(), map(), Contact.t(), FlowContext.t()) :: :ok
  defp resume_flow(organization_id, result, response, contact, context) do
    maybe_update_log(
      response["webhook_log_id"],
      KaapiChain.append_callback_result(
        response["webhook_log_id"],
        callback_log_message(result, response)
      )
    )

    shaped = Dispatcher.callback(response["webhook_name"], result, response)

    response_key = response["result_name"] || "response"

    FlowContext.resume_contact_flow(
      contact,
      context,
      %{response_key => shaped},
      resume_message(result, response, organization_id)
    )
    |> report_resume_error(response)

    maybe_record_llm_call(organization_id, result, response)
  end

  # Only filesearch-gpt calls are recorded, matching the row inserted at send.
  @spec maybe_record_llm_call(non_neg_integer(), map(), map()) :: :ok
  defp maybe_record_llm_call(organization_id, result, %{"call_type" => "llm"} = response) do
    case LlmCalls.update_llm_call_from_callback(organization_id, result, response) do
      {:ok, _llm_call} ->
        :ok

      {:error, changeset} ->
        Glific.log_error(
          "Failed to record LLM call for org_id=#{organization_id}: #{SafeLog.safe_inspect(changeset.errors)}"
        )

        :ok
    end
  end

  defp maybe_record_llm_call(_organization_id, _result, _response), do: :ok

  # Route on the response-first outcome (a failed TTS upload overwrites it to success=false, so it
  # goes to Failure even though Kaapi reported success). nil keeps compatibility with non-Kaapi
  # webhook responses (falls back to default behavior).
  @spec resume_message(map(), map(), non_neg_integer()) :: Messages.Message.t() | nil
  defp resume_message(result, response, organization_id) do
    case {Map.get(response, "success", result["success"]), response["webhook_log_id"]} do
      {true, nil} -> Messages.create_temp_message(organization_id, "No Response")
      {true, _} -> Messages.create_temp_message(organization_id, "Success")
      {false, _} -> Messages.create_temp_message(organization_id, "Failure")
      _ -> nil
    end
  end

  # Resume failures are reported to AppSignal via Instrumentation, which already logs.
  @spec report_resume_error(tuple(), map()) :: :ok
  defp report_resume_error({:ok, _context, _messages}, _response), do: :ok

  defp report_resume_error({:error, reason}, response),
    do: Instrumentation.report_resume_failure(response, reason)

  @doc """
  Parse the raw Kaapi/external callback body into the internal response map
  consumed by `resume/3`.
  """
  # New format from filesearch-gpt (/api/v1/llm/call): metadata (org_id, flow_id, signature) is
  # in result["metadata"]; response_id/conversation_id maps to thread_id; for TTS, "message"
  # holds raw base64 with "output_type" set so maybe_upload_tts_audio/1 can upload it to GCS.
  @spec parse_callback_response(map()) :: map()
  def parse_callback_response(%{"metadata" => metadata, "data" => data})
      when is_map(metadata) and map_size(metadata) > 0 do
    response_data = get_in(data || %{}, ["response"]) || %{}
    output = get_in(response_data, ["output"]) || %{}
    output_type = get_in(output, ["type"])
    conversation_id = response_data["conversation_id"]

    message = get_in(output, ["content", "value"]) |> sanitize_kaapi_wording()

    metadata
    |> Map.put("thread_id", conversation_id)
    |> Map.put("output_type", output_type)
    |> Map.put("message", message)
    |> Map.put("block_index", data["block_index"])
    |> Map.put("total_blocks", data["total_blocks"])
  end

  # Fallback for unexpected formats
  def parse_callback_response(result) do
    Logger.warning(
      "Unexpected callback response format received from Kaapi or external service: #{SafeLog.safe_inspect(result)}"
    )

    %{}
  end

  # Read the outcome from `response` first, falling back to the raw `result`: normally they agree,
  # but a failed TTS upload overwrites `response` with success=false so the log records the real
  # failure even though Kaapi's `result` reported success.
  @spec callback_log_message(map(), map()) :: map()
  defp callback_log_message(result, response) do
    %{
      success: Map.get(response, "success", result["success"]),
      message: response["message"] || sanitize_kaapi_wording(result["error"]),
      error_type: Map.get(response, "error_type", result["error_type"]),
      reason: sanitize_kaapi_wording(Map.get(response, "reason", result["reason"])),
      thread_id: response["thread_id"]
    }
  end

  # Kaapi's error copy sometimes tells the user to "contact Kaapi" — an internal AI service NGO
  # staff have no way to reach. Point them to Glific support instead.
  @spec sanitize_kaapi_wording(String.t() | nil) :: String.t() | nil
  defp sanitize_kaapi_wording(text) when is_binary(text),
    do: String.replace(text, "contact Kaapi", "contact the Glific Team")

  defp sanitize_kaapi_wording(text), do: text

  @doc """
  Upload base64 TTS audio (when present) to GCS, replacing the inline payload
  with the media URL. Called from the request process so large binaries are not
  copied into the supervised resume task.
  """
  @spec maybe_upload_tts_audio(map()) :: map()
  def maybe_upload_tts_audio(%{"output_type" => "audio", "message" => base64_audio} = response) do
    {:ok, organization_id} = response["organization_id"] |> Glific.parse_maybe_integer()

    case upload_tts_audio(base64_audio, organization_id) do
      {:ok, media_url} ->
        Map.put(response, "message", media_url)

      {:error, reason} ->
        # Kaapi reported success, but with no stored audio there's nothing to resume with. Overwrite
        # the response outcome to a failure so the normal log/routing path records it and routes to
        # Failure — rather than silently resuming success=true with a nil message.
        response
        |> Map.put("message", nil)
        |> Map.put("success", false)
        |> Map.put("error_type", "tts_upload_failed")
        |> Map.put("reason", reason)
    end
  end

  def maybe_upload_tts_audio(response), do: response

  @spec upload_tts_audio(String.t() | nil, non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp upload_tts_audio(nil, _organization_id), do: {:error, "No TTS audio content received"}

  defp upload_tts_audio(base64_audio, organization_id) do
    uuid = Ecto.UUID.generate()
    remote_name = "Kaapi/outbound/#{uuid}.mp3"
    mp3_file = Path.join(System.tmp_dir!(), "#{uuid}.mp3")

    with {:ok, decoded_audio} <- Base.decode64(base64_audio),
         :ok <- File.write(mp3_file, decoded_audio),
         {:ok, media_meta} <- GcsWorker.upload_media(mp3_file, remote_name, organization_id) do
      File.rm(mp3_file)
      {:ok, media_meta.url}
    else
      # Surface the actual failure rather than assuming "GCS not enabled": Base.decode64
      # returns :error; GcsWorker.upload_media returns {:error, reason} with the real cause.
      :error ->
        File.rm(mp3_file)
        {:error, "TTS audio is not valid base64"}

      {:error, reason} ->
        File.rm(mp3_file)
        message = if is_binary(reason), do: reason, else: SafeLog.safe_inspect(reason)
        {:error, message}
    end
  end

  @spec validate_request(non_neg_integer(), map()) :: boolean()
  defp validate_request(_new_organization_id, fields) when map_size(fields) == 0,
    do: false

  defp validate_request(new_organization_id, fields) do
    if missing_callback_fields?(fields),
      do: false,
      else: do_validate_request(new_organization_id, fields)
  end

  @spec missing_callback_fields?(map()) :: boolean()
  defp missing_callback_fields?(fields) do
    Enum.any?(
      ["organization_id", "flow_id", "contact_id", "timestamp", "signature"],
      &is_nil(Map.get(fields, &1))
    )
  end

  @spec do_validate_request(non_neg_integer(), map()) :: boolean()
  defp do_validate_request(new_organization_id, fields) do
    do_validate_signature(
      new_organization_id,
      fields["flow_id"],
      fields["contact_id"],
      fields["organization_id"],
      fields["timestamp"],
      fields["signature"]
    )
  end

  @spec do_validate_signature(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          integer(),
          String.t()
        ) :: boolean()
  defp do_validate_signature(
         new_organization_id,
         flow_id,
         contact_id,
         organization_id,
         timestamp,
         signature
       ) do
    signature_payload = %{
      "organization_id" => organization_id,
      "flow_id" => flow_id,
      "contact_id" => contact_id,
      "timestamp" => timestamp
    }

    new_signature =
      Glific.signature(
        organization_id,
        Jason.encode!(signature_payload),
        timestamp
      )

    new_timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

    cond do
      new_organization_id != organization_id -> false
      new_signature != signature -> false
      new_timestamp > timestamp + 15 * 60 * 1_000_000 -> false
      true -> true
    end
  end
end
