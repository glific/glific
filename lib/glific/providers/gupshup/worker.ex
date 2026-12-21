defmodule Glific.Providers.Gupshup.Worker do
  @moduledoc """
  A worker to handle send message processes
  """

  use Oban.Worker,
    queue: :gupshup,
    max_attempts: 2,
    priority: 0

  alias Glific.{
    Contacts,
    Flags,
    Messages.Message,
    Partners,
    Partners.Organization,
    Providers.Gupshup.ApiClient,
    Providers.Gupshup.PartnerAPI,
    Providers.Gupshup.ResponseHandler,
    Providers.Gupshup.V3,
    Providers.Gupshup.V3.SessionPayload,
    Providers.Gupshup.V3.TemplatePayload,
    Providers.Worker,
    Repo,
    Settings.Language,
    Templates.SessionTemplate,
    WhatsappFormsResponses
  }

  @doc """
  Creates a Oban job changeset with args and Oban job options
  """
  @spec create_changeset(map(), Keyword.t()) :: Oban.Job.changeset()
  def create_changeset(args, opts) do
    if FunWithFlags.enabled?(
         :high_trigger_tps_enabled,
         for: %{organization_id: args.message.organization_id}
       ) do
      __MODULE__.new(
        args,
        Keyword.merge(opts, queue: :gupshup_high_tps)
      )
    else
      __MODULE__.new(args, opts)
    end
  end

  @doc """
  Standard perform method to use Oban worker
  """
  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok | {:error, String.t()} | {:snooze, pos_integer()}
  def perform(%Oban.Job{args: %{"message" => message}} = job) do
    organization = Partners.organization(message["organization_id"])

    if is_nil(organization.services["bsp"]) do
      Worker.handle_credential_error(message)
    else
      perform(job, organization)
    end
  end

  @spec perform(Oban.Job.t(), Organization.t()) ::
          :ok | {:error, String.t()} | {:snooze, pos_integer()}
  defp perform(
         %Oban.Job{args: %{"message" => message, "payload" => payload, "attrs" => attrs}},
         organization
       ) do
    # ensure that we are under the rate limit, all rate limits are in requests/minutes
    # Refactoring because of credo warning
    case ExRated.check_rate(
           organization.shortcode,
           # the bsp limit is per organization per shortcode
           1000,
           organization.services["bsp"].keys["bsp_limit"]
         ) do
      {:ok, _} ->
        if Contacts.simulator_contact?(payload["destination"]) do
          Worker.process_simulator(message)
        else
          process_gupshup(organization.id, payload, message, attrs)
        end

      _ ->
        Worker.default_send_rate_handler()
    end
  end

  @spec process_gupshup(non_neg_integer(), map(), Message.t(), map()) ::
          {:ok, Message.t()} | {:error, String.t()}
  defp process_gupshup(org_id, payload, message, %{"is_hsm" => true} = attrs) do
    cond do
      attrs["button_type"] == "whatsapp_form" and v3_template_enabled?(org_id) ->
        send_v3_template(org_id, payload, message, attrs)

      Map.has_key?(attrs, "template_uuid") ->
        send_v2_template(org_id, payload, message, attrs)

      # is_hsm alone also marks a plain message sent as HSM; only template sends carry template_uuid.
      true ->
        send_message(org_id, payload, message)
    end
  end

  defp process_gupshup(org_id, payload, message, _attrs),
    do: send_message(org_id, payload, message)

  @spec v3_template_enabled?(non_neg_integer()) :: boolean()
  defp v3_template_enabled?(org_id) do
    organization = Partners.organization(org_id)
    Flags.get_flag_enabled(:is_gupshup_v3_template_enabled, organization)
  end

  @spec send_message(non_neg_integer(), map(), map()) :: :ok | {:error, String.t()}
  defp send_message(org_id, payload, message) do
    org_id
    |> deliver_session_message(payload)
    |> ResponseHandler.handle_response(message)
  end

  # Gupshup stops accepting app API keys on api.gupshup.io from 1 April 2027; the flag moves
  # one organization at a time onto the V3 message API and the universal token.
  @spec deliver_session_message(non_neg_integer(), map()) ::
          {:ok, Tesla.Env.t() | Req.Response.t()} | {:error, any()}
  defp deliver_session_message(org_id, payload) do
    organization = Partners.organization(org_id)

    with true <- Flags.get_flag_enabled(:is_gupshup_v3_session_message_enabled, organization),
         {:ok, body} <- SessionPayload.build(payload) do
      V3.ApiClient.send_message(org_id, body)
    else
      _v1 -> ApiClient.send_message(org_id, payload)
    end
  end

  @spec send_v2_template(non_neg_integer(), map(), map(), map()) ::
          :ok | {:error, String.t()}
  defp send_v2_template(org_id, payload, message, %{
         "params" => params,
         "template_uuid" => template_uuid,
         "template_type" => template_type
       }) do
    template_payload =
      %{
        "source" => payload["source"],
        "destination" => payload["destination"],
        "template" => Jason.encode!(%{"id" => template_uuid, "params" => params}),
        "src.name" => payload["src.name"]
      }
      |> check_media_template(payload, template_type)

    PartnerAPI.send_template(
      org_id,
      template_payload
    )
    |> ResponseHandler.handle_response(message)
  end

  @spec send_v3_template(non_neg_integer(), map(), map(), map()) ::
          :ok | {:error, String.t()}
  defp send_v3_template(org_id, payload, message, attrs) do
    template =
      SessionTemplate
      |> Repo.get!(attrs["template_id"])
      |> Repo.preload(:language)

    with {:ok, language} <- template_language(template, attrs["template_uuid"]) do
      body =
        TemplatePayload.build(template, %{
          destination: payload["destination"],
          language: language,
          params: attrs["params"],
          media: template_media(payload, attrs["template_type"]),
          flow_token: WhatsappFormsResponses.encode_flow_token(message["id"])
        })

      V3.ApiClient.send_message(org_id, body)
    end
    |> ResponseHandler.handle_response(message)
  end

  # A translated template is sent with its translation's uuid, keyed by language id.
  @spec template_language(SessionTemplate.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp template_language(%{uuid: uuid} = template, uuid), do: {:ok, template.language.locale}

  defp template_language(template, template_uuid) do
    template.translations
    |> Enum.find(fn {_language_id, translation} -> translation["uuid"] == template_uuid end)
    |> case do
      {language_id, _translation} ->
        language = Repo.get!(Language, language_id)
        {:ok, language.locale}

      nil ->
        {:error, "Template translation #{template_uuid} not found"}
    end
  end

  @spec template_media(map(), String.t()) :: {String.t(), map()} | nil
  defp template_media(payload, template_type)
       when template_type in ["image", "video", "document"],
       do: {template_type, create_template_type_data(payload, template_type)}

  defp template_media(_payload, _template_type), do: nil

  @spec check_media_template(map(), map(), String.t()) :: map()
  defp check_media_template(template_payload, payload, template_type)
       when template_type in ["image", "video", "document"] do
    template_payload
    |> Map.merge(%{
      "message" =>
        Jason.encode!(%{
          "type" => template_type,
          template_type => create_template_type_data(payload, template_type)
        })
    })
  end

  defp check_media_template(template_payload, _payload, _template_type), do: template_payload

  @spec parse_media_url(map(), String.t()) :: String.t()
  defp parse_media_url(template_payload, template_type) when template_type in ["image"],
    do: Jason.decode!(template_payload["message"])["originalUrl"]

  defp parse_media_url(template_payload, template_type)
       when template_type in ["video", "document"],
       do: Jason.decode!(template_payload["message"])["url"]

  @spec create_template_type_data(map(), String.t()) :: map()
  defp create_template_type_data(payload, template_type) do
    %{
      "link" => parse_media_url(payload, template_type)
    }
    |> maybe_add_filename(payload, template_type)
  end

  @spec maybe_add_filename(map(), map(), String.t()) :: map()
  defp maybe_add_filename(template_type_data, payload, template_type)
       when template_type in ["document"] do
    Map.put(template_type_data, "filename", Jason.decode!(payload["message"])["filename"])
  end

  defp maybe_add_filename(template_type_data, _, _), do: template_type_data
end
