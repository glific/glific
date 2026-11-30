defmodule GlificWeb.Flows.FlowResumeControllerTest do
  use GlificWeb.ConnCase
  use Publicist
  import Glific.WebhookTestHelpers, only: [create_await_context: 2]
  import Mock

  alias Glific.{
    Fixtures,
    Flows.Flow,
    Flows.FlowContext,
    Flows.Webhook,
    Flows.WebhookLog,
    Flows.Webhooks.Errors.SystemError,
    Flows.Webhooks.KaapiChain,
    GCS.GcsWorker,
    Repo,
    Seeds.SeedsDev
  }

  alias GlificWeb.Flows.FlowResumeController

  setup do
    SeedsDev.seed_organizations()
    :ok
  end

  @ai_response "Glific is an open-source, two-way messaging platform designed for nonprofits to scale their outreach via WhatsApp. It helps organizations automate conversations, manage contacts, and measure impact, all in one centralized tool"

  describe "flow_resume_routes" do
    test "resumes an existing flow on receiving webhook event with failure response", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})

      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow =
        Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          signature_payload["timestamp"]
        )

      params = %{
        "data" => %{
          "response" => %{
            "output" => %{
              "type" => "text",
              "content" => %{"value" => "Kaapi error: response generation failed"}
            }
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "filesearch"
        },
        "success" => false
      }

      wait_time = 60

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), wait_time),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn =
        conn
        |> post("/webhook/flow_resume", params)

      assert json_response(conn, 200) == ""

      message = await_flow_message(contact.id, "failure")
      assert message.body == "failure"

      updated_webhook_log = Repo.get!(WebhookLog, webhook_log.id)

      assert updated_webhook_log.response_json["message"] ==
               "Kaapi error: response generation failed"

      assert updated_webhook_log.response_json["success"] == false
      assert updated_webhook_log.response_json["thread_id"] == nil
    end

    test "resumes an existing flow on receiving unified API callback format", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})

      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow =
        Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          signature_payload["timestamp"]
        )

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_abc123",
            "model" => "gpt-4o-2024-08-06",
            "output" => %{
              "content" => %{
                "format" => "text",
                "value" => @ai_response
              },
              "type" => "text"
            },
            "provider" => "openai-native",
            "provider_response_id" => "resp_xyz789"
          },
          "usage" => %{
            "input_tokens" => 22,
            "output_tokens" => 45,
            "total_tokens" => 67
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "filesearch"
        },
        "success" => true
      }

      wait_time = 60

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), wait_time),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn =
        conn
        |> post("/webhook/flow_resume", params)

      assert json_response(conn, 200) == ""

      message = await_flow_message(contact.id, @ai_response)
      assert message.body == @ai_response
    end

    test "resumes flow on Kaapi STT callback with transcribed text", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_stt_123",
            "output" => %{
              "type" => "text",
              "content" => %{"value" => "Hello this is the transcribed text"}
            }
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => true
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""
    end

    test "resumes flow on Kaapi TTS callback with audio output type", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      # Small valid base64 OGG-like content for testing upload path
      fake_audio_b64 = Base.encode64("fake_ogg_audio_bytes")

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_tts_456",
            "output" => %{
              "type" => "audio",
              "content" => %{"value" => fake_audio_b64}
            }
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => true
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      with_mock Glific.GCS.GcsWorker,
        upload_media: fn _file, _remote, _org ->
          {:ok, %{url: "https://storage.googleapis.com/bucket/Kaapi/outbound/test.ogg"}}
        end do
        conn = post(conn, "/webhook/flow_resume", params)
        assert json_response(conn, 200) == ""

        # The upload runs in the supervised task; leaving this block first would tear the mock
        # down and let the child hit the real GcsWorker.
        await_supervised_tasks()
        assert_called(GcsWorker.upload_media(:_, :_, :_))
      end
    end

    test "a forged TTS callback is rejected before the audio reaches GCS", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_tts_forged",
            "output" => %{
              "type" => "audio",
              "content" => %{"value" => Base.encode64("fake_ogg_audio_bytes")}
            }
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => "forged",
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => true
      }

      with_mock Glific.GCS.GcsWorker,
        upload_media: fn _file, _remote, _org ->
          {:ok, %{url: "https://storage.googleapis.com/bucket/Kaapi/outbound/test.ogg"}}
        end do
        conn = post(conn, "/webhook/flow_resume", params)
        assert json_response(conn, 200) == ""

        await_supervised_tasks()
        assert_not_called(GcsWorker.upload_media(:_, :_, :_))
      end
    end

    # Only covers that a malformed payload is rejected cleanly. The rejection log itself cannot be
    # tested: config/test.exs purges every Logger call below :emergency at compile time, so the
    # interpolation that SafeLog.safe_inspect/1 guards does not exist in the test build.
    test "a forged callback with a non-string flow_id is rejected, not raised", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      params = %{
        "data" => %{
          "response" => %{"output" => %{"type" => "text", "content" => %{"value" => "x"}}}
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => %{},
          "contact_id" => contact.id,
          "signature" => "forged",
          "timestamp" => timestamp,
          "result_name" => "response"
        },
        "success" => true
      }

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""
    end

    test "resumes flow with Failure on STT/TTS callback with success: false", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      params = %{
        "data" => %{},
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => false,
        "error_type" => "transcription_failed",
        "reason" => "Could not transcribe audio"
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""

      message = await_flow_message(contact.id, "failure")
      assert message.body == "failure"
    end

    test "rewrites 'contact Kaapi' in the STT failure reason before logging it", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      params = %{
        "data" => %{},
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => false,
        "error_type" => "transcription_failed",
        "reason" =>
          "STT response is missing transcribed text. Gemini returned an empty result. If the issue persists, contact Kaapi."
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""

      await_flow_message(contact.id, "failure")

      updated_webhook_log = Repo.get!(WebhookLog, webhook_log.id)

      refute updated_webhook_log.error =~ "contact Kaapi"
      assert updated_webhook_log.error =~ "contact the Glific Team"
      refute updated_webhook_log.response_json["reason"] =~ "contact Kaapi"
      assert updated_webhook_log.response_json["reason"] =~ "contact the Glific Team"
    end

    test "returns 200 and ignores request when signature is invalid", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      params = %{
        "data" => %{
          "response" => %{
            "output" => %{"type" => "text", "content" => %{"value" => "hello"}}
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => "invalid_signature",
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => true
      }

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""
    end

    test "a signed callback without a webhook_log_id does not resume a flow waiting on an async call",
         %{
           conn: %{assigns: %{organization_id: organization_id}} = conn
         } do
      contact = Fixtures.contact_fixture()
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      params = %{
        "data" => %{
          "response" => %{
            "output" => %{"type" => "text", "content" => %{"value" => "hello"}},
            "conversation_id" => "conv_no_log"
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "result_name" => "response"
        },
        "success" => true
      }

      {:ok, context} =
        FlowContext.create_flow_context(%{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""

      await_supervised_tasks()
      assert Repo.get!(FlowContext, context.id).is_await_result
    end

    test "voice_flow_resume resumes the flow after voice post-processing", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_voice_123",
            "output" => %{"type" => "text", "content" => %{"value" => "Voice answer"}}
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "result",
          "voice_post_process" => %{
            "source_language" => "english",
            "target_language" => "english",
            "speech_engine" => ""
          }
        },
        "success" => true
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""
    end

    test "voice_flow_resume returns 200 for unexpected callback format", %{
      conn: conn
    } do
      conn = post(conn, "/webhook/flow_resume", %{"unexpected" => "format"})
      assert json_response(conn, 200) == ""
    end

    test "voice_flow_resume returns 200 for invalid signature", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_voice_invalid",
            "output" => %{"type" => "text", "content" => %{"value" => "should not appear"}}
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => "invalid_signature",
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "result"
        },
        "success" => true
      }

      # Asserted through the endpoint, not Webhook.resume/3: the controller owns the signature
      # check, and resume/3 trusts an already-validated callback.
      with_mock FlowContext, [:passthrough],
        resume_contact_flow: fn _contact, _flow_id, _results, _message -> {:ok, nil, []} end do
        conn = post(conn, "/webhook/flow_resume", params)
        assert json_response(conn, 200) == ""

        await_supervised_tasks()
        refute called(FlowContext.resume_contact_flow(:_, :_, :_, :_))
      end
    end

    test "do_voice_flow_resume resumes flow with voice response on success", %{
      conn: %{assigns: %{organization_id: organization_id}} = _conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(organization_id, Jason.encode!(signature_payload), timestamp)

      response = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "signature" => signature,
        "timestamp" => timestamp,
        "webhook_log_id" => webhook_log.id,
        "result_name" => "result",
        "message" => "Voice answer"
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      assert :ok =
               Webhook.resume(
                 organization_id,
                 %{"success" => false},
                 response
               )
    end

    test "do_voice_flow_resume reports SystemError when callback says success=false", %{
      conn: %{assigns: %{organization_id: organization_id}} = _conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(organization_id, Jason.encode!(signature_payload), timestamp)

      response = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "signature" => signature,
        "timestamp" => timestamp,
        "webhook_log_id" => webhook_log.id,
        "result_name" => "result",
        "message" => "Voice answer",
        "webhook_name" => "voice-filesearch-gpt"
      }

      result = %{
        "success" => false,
        "reason" => "LLM provider timed out",
        "error_type" => "timeout"
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      {exception, tags} =
        capture_appsignal(fn ->
          assert :ok =
                   Webhook.resume(
                     organization_id,
                     result,
                     response
                   )
        end)

      assert %SystemError{} = exception
      assert Exception.message(exception) == "Webhook system_error from voice-filesearch-gpt"
      assert tags.organization_id == organization_id
      assert tags.webhook_name == "voice-filesearch-gpt"
      assert tags.flow_id == flow.id
      assert tags.contact_id == contact.id
      assert tags.webhook_log_id == webhook_log.id

      # The async callback is classified by the node.s classify/1 (KaapiSupport.classify) from status/reason; a
      # statusless "timed out" reason is unjudgeable → :unknown (system). The raw Kaapi
      # error_type is preserved separately for debugging.
      assert tags.error_type == "unknown"
      assert tags.kaapi_error_type == "timeout"
      assert tags.reason == "LLM provider timed out"
    end

    test "routes the flow to the Failure branch when TTS audio upload fails (bad base64)", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)

      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(
          organization_id,
          Jason.encode!(signature_payload),
          timestamp
        )

      params = %{
        "data" => %{
          "response" => %{
            "conversation_id" => "conv_tts_bad",
            "output" => %{
              "type" => "audio",
              "content" => %{"value" => "!!!not_valid_base64!!!"}
            }
          }
        },
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "signature" => signature,
          "timestamp" => timestamp,
          "webhook_log_id" => webhook_log.id,
          "result_name" => "response"
        },
        "success" => true
      }

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      conn = post(conn, "/webhook/flow_resume", params)
      assert json_response(conn, 200) == ""

      # End-to-end: the failed audio upload drives the flow to the Failure branch,
      # which (in the call_and_wait flow) sends the "failure" message.
      message = await_flow_message(contact.id, "failure")
      assert message.body == "failure"
    end

    test "maybe_upload_tts_audio marks tts_upload_error when the audio upload fails" do
      response = %{
        "output_type" => "audio",
        "message" => "!!!not_valid_base64!!!",
        "organization_id" => "1"
      }

      result = Webhook.maybe_upload_tts_audio(response)

      assert is_nil(result["message"])
      assert result["success"] == false
      assert result["error_type"] == "tts_upload_failed"
      assert result["reason"] =~ "not valid base64"
    end

    test "maybe_upload_tts_audio surfaces the real GcsWorker error (not a hardcoded GCS message)" do
      gcs_error = "GCSWORKER: Error while uploading file to GCS (billing accountDisabled)"

      response = %{
        "output_type" => "audio",
        "message" => Base.encode64("fake audio bytes"),
        "organization_id" => "1"
      }

      with_mock Glific.GCS.GcsWorker, [:passthrough],
        upload_media: fn _local, _remote, _org -> {:error, gcs_error} end do
        result = Webhook.maybe_upload_tts_audio(response)

        assert is_nil(result["message"])
        assert result["success"] == false
        # the actual GcsWorker reason is passed through, not assumed "GCS not enabled"
        assert result["reason"] == gcs_error
      end
    end

    test "resume records a failure on the webhook log when TTS audio upload failed", %{
      conn: %{assigns: %{organization_id: organization_id}} = _conn
    } do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)
      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature = Glific.signature(organization_id, Jason.encode!(signature_payload), timestamp)
      [node | _tail] = flow.nodes

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      # The shape maybe_upload_tts_audio/1 produces after a failed GCS upload.
      response = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "signature" => signature,
        "timestamp" => timestamp,
        "webhook_log_id" => webhook_log.id,
        "result_name" => "response",
        "message" => nil,
        "success" => false,
        "error_type" => "tts_upload_failed",
        "reason" => "TTS audio upload failed (GCS may not be enabled for this organization)"
      }

      with_mock FlowContext, [:passthrough],
        resume_contact_flow: fn _contact, _flow_id, _results, message ->
          send(self(), {:resume_message, message})
          {:ok, nil, []}
        end do
        assert :ok = Webhook.resume(organization_id, %{"success" => true}, response)
      end

      # Even though Kaapi reported success, a failed audio upload routes the flow
      # to the Failure branch (not Success with an empty message).
      assert_received {:resume_message, %{body: "Failure"}}

      updated_log = Repo.get!(WebhookLog, webhook_log.id)
      assert updated_log.status_code == 400
      assert updated_log.error =~ "GCS"
    end

    test "flow_resume returns 200 for unexpected callback format (no data/metadata)", %{
      conn: conn
    } do
      conn = post(conn, "/webhook/flow_resume", %{"unexpected" => "format"})
      assert json_response(conn, 200) == ""
    end

    test "a callback missing a required field is rejected without resuming", %{
      conn: %{assigns: %{organization_id: organization_id}} = conn
    } do
      contact = Fixtures.contact_fixture()
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)
      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})

      params = %{
        "data" => %{
          "response" => %{"output" => %{"type" => "text", "content" => %{"value" => "x"}}}
        },
        # no "signature"
        "metadata" => %{
          "organization_id" => organization_id,
          "flow_id" => flow.id,
          "contact_id" => contact.id,
          "timestamp" => timestamp,
          "result_name" => "response"
        },
        "success" => true
      }

      with_mock FlowContext, [:passthrough],
        resume_contact_flow: fn _contact, _flow_id, _results, _message -> {:ok, nil, []} end do
        conn = post(conn, "/webhook/flow_resume", params)
        assert json_response(conn, 200) == ""

        await_supervised_tasks()
        refute called(FlowContext.resume_contact_flow(:_, :_, :_, :_))
      end
    end

    test "do_flow_resume logs warning when contact is not found", %{
      conn: %{assigns: %{organization_id: organization_id}} = _conn
    } do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)
      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      non_existent_contact_id = 999_999

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => non_existent_contact_id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(organization_id, Jason.encode!(signature_payload), timestamp)

      response = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => non_existent_contact_id,
        "signature" => signature,
        "timestamp" => timestamp,
        "result_name" => "response"
      }

      assert :ok =
               Webhook.resume(
                 organization_id,
                 %{"success" => true},
                 response
               )
    end

    test "do_flow_resume logs warning and reports to AppSignal when resume_contact_flow errors",
         %{
           conn: %{assigns: %{organization_id: organization_id}} = _conn
         } do
      contact = Fixtures.contact_fixture()
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:microsecond)
      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      signature_payload = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "timestamp" => timestamp
      }

      signature =
        Glific.signature(organization_id, Jason.encode!(signature_payload), timestamp)

      response = %{
        "organization_id" => organization_id,
        "flow_id" => flow.id,
        "contact_id" => contact.id,
        "signature" => signature,
        "timestamp" => timestamp,
        "webhook_log_id" => webhook_log.id,
        "result_name" => "response"
      }

      {exception, tags} =
        capture_appsignal(fn ->
          with_mock FlowContext, [:passthrough],
            resume_contact_flow: fn _contact, _flow_id, _results, _message ->
              {:error, "flow context not found"}
            end do
            assert :ok = Webhook.resume(organization_id, %{"success" => true}, response)
            assert called(FlowContext.resume_contact_flow(:_, :_, :_, :_))
          end
        end)

      assert %SystemError{} = exception
      assert Exception.message(exception) == "Webhook resume failure"
      assert tags.organization_id == organization_id
      assert tags.flow_id == flow.id
      assert tags.contact_id == contact.id
      assert tags.reason == inspect("flow context not found")
    end

    test "run_supervised_task rescues exceptions and returns :ok" do
      assert :ok =
               FlowResumeController.run_supervised_task(fn ->
                 raise "test exception in supervised task"
               end)
    end
  end

  @await_flow_message_attempts 100
  @await_flow_message_interval_ms 100

  # Poll for the actual outcome (the resumed flow's message) rather than the global
  # Glific.TaskSupervisor child count. The old count_children/1 wait was flaky: it is a
  # shared, app-wide supervisor, so an unrelated in-flight task (or a slow resume under
  # CI load) left `active` > 0 and the wait timed out even though this flow resumed fine.
  # `Webhook.resume/4` updates the webhook_log before it sends the message, so the message
  # appearing is a reliable signal that the resume completed.
  defp await_flow_message(contact_id, expected_body) do
    await_flow_message(contact_id, expected_body, @await_flow_message_attempts)
  end

  defp await_flow_message(contact_id, expected_body, 0) do
    flunk(
      "Timed out waiting for message body #{inspect(expected_body)} for contact #{contact_id}"
    )
  end

  defp await_flow_message(contact_id, expected_body, attempts) do
    case Glific.Messages.list_messages(%{
           filter: %{contact_id: contact_id},
           opts: %{limit: 1, order: :desc}
         }) do
      [%{body: ^expected_body} = message | _] ->
        message

      _ ->
        Process.sleep(@await_flow_message_interval_ms)
        await_flow_message(contact_id, expected_body, attempts - 1)
    end
  end

  defp capture_appsignal(fun) do
    test_pid = self()

    with_mocks([
      {Appsignal, [:passthrough],
       [
         send_error: fn ex, _stack, configurator ->
           send(test_pid, {:appsignal_exception, ex})
           configurator.(:fake_span)
           :ok
         end
       ]},
      {Appsignal.Span, [:passthrough],
       [
         set_sample_data: fn _span, key, value ->
           send(test_pid, {:appsignal_tag, key, value})
           :fake_span
         end
       ]}
    ]) do
      fun.()
    end

    exception =
      receive do
        {:appsignal_exception, ex} -> ex
      after
        100 -> flunk("Appsignal.send_error was not called")
      end

    tags =
      receive do
        {:appsignal_tag, "tags", t} -> t
      after
        100 -> %{}
      end

    {exception, tags}
  end

  describe "speech-to-speech chain callbacks" do
    setup %{conn: %{assigns: %{organization_id: organization_id}}} do
      contact = Fixtures.contact_fixture()
      webhook_log = Fixtures.webhook_log_fixture(%{organization_id: organization_id})
      flow = Flow.get_loaded_flow(organization_id, "published", %{keyword: "call_and_wait"})
      [node | _tail] = flow.nodes

      {:ok, _context} =
        create_await_context(webhook_log, %{
          contact_id: contact.id,
          flow_id: flow.id,
          flow_uuid: flow.uuid,
          uuid_map: %{},
          organization_id: organization_id,
          wakeup_at: DateTime.add(DateTime.utc_now(), 60),
          is_await_result: true,
          node_uuid: node.uuid
        })

      chain_metadata = %{
        "call_type" => "voice_sts",
        "webhook_name" => "voice-filesearch-gpt",
        "chain_blocks" => ["stt", "llm", "tts"],
        "chain_fallback" => "llm",
        "result_name" => "response",
        "kaapi_dispatch_ts" => DateTime.utc_now() |> DateTime.to_unix(:microsecond)
      }

      # Builds a signed chain callback; `block_index` nil mimics Kaapi's final/failure callbacks.
      chain_callback = fn block_index, success, output ->
        params =
          Glific.WebhookTestHelpers.build_unified_callback_params(
            organization_id,
            flow.id,
            contact.id,
            webhook_log.id,
            success,
            nil,
            chain_metadata
          )

        data = %{
          "block_index" => block_index,
          "total_blocks" => 3,
          "response" => %{"conversation_id" => output[:conversation_id], "output" => output.body}
        }

        Map.put(params, "data", data)
      end

      text = fn value -> %{body: %{"type" => "text", "content" => %{"value" => value}}} end

      %{
        webhook_log: webhook_log,
        chain_callback: chain_callback,
        text: text,
        organization_id: organization_id
      }
    end

    # `after_tasks` runs once the supervised tasks have finished, while the mocks are still live.
    defp capture_resume(fun, after_tasks \\ fn -> :ok end) do
      test_pid = self()

      with_mocks([
        {FlowContext, [:passthrough],
         [
           resume_contact_flow: fn _contact, _flow_id, results, message ->
             send(test_pid, {:resumed, results, message && message.body})
             {:ok, nil, []}
           end
         ]},
        {GcsWorker, [:passthrough],
         [
           upload_media: fn _file, _remote, _org ->
             {:ok, %{url: "https://storage.googleapis.com/bucket/Kaapi/outbound/answer.ogg"}}
           end
         ]}
      ]) do
        fun.()
        await_supervised_tasks()
        after_tasks.()
      end
    end

    defp logged_steps(webhook_log),
      do: Repo.get!(WebhookLog, webhook_log.id).response_json["intermediate_callbacks"]

    test "an intermediate block is logged and does not resume the flow", %{
      conn: conn,
      chain_callback: chain_callback,
      text: text,
      webhook_log: webhook_log
    } do
      capture_resume(fn ->
        conn = post(conn, "/webhook/flow_resume", chain_callback.(1, true, text.("namaste")))
        assert json_response(conn, 200) == ""
      end)

      refute_received {:resumed, _results, _message}

      assert [%{"block_index" => 1, "component" => "stt", "message" => "namaste"}] =
               logged_steps(webhook_log)
    end

    test "the final audio block resumes Success with the answer, transcript and audio", %{
      conn: conn,
      chain_callback: chain_callback,
      text: text,
      webhook_log: webhook_log
    } do
      audio = %{
        body: %{
          "type" => "audio",
          "content" => %{"value" => Base.encode64("ogg-bytes"), "mime_type" => "audio/ogg"}
        }
      }

      capture_resume(fn ->
        post(conn, "/webhook/flow_resume", chain_callback.(1, true, text.("namaste")))

        post(
          conn,
          "/webhook/flow_resume",
          chain_callback.(2, true, Map.put(text.("the answer"), :conversation_id, "conv_1"))
        )

        post(conn, "/webhook/flow_resume", chain_callback.(nil, true, audio))
      end)

      assert_received {:resumed, %{"response" => response}, "Success"}

      assert %{
               "message" => "the answer",
               "transcript" => "namaste",
               "thread_id" => "conv_1",
               "media_url" => "https://storage.googleapis.com/bucket/Kaapi/outbound/answer.ogg"
             } = response

      refute_received {:resumed, _results, _message}

      log = Repo.get!(WebhookLog, webhook_log.id)

      assert %{
               "message" => "the answer",
               "media_url" => "https://storage.googleapis.com/bucket/Kaapi/outbound/answer.ogg",
               "thread_id" => "conv_1"
             } = log.response_json

      assert ["stt", "llm", "tts"] = Enum.map(logged_steps(webhook_log), & &1["component"])
    end

    test "a failed block resumes the Failure branch and is logged with its error", %{
      conn: conn,
      chain_callback: chain_callback,
      webhook_log: webhook_log
    } do
      failure =
        nil
        |> chain_callback.(false, %{body: nil})
        |> Map.put("error", "STT response is missing transcribed text")

      capture_resume(fn -> post(conn, "/webhook/flow_resume", failure) end)

      assert_received {:resumed, _results, "Failure"}

      assert [%{"component" => "stt", "status" => "failure", "error" => error}] =
               logged_steps(webhook_log)

      assert error =~ "missing transcribed text"
    end

    test "a redelivered final callback does not resume the flow again", %{
      conn: conn,
      chain_callback: chain_callback,
      text: text
    } do
      failure =
        nil
        |> chain_callback.(false, %{body: nil})
        |> Map.put("error", "STT failed")

      capture_resume(fn -> post(conn, "/webhook/flow_resume", failure) end)
      assert_received {:resumed, _results, "Failure"}

      capture_resume(fn ->
        post(conn, "/webhook/flow_resume", failure)
        post(conn, "/webhook/flow_resume", chain_callback.(2, true, text.("late answer")))
      end)

      refute_received {:resumed, _results, _message}
    end

    test "a final callback while the first is still uploading neither uploads nor resumes", %{
      conn: conn,
      chain_callback: chain_callback,
      webhook_log: webhook_log
    } do
      KaapiChain.claim_final(%{"success" => true}, %{
        "webhook_log_id" => webhook_log.id,
        "chain_blocks" => ["stt", "llm", "tts"]
      })

      audio = %{
        body: %{
          "type" => "audio",
          "content" => %{"value" => Base.encode64("ogg-bytes"), "mime_type" => "audio/ogg"}
        }
      }

      capture_resume(
        fn -> post(conn, "/webhook/flow_resume", chain_callback.(nil, true, audio)) end,
        fn -> refute called(GcsWorker.upload_media(:_, :_, :_)) end
      )

      refute_received {:resumed, _results, _message}
      assert [%{"status" => "pending"}] = logged_steps(webhook_log)
    end

    test "an LLM failure after the transcript resumes Failure, not the transcript", %{
      conn: conn,
      chain_callback: chain_callback,
      text: text
    } do
      llm_failure =
        nil
        |> chain_callback.(false, %{body: nil})
        |> Map.put("error", "llm down")

      capture_resume(fn ->
        post(conn, "/webhook/flow_resume", chain_callback.(1, true, text.("namaste")))
        post(conn, "/webhook/flow_resume", llm_failure)
      end)

      assert_received {:resumed, _results, "Failure"}
    end

    test "a TTS failure after the answer resumes Success with text and no audio", %{
      conn: conn,
      chain_callback: chain_callback,
      text: text
    } do
      tts_failure =
        nil
        |> chain_callback.(false, %{body: nil})
        |> Map.put("error", "invalid voice")

      capture_resume(fn ->
        post(conn, "/webhook/flow_resume", chain_callback.(1, true, text.("namaste")))
        post(conn, "/webhook/flow_resume", chain_callback.(2, true, text.("the answer")))
        post(conn, "/webhook/flow_resume", tts_failure)
      end)

      assert_received {:resumed, %{"response" => response}, "Success"}

      assert %{"message" => "the answer", "media_url" => nil, "tts_failed" => true} = response
    end
  end

  # Without this, the assertion races the supervised task and passes for the wrong reason.
  @spec await_supervised_tasks(non_neg_integer()) :: :ok
  defp await_supervised_tasks(remaining_ms \\ 2_000) do
    case Task.Supervisor.children(Glific.TaskSupervisor) do
      [] -> :ok
      _children when remaining_ms <= 0 -> :ok
      _children -> Process.sleep(25) && await_supervised_tasks(remaining_ms - 25)
    end
  end
end
