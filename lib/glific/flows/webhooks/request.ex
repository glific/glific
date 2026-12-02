defmodule Glific.Flows.Webhooks.Request do
  @moduledoc """
  Shared request-building helpers for flow webhooks, used by `Glific.Flows.Webhook`
  when enqueuing a webhook node: creating the `WebhookLog` row, interpolating the
  action body/headers/URL against the flow context, and signing the payload.

  These are plain helpers — dispatch, instrumentation, and flow-resume handling live
  in `Glific.Flows.Webhooks.{Dispatcher, Instrumentation}` and `Glific.Flows.Webhook`.
  """

  use Gettext, backend: GlificWeb.Gettext

  alias Glific.Flows.{Action, FlowContext, MessageVarParser, WebhookLog}
  alias Glific.Flows.Webhook.HeaderRedactor
  alias Glific.Repo

  # FUNCTION webhooks store the function name in `url`; GET/POST store the HTTP URL.
  # Either way the log schema requires a non-blank value, so a misconfigured blank
  # action still gets a sentinel so `create_log/4` can persist the failure reason
  # instead of MatchError-crashing MessageWorker.
  @missing_url "(missing)"

  @doc """
  Creates a WebhookLog row for the given action and context. Called before
  enqueueing the webhook job so the log id can be embedded in the job args and
  callback metadata.

  Returns `{:ok, log}` on success. On changeset failure returns `{:error, changeset}`
  without raising, so callers can take the webhook Failure exit instead of crashing
  the worker (e.g. a blank URL that still somehow fails after sentinel substitution).
  """
  @spec create_log(Action.t(), map(), map(), FlowContext.t()) ::
          {:ok, WebhookLog.t()} | {:error, Ecto.Changeset.t()}
  def create_log(action, body, headers, context) do
    %{
      request_json: body,
      request_headers: HeaderRedactor.redact(headers),
      url: url_for_log(action.url),
      method: action.method,
      organization_id: context.organization_id,
      flow_id: context.flow_id,
      contact_id: context.contact_id,
      wa_group_id: context.wa_group_id,
      flow_context_id: context.id
    }
    |> WebhookLog.create_webhook_log()
  end

  @doc """
  True when the webhook URL / function name is missing after template parsing.
  FUNCTION nodes need a function name in the URL field; GET/POST need an HTTP URL.
  """
  @spec blank_url?(String.t() | nil) :: boolean()
  def blank_url?(url) when is_binary(url), do: String.trim(url) == ""
  def blank_url?(_url), do: true

  @doc """
  Builds the request body for a webhook action by decoding and interpolating the
  action's JSON body template with flow context variables.

  Returns `{fields_map, json_string}` on success or `{:error, message}` on failure.
  """
  @spec create_body(FlowContext.t(), String.t()) :: {map(), String.t()} | {:error, String.t()}
  def create_body(_context, action_body) when action_body in [nil, ""], do: {%{}, "{}"}

  def create_body(context, action_body) do
    case Jason.decode(action_body) do
      {:ok, action_body_map} ->
        do_create_body(context, action_body_map)

      _ ->
        # Don't log the raw body — it may contain user data.
        Glific.log_error("Error in decoding webhook body", false)

        {:error,
         dgettext(
           "errors",
           "Error in decoding webhook body. Please check the json body in floweditor"
         )}
    end
  end

  @doc """
  Parses the action's header and URL templates against flow context variables.
  Returns `%{header: map(), url: String.t()}`.
  """
  @spec parse_header_and_url(Action.t(), FlowContext.t()) :: map()
  def parse_header_and_url(action, context) do
    fields = FlowContext.get_vars_to_parse(context)
    header = MessageVarParser.parse_map(action.headers, fields)
    url = MessageVarParser.parse(action.url, fields)
    %{header: header, url: url}
  end

  @doc """
  Adds an HMAC signature header to the given headers map. Used to authenticate
  webhook callbacks.
  """
  @spec add_signature(map() | nil, non_neg_integer(), String.t()) :: map()
  def add_signature(headers, organization_id, body) do
    now = System.system_time(:second)
    sig = "t=#{now},v1=#{Glific.signature(organization_id, body, now)}"
    Map.put(headers || %{}, :"X-Glific-Signature", sig)
  end

  # ---- Private helpers --------------------------------------------------

  @spec url_for_log(String.t() | nil) :: String.t()
  defp url_for_log(url) do
    if blank_url?(url), do: @missing_url, else: url
  end

  @spec do_create_body(FlowContext.t(), map()) :: {map(), String.t()} | {:error, String.t()}
  defp do_create_body(context, action_body_map) do
    default_payload = %{
      contact: get_contact(context),
      wa_group: get_wa_group(context),
      results: context.results,
      flow: %{name: context.flow.name, id: context.flow.id}
    }

    fields = FlowContext.get_vars_to_parse(context)

    action_body_map =
      MessageVarParser.parse_map(action_body_map, fields)
      |> Enum.map(fn
        {k, "@contact"} -> {k, default_payload.contact}
        {k, "@wa_group"} -> {k, default_payload.wa_group}
        {k, "@results"} -> {k, default_payload.results}
        {k, v} -> {k, v}
      end)
      |> Enum.into(%{})
      |> Map.put("organization_id", context.organization_id)

    case Jason.encode(action_body_map) do
      {:ok, action_body} ->
        {action_body_map, action_body}

      _ ->
        # Don't log the raw body — it may contain user data.
        Glific.log_error("Error in encoding webhook body", false)

        {:error,
         dgettext(
           "errors",
           "Error in encoding webhook body. Please check the json body in floweditor"
         )}
    end
  end

  @spec get_contact(FlowContext.t()) :: map()
  defp get_contact(%FlowContext{contact_id: contact_id} = context) when contact_id != nil do
    %{
      id: context.contact.id,
      name: context.contact.name,
      phone: context.contact.phone,
      fields: context.contact.fields
    }
  end

  defp get_contact(_context), do: %{}

  @spec get_wa_group(FlowContext.t()) :: map()
  defp get_wa_group(%FlowContext{wa_group_id: wa_group_id} = context)
       when wa_group_id != nil do
    wa_group = Repo.preload(context.wa_group, :primary_phone)

    %{
      id: context.wa_group.id,
      label: context.wa_group.label,
      wa_managed_phone_id: wa_group.primary_phone && wa_group.primary_phone.id
    }
  end

  defp get_wa_group(_context), do: %{}
end
