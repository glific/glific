defmodule Glific.Dialogflow.SessionsTest do
  use Glific.DataCase, async: false
  use Oban.Pro.Testing, repo: Glific.Repo
  import Mock

  alias Glific.{
    Dialogflow.Sessions,
    Dialogflow.SessionWorker,
    Fixtures,
    Flows.FlowContext,
    GcsFixtures,
    Partners
  }

  @query %{
    "queryResult" => %{
      "action" => "input.unknown",
      "allRequiredParamsPresent" => true,
      "diagnosticInfo" => %{},
      "fulfillmentMessages" => [%{"text" => %{"text" => ["¿Decías?"]}}],
      "fulfillmentText" => "Ups, no he entendido a que te refieres.",
      "intent" => %{
        "displayName" => "Intent.Greeting",
        "name" => "projects/lbot-2131f/agent/intents/5eec5344-8a09-40ba-8f46-1d2ed3f7b0df"
      },
      "intentDetectionConfidence" => 1,
      "languageCode" => "es",
      "parameters" => %{},
      "queryText" => "Hola"
    },
    "responseId" => "ab7b5dca-6f34-4b9b-88cb-d0da5572778a"
  }

  @default_goth_json """
  {
  "project_id": "DEFAULT PROJECT ID",
  "private_key_id": "DEFAULT API KEY",
  "client_email": "DEFAULT CLIENT EMAIL",
  "private_key": "DEFAULT PRIVATE KEY"
  }
  """

  setup_with_mocks([
    {
      Goth.Token,
      [:passthrough],
      [for_scope: fn _url -> {:ok, %{token: "0xFAKETOKEN_Q="}} end]
    }
  ]) do
    %{token: "0xFAKETOKEN_Q="}
  end

  setup do
    Tesla.Mock.mock(fn
      %{method: :post} ->
        %Tesla.Env{status: 200, body: Jason.encode!(@query)}
    end)

    :ok
  end

  ## We will come back on this one after completing the create credentials functionality
  test "detect_intent/2 will add the message to queue" do
    with_mock(
      Goth.Token,
      [],
      fetch: fn _url ->
        {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
      end
    ) do
      message =
        Fixtures.message_fixture(%{body: "Hola", session_uuid: Ecto.UUID.generate()})
        |> Repo.preload(contact: [:language])

      valid_attrs = %{
        secrets: %{"service_account" => @default_goth_json},
        is_active: true,
        shortcode: "dialogflow",
        organization_id: message.organization_id
      }

      {:ok, _credential} = Partners.create_credential(valid_attrs)

      [flow | _] = Glific.Flows.list_flows(%{organization_id: message.organization_id})

      {:ok, context} =
        FlowContext.create_flow_context(%{
          contact_id: message.contact_id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: message.organization_id
        })

      Sessions.detect_intent(message, context.id, "test_result_name")

      assert_enqueued(worker: SessionWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :dialogflow)
    end
  end

  # Flag state outlives the SQL sandbox, so it is switched off inside the test, not in on_exit.
  defp make_signed_request(message, context) do
    actor = %{organization_id: message.organization_id}
    FunWithFlags.enable(:gcs_signed_urls_enabled, for_actor: actor)

    try do
      with_mock(Goth.Token, [:passthrough],
        fetch: fn _ -> {:ok, %{token: "0xFAKETOKEN_Q=", expires: 0}} end
      ) do
        Sessions.make_request(message, "session", "en", context_id: context.id, result_name: "r")
      end
    after
      FunWithFlags.disable(:gcs_signed_urls_enabled, for_actor: actor)
    end
  end

  describe "make_request/4 with an audio message" do
    setup %{organization_id: organization_id} do
      {:ok, _credential} =
        Partners.create_credential(%{
          secrets: %{"service_account" => @default_goth_json},
          is_active: true,
          shortcode: "dialogflow",
          organization_id: organization_id
        })

      {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()
      bucket = "org-#{organization_id}-media"

      GcsFixtures.create_gcs_credential(
        organization_id,
        bucket,
        "org-#{organization_id}@example.iam.gserviceaccount.com",
        private_key_pem
      )

      contact = Fixtures.contact_fixture()
      [flow | _] = Glific.Flows.list_flows(%{organization_id: organization_id})

      {:ok, context} =
        FlowContext.create_flow_context(%{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id
        })

      test_pid = self()

      Tesla.Mock.mock(fn %{method: :post, body: body} ->
        send(test_pid, {:dialogflow_body, Jason.decode!(body)})
        %Tesla.Env{status: 200, body: Jason.encode!(@query)}
      end)

      message = %{
        type: "audio",
        id: System.unique_integer([:positive]),
        media_id: System.unique_integer([:positive]),
        organization_id: organization_id,
        source_url: "https://storage.googleapis.com/#{bucket}/uploads/voice.ogg"
      }

      %{context: context, message: message}
    end

    test "downloads the voice note through a signed URL", %{context: context, message: message} do
      test_pid = self()

      Req.Test.stub(Glific.PublicHttp, fn conn ->
        send(test_pid, {:download_query, conn.query_string})
        Plug.Conn.send_resp(conn, 200, "voice-bytes")
      end)

      make_signed_request(message, context)

      assert_received {:download_query, query}
      assert query =~ "X-Goog-Signature="
      assert_received {:dialogflow_body, %{"inputAudio" => audio}}
      assert audio == Base.encode64("voice-bytes")
    end

    test "sends an Unknown text query when the voice note cannot be downloaded", %{
      context: context,
      message: message
    } do
      Req.Test.stub(Glific.PublicHttp, &Plug.Conn.send_resp(&1, 403, "denied"))

      make_signed_request(message, context)

      assert_received {:dialogflow_body, %{"queryInput" => %{"text" => %{"text" => "Unknown"}}}}
    end
  end
end
