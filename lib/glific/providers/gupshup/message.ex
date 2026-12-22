defmodule Glific.Providers.Gupshup.Message do
  @moduledoc """
  Message API layer between application and Gupshup
  """

  @behaviour Glific.Providers.MessageBehaviour

  alias Glific.{
    Communications,
    Contacts,
    Contacts.Contact,
    Messages.Message,
    Partners,
    Providers.Gupshup.ApiClient,
    Providers.Gupshup.Instrumentation,
    Providers.Gupshup.PartnerAPI,
    Repo,
    Templates.SessionTemplate
  }

  require Logger

  @channel "whatsapp"

  @doc false
  @spec send_text(Message.t(), map()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()} | {:error, String.t()}
  def send_text(message, attrs \\ %{}) do
    %{type: :text, text: message.body, isHSM: message.is_hsm, previewUrl: true}
    |> check_size()
    |> send_message(message, attrs)
  end

  @doc false
  @spec send_image(Message.t(), map()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()} | {:error, String.t()}
  def send_image(message, attrs \\ %{}) do
    message_media = message.media

    %{
      type: :image,
      originalUrl: message_media.source_url,
      previewUrl: message_media.url,
      caption: caption(message_media.caption)
    }
    |> check_size()
    |> send_message(message, attrs)
  end

  @doc false

  @spec send_audio(Message.t(), map()) :: {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def send_audio(message, attrs \\ %{}) do
    message_media = message.media

    %{
      type: :audio,
      url: message_media.source_url
    }
    |> send_message(message, attrs)
  end

  @doc false
  @spec send_video(Message.t(), map()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()} | {:error, String.t()}
  def send_video(message, attrs \\ %{}) do
    message_media = message.media

    %{
      type: :video,
      url: message_media.source_url,
      caption: caption(message_media.caption)
    }
    |> check_size()
    |> send_message(message, attrs)
  end

  @doc false
  @spec send_document(Message.t(), map()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def send_document(message, attrs \\ %{}) do
    message_media = message.media

    %{
      type: :file,
      url: message_media.source_url,
      filename: message_media.caption
    }
    |> send_message(message, attrs)
  end

  @doc false
  @spec send_sticker(Message.t(), map()) :: {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def send_sticker(message, attrs \\ %{}) do
    message_media = message.media

    %{
      type: :sticker,
      url: message_media.url
    }
    |> send_message(message, attrs)
  end

  @doc false
  @spec send_interactive(Message.t(), map()) :: {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def send_interactive(message, attrs \\ %{}) do
    message.interactive_content
    |> Map.merge(%{type: message.type})
    |> send_message(message, attrs)
  end

  @doc "Sends a text to the contact in the calling process, without a message or a job."
  @spec post_text(Contact.t(), String.t()) :: {:ok, any()} | {:error, any()}
  def post_text(contact, text) do
    with {:ok, params} <- post_params(contact) do
      message = Jason.encode!(%{type: :text, text: text, isHSM: false, previewUrl: true})

      contact.organization_id
      |> ApiClient.send_message(Map.merge(params, %{"channel" => @channel, "message" => message}))
      |> handle_post(contact.organization_id, false)
    end
  end

  @doc "Sends a template to the contact in the calling process, without a message or a job."
  @spec post_template(Contact.t(), SessionTemplate.t() | map(), [String.t()]) ::
          {:ok, any()} | {:error, any()}
  def post_template(contact, template, template_params) do
    with {:ok, params} <- post_params(contact) do
      template = Jason.encode!(%{"id" => template.uuid, "params" => template_params})

      contact.organization_id
      |> PartnerAPI.send_template(Map.put(params, "template", template))
      |> handle_post(contact.organization_id, true)
    end
  end

  @spec post_params(Contact.t()) :: {:ok, map()} | {:error, :no_phone}
  defp post_params(contact) do
    with {:ok, destination} <- Contacts.whatsapp_phone(contact) do
      organization = Partners.organization(contact.organization_id)

      {:ok,
       %{
         "source" => organization.contact.phone,
         "src.name" => organization.services["bsp"].secrets["app_name"],
         "destination" => destination
       }}
    end
  end

  @spec handle_post(Tesla.Env.result() | {:error, any()}, non_neg_integer(), boolean()) ::
          {:ok, any()} | {:error, any()}
  defp handle_post({:ok, %Tesla.Env{status: status, body: body}}, organization_id, is_hsm)
       when status in 200..299 do
    Instrumentation.track_send(:success, is_hsm: is_hsm, organization_id: organization_id)
    {:ok, body}
  end

  defp handle_post(result, organization_id, is_hsm) do
    Instrumentation.track_send(:error, is_hsm: is_hsm, organization_id: organization_id)

    case result do
      {:ok, %Tesla.Env{body: body}} -> {:error, body}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  @spec caption(nil | String.t()) :: String.t()
  defp caption(nil), do: ""
  defp caption(caption), do: caption

  @spec context_id(map()) :: String.t() | nil
  defp context_id(payload),
    do:
      get_in(payload, ["context", "gsId"]) || get_in(payload, ["context", "gs_id"]) ||
        get_in(payload, ["context", "id"])

  @doc false
  @spec receive_text(payload :: map()) :: map()
  def receive_text(params) do
    payload = params["payload"]
    message_payload = payload["payload"]

    # lets ensure that we have a phone number
    # sometime the gupshup payload has a blank payload
    # or maybe a simulator or some test code
    if payload["sender"]["phone"] in [nil, ""] do
      error = "Phone number is blank, #{Glific.SafeLog.safe_inspect(payload)}"
      Glific.log_error(error)
      raise(RuntimeError, message: error)
    end

    %{
      bsp_message_id: payload["id"],
      context_id: context_id(payload),
      body: message_payload["text"],
      sender: %{
        phone: payload["sender"]["phone"],
        name: payload["sender"]["name"]
      }
    }
  end

  @doc false
  @spec receive_media(map()) :: map()
  def receive_media(params) do
    payload = params["payload"]
    message_payload = payload["payload"]

    %{
      bsp_message_id: payload["id"],
      context_id: context_id(payload),
      caption: message_payload["caption"],
      url: message_payload["url"],
      content_type: message_payload["contentType"],
      source_url: message_payload["url"],
      sender: %{
        phone: payload["sender"]["phone"],
        name: payload["sender"]["name"]
      }
    }
  end

  @doc false
  @spec receive_location(map()) :: map()
  def receive_location(params) do
    payload = params["payload"]
    message_payload = payload["payload"]

    %{
      bsp_message_id: payload["id"],
      context_id: context_id(payload),
      longitude: message_payload["longitude"],
      latitude: message_payload["latitude"],
      sender: %{
        phone: payload["sender"]["phone"],
        name: payload["sender"]["name"]
      }
    }
  end

  @doc false
  @spec receive_billing_event(map()) :: {:ok, map()} | {:error, String.t()}
  def receive_billing_event(params) do
    references = get_in(params, ["payload", "references"])
    deductions = get_in(params, ["payload", "deductions"])
    bsp_message_id = references["gsId"] || references["id"]

    message_id =
      Repo.fetch_by(Message, %{
        bsp_message_id: bsp_message_id
      })
      |> case do
        {:ok, message} -> message.id
        {:error, _error} -> nil
      end

    message_conversation = %{
      deduction_type: deductions["category"],
      is_billable: deductions["billable"],
      conversation_id: references["conversationId"],
      payload: params,
      message_id: message_id
    }

    {:ok, message_conversation}
  end

  @doc false
  @spec receive_interactive(map()) :: map()
  def receive_interactive(params) do
    payload = params["payload"]
    message_payload = payload["payload"]

    # The msgId we send as part of payload is received back as `id`, which we
    # later use to determine the next node to run
    interactive_content = message_payload |> Map.merge(%{"id" => message_payload["id"]})

    %{
      bsp_message_id: payload["id"],
      context_id: context_id(payload),
      body: message_payload["title"],
      interactive_content: interactive_content,
      sender: %{
        phone: payload["sender"]["phone"],
        name: payload["sender"]["name"]
      }
    }
  end

  @doc false
  @spec receive_whatsapp_form_response({map(), map()}) :: map()
  def receive_whatsapp_form_response({message, contact}) do
    %{
      bsp_message_id: message["id"],
      body: "",
      context_id: context_id(message),
      raw_response: message["interactive"]["nfm_reply"]["response_json"],
      submitted_at: message["timestamp"],
      sender: %{
        phone: contact["wa_id"],
        name: contact["profile"]["name"]
      }
    }
  end

  @doc false
  @spec format_sender(Message.t()) :: map()
  defp format_sender(message) do
    organization = Partners.organization(message.organization_id)

    %{
      "source" => message.sender.phone,
      "src.name" => organization.services["bsp"].secrets["app_name"]
    }
  end

  @max_size 4096
  @spec check_size(map()) :: map()
  defp check_size(%{text: text} = attrs) do
    if String.length(text) < @max_size,
      do: attrs,
      else: attrs |> Map.merge(%{error: "Message size greater than #{@max_size} characters"})
  end

  defp check_size(%{caption: caption} = attrs) do
    if String.length(caption) < @max_size,
      do: attrs,
      else: attrs |> Map.merge(%{error: "Message size greater than #{@max_size} characters"})
  end

  @doc false
  @spec send_message(map(), Message.t(), map()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t() | String.t() | :no_phone}
  defp send_message(%{error: error} = _payload, _message, _attrs), do: {:error, error}

  defp send_message(payload, message, attrs) do
    with {:ok, destination} <- Contacts.whatsapp_phone(message.receiver),
         do: do_send_message(payload, message, attrs, destination)
  end

  @spec do_send_message(map(), Message.t(), map(), String.t()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()} | {:error, String.t()}
  defp do_send_message(payload, message, attrs, destination) do
    # sending the node reference also with message, so that we can track when we
    # receive the response incase of a particular message
    payload = Map.put(payload, "msgid", message.uuid)

    request_body =
      %{"channel" => @channel}
      |> Map.merge(format_sender(message))
      |> Map.put(:destination, destination)
      |> Map.put("message", Jason.encode!(payload))

    ## gupshup does not allow null in the caption.
    attrs =
      if Map.has_key?(attrs, :caption) and is_nil(attrs[:caption]),
        do: Map.put(attrs, :caption, ""),
        else: attrs

    create_oban_job(message, request_body, attrs)
  end

  @doc false
  @spec to_minimal_map(map()) :: map()
  defp to_minimal_map(attrs) do
    Map.take(attrs, [:params, :template_id, :template_uuid, :is_hsm, :template_type, :button_type])
  end

  @spec create_oban_job(Message.t(), map(), map()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  defp create_oban_job(message, request_body, attrs) do
    attrs = to_minimal_map(attrs)
    worker_module = Communications.provider_worker(message.organization_id)
    # organization_id is duplicated at the top level because Oban Pro builds the
    # queue's partition key from top level arg keys only
    worker_args = %{
      message: Message.to_minimal_map(message),
      payload: request_body,
      attrs: attrs,
      organization_id: message.organization_id
    }

    worker_module.create_changeset(worker_args, scheduling_opts(message.send_at))
    |> Oban.insert()
  end

  # Any scheduled_at makes Oban insert the job as "scheduled", which then waits for the stager
  # before it can run; only future sends need that.
  @spec scheduling_opts(DateTime.t() | nil) :: Keyword.t()
  defp scheduling_opts(%DateTime{} = send_at) do
    if DateTime.after?(send_at, DateTime.utc_now()),
      do: [scheduled_at: send_at],
      else: []
  end

  defp scheduling_opts(_send_at), do: []
end
