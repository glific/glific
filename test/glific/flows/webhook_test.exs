defmodule Glific.Flows.WebhookTest do
  use Glific.DataCase, async: false
  use Oban.Pro.Testing, repo: Glific.Repo

  alias Glific.Flows.{
    Action,
    FlowContext,
    FlowRevision,
    Webhook,
    WebhookLog
  }

  alias Glific.{
    Fixtures,
    Messages.Message,
    Seeds.SeedsDev
  }

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    FunWithFlags.disable(:open_ai_responses_api_enabled, for_actor: %{organization_id: 1})
    :ok
  end

  describe "webhook" do
    @results %{
      "content" => "Your score: 31 is not divisible by 2, 3, 5 or 7",
      "score" => "31",
      "status" => "5"
    }
    @results_as_list [
      %{
        "content" => "Your score: 31 is not divisible by 2, 3, 5 or 7",
        "score" => "31",
        "status" => "5",
        "list_key" => [
          %{
            "list_nest_key" => "list_nest_value"
          }
        ]
      }
    ]

    @action_body %{
      contact: "@contact",
      results: "@results",
      custom_key: "custom_value"
    }

    test "successful geolocation response" do
      Tesla.Mock.mock(fn
        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(@results)
          }
      end)
    end

    test "execute a webhook for post method should return the response body with results",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(@results)
          }
      end)

      attrs = %{
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        contact_id: Fixtures.contact_fixture(attrs).id,
        organization_id: attrs.organization_id
      }

      {:ok, context} = FlowContext.create_flow_context(attrs)
      context = Repo.preload(context, [:contact, :flow])

      action = %Action{
        headers: %{"Accept" => "application/json"},
        method: "POST",
        url: "some url",
        body: Jason.encode!(@action_body)
      }

      assert Webhook.execute(action, context) == nil

      assert_enqueued(worker: Webhook, prefix: "global")

      # we now need to wait for the Oban job and fire and then
      # check the results of the context
    end

    test "execute a webhook for GET method should return the response body with results",
         attrs do
      Req.Test.stub(Webhook, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(@results))
      end)

      attrs = %{
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        contact_id: Fixtures.contact_fixture(attrs).id,
        organization_id: attrs.organization_id
      }

      {:ok, context} = FlowContext.create_flow_context(attrs)
      context = Repo.preload(context, [:contact, :flow])

      action = %Action{
        headers: %{"Accept" => "application/json"},
        method: "GET",
        url: "https://example.com/webhook",
        body: Jason.encode!(%{custom_key: "custom_value"})
      }

      assert Webhook.execute(action, context) == nil

      assert_enqueued(worker: Webhook, prefix: "global")

      Oban.drain_queue(queue: :webhook)

      webhook_log = List.first(WebhookLog.list_webhook_logs(%{filter: attrs}))
      assert webhook_log.status == "Success"
    end

    test "execute a webhook for GET method with empty body should return the response body with results",
         attrs do
      Req.Test.stub(Webhook, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(@results))
      end)

      attrs = %{
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        contact_id: Fixtures.contact_fixture(attrs).id,
        organization_id: attrs.organization_id
      }

      {:ok, context} = FlowContext.create_flow_context(attrs)
      context = Repo.preload(context, [:contact, :flow])

      action = %Action{
        headers: %{"Accept" => "application/json"},
        method: "GET",
        url: "https://example.com/no-body",
        body: Jason.encode!(%{})
      }

      assert Webhook.execute(action, context) == nil

      assert_enqueued(worker: Webhook, prefix: "global")
      Oban.drain_queue(queue: :webhook)

      webhook_log = List.first(WebhookLog.list_webhook_logs(%{filter: attrs}))
      assert webhook_log.status == "Success"
    end

    test "execute a webhook for post method should not break and update the webhook log in case of error",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 404,
            body: ""
          }
      end)

      attrs = %{
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        contact_id: Fixtures.contact_fixture(attrs).id,
        organization_id: attrs.organization_id
      }

      {:ok, context} = FlowContext.create_flow_context(attrs)
      context = Repo.preload(context, [:contact, :flow])
      contact_id = context.contact.id

      action = %Action{
        headers: %{"Accept" => "application/json", "custom_header" => "@contact.id"},
        method: "POST",
        url: "www.one.com/@contact.id",
        body: Jason.encode!(@action_body)
      }

      assert Webhook.execute(action, context) == nil
      webhook_log = List.first(WebhookLog.list_webhook_logs(%{filter: attrs}))

      assert webhook_log.request_headers["custom_header"] == Integer.to_string(contact_id)
      assert webhook_log.url == "www.one.com/#{contact_id}"
    end

    test "execute redacts credential headers before persisting the webhook log", attrs do
      Tesla.Mock.mock(fn
        %{method: :post} -> %Tesla.Env{status: 200, body: Jason.encode!(@results)}
      end)

      attrs = %{
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        contact_id: Fixtures.contact_fixture(attrs).id,
        organization_id: attrs.organization_id
      }

      {:ok, context} = FlowContext.create_flow_context(attrs)
      context = Repo.preload(context, [:contact, :flow])

      action = %Action{
        headers: %{
          "Accept" => "application/json",
          "Authorization" => "Bearer eyJhbGciOiJIUzI1NiJ9.payload.signature",
          "X-API-KEY" => "kp_live_super_secret_value_123"
        },
        method: "POST",
        url: "some url",
        body: Jason.encode!(@action_body)
      }

      assert Webhook.execute(action, context) == nil
      webhook_log = List.first(WebhookLog.list_webhook_logs(%{filter: attrs}))

      # benign header kept, credential-bearing headers masked
      assert webhook_log.request_headers["Accept"] == "application/json"
      assert webhook_log.request_headers["Authorization"] == "[REDACTED]"
      assert webhook_log.request_headers["X-API-KEY"] == "[REDACTED]"
    end

    test "execute a webhook for post method should not break and update the webhook log in case of array/list response",
         attrs do
      Req.Test.stub(Webhook, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(@results_as_list))
      end)

      attrs = %{
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        contact_id: Fixtures.contact_fixture(attrs).id,
        organization_id: attrs.organization_id
      }

      {:ok, context} = FlowContext.create_flow_context(attrs)
      context = Repo.preload(context, [:contact, :flow])

      action = %Action{
        headers: %{"Accept" => "application/json"},
        method: "POST",
        url: "https://example.com/webhook",
        body: Jason.encode!(@action_body)
      }

      assert Webhook.execute(action, context) == nil
      Oban.drain_queue(queue: :webhook)

      webhook_log = List.first(WebhookLog.list_webhook_logs(%{filter: attrs}))

      response = webhook_log.response_json

      assert get_in(response, ["0", "list_key", "0", "list_nest_key"]) == "list_nest_value"
    end
  end

  describe "webhook logs" do
    @valid_attrs %{
      url: "some url",
      method: "GET",
      request_headers: %{
        "Accept" => "application/json",
        "X-Glific-Signature" => "random signature"
      },
      request_json: %{}
    }
    @update_attrs %{
      response_json: %{},
      status_code: 200
    }

    test "create_webhook_log/1 with valid data creates a webhook_log",
         %{organization_id: _organization_id} = attrs do
      flow = Fixtures.flow_fixture(attrs)
      contact = Fixtures.contact_fixture(attrs)

      valid_attrs =
        @valid_attrs
        |> Map.put(:contact_id, contact.id)
        |> Map.put(:flow_id, flow.id)
        |> Map.put(:organization_id, flow.organization_id)

      assert {:ok, %WebhookLog{}} = WebhookLog.create_webhook_log(valid_attrs)
    end

    test "create_webhook_log/1 with valid data creates a webhook_log for wa_group",
         %{organization_id: _organization_id} = attrs do
      flow = Fixtures.flow_fixture(attrs)
      wa_phone = Fixtures.wa_managed_phone_fixture(attrs)
      wa_group = Fixtures.wa_group_fixture(Map.put(attrs, :wa_managed_phone_id, wa_phone.id))

      valid_attrs =
        @valid_attrs
        |> Map.put(:wa_group_id, wa_group.id)
        |> Map.put(:flow_id, flow.id)
        |> Map.put(:organization_id, flow.organization_id)

      assert {:ok, %WebhookLog{}} = WebhookLog.create_webhook_log(valid_attrs)
    end

    test "update_webhook_log/2 with valid data updates the webhook_log", attrs do
      flow = Fixtures.flow_fixture(attrs)
      contact = Fixtures.contact_fixture(attrs)

      valid_attrs =
        @valid_attrs
        |> Map.put(:contact_id, contact.id)
        |> Map.put(:flow_id, flow.id)
        |> Map.put(:organization_id, flow.organization_id)

      {:ok, webhook_log} = WebhookLog.create_webhook_log(valid_attrs)

      assert {:ok, %WebhookLog{} = webhook_log} =
               WebhookLog.update_webhook_log(webhook_log, @update_attrs)

      assert webhook_log.status_code == 200
    end

    test "list_webhook_logs/2", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)

      assert [Map.merge(webhook_log, %{status: "Success"})] ==
               WebhookLog.list_webhook_logs(%{filter: attrs})
    end

    test "list_webhook_logs/2 returns filtered logs", attrs do
      webhook_log_1 = Fixtures.webhook_log_fixture(attrs)
      :timer.sleep(1000)

      valid_attrs_2 = Map.merge(attrs, %{url: "test_url_2", status_code: 500})
      webhook_log_2 = Fixtures.webhook_log_fixture(valid_attrs_2)

      assert [Map.merge(webhook_log_2, %{status: "Error"})] ==
               WebhookLog.list_webhook_logs(%{filter: %{status_code: 500}})

      assert [Map.merge(webhook_log_1, %{status: "Success"})] ==
               WebhookLog.list_webhook_logs(%{filter: %{status_code: 200, status: "Success"}})

      assert [Map.merge(webhook_log_1, %{status: "Success"})] ==
               WebhookLog.list_webhook_logs(%{filter: %{url: @valid_attrs.url}})

      #  order by inserted at
      assert [
               Map.merge(webhook_log_2, %{status: "Error"}),
               Map.merge(webhook_log_1, %{status: "Success"})
             ] ==
               WebhookLog.list_webhook_logs(%{opts: %{order: :desc}, filter: attrs})

      #  filter by contact_phone

      webhook_log = webhook_log_1 |> Repo.preload([:contact])
      phone = webhook_log.contact.phone

      assert [
               Map.merge(webhook_log_1, %{status: "Success"})
             ] ==
               WebhookLog.list_webhook_logs(%{
                 filter: %{contact_phone: phone}
               })
    end

    test "count_webhook_logs/0 returns count of all webhook logs", attrs do
      logs_count = WebhookLog.count_webhook_logs(%{filter: attrs})

      Fixtures.webhook_log_fixture(attrs)

      assert WebhookLog.count_webhook_logs(%{filter: attrs}) == logs_count + 1
    end
  end

  describe "Webhook.update_log/2 failure handling" do
    test "records %{success: false, reason: _} as status 400 with the reason as error", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      result = %{success: false, reason: "Kaapi STT failed"}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 400
      assert log.error == "Kaapi STT failed"
      assert log.response_json == result
    end

    test "falls back to :error when :reason is absent", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      result = %{success: false, error: "Bad input"}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 400
      assert log.error == "Bad input"
    end

    test "falls back to :message when :reason and :error are absent", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      result = %{success: false, message: "Something went wrong"}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 400
      assert log.error == "Something went wrong"
    end

    test "defaults to a generic error when no reason-like field is present", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      result = %{success: false}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 400
      assert log.error == "Webhook failure"
    end

    test "leaves success maps as status 200 with no error", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      result = %{success: true, parsed_msg: "ok"}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 200
      assert log.error == nil
    end

    test "treats a map without a success key as a 200 response(for get_buttons and check_response webhook)",
         attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      result = %{response: "ok", extra: 1}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 200
      assert log.error == nil
    end

    test "handles non-binary reason (e.g. a decoded JSON map) without crashing", attrs do
      webhook_log = Fixtures.webhook_log_fixture(attrs)
      # Bhasini sets %{success: false, reason: body} on a 500 with body being a
      # decoded JSON map. to_string/1 would raise on that; the cond path uses
      # inspect/1 instead so the log row still gets written.
      result = %{success: false, reason: %{"error" => "upstream blew up"}}

      assert {:ok, log} = Webhook.update_log(webhook_log, result)
      assert log.status_code == 400
      assert is_binary(log.error)
      assert String.contains?(log.error, "upstream blew up")
    end
  end

  describe "Webhook.parse_callback_response/1 Kaapi wording sanitization" do
    test "rewrites 'contact Kaapi' to 'contact the Glific Team' in a text output message" do
      params = %{
        "data" => %{
          "response" => %{
            "output" => %{
              "type" => "text",
              "content" => %{
                "value" =>
                  "STT response is missing transcribed text. Gemini returned an empty result. If the issue persists, contact Kaapi."
              }
            }
          }
        },
        "metadata" => %{"organization_id" => 1},
        "success" => false
      }

      response = Webhook.parse_callback_response(params)

      refute response["message"] =~ "contact Kaapi"
      assert response["message"] =~ "contact the Glific Team"
    end

    test "applies the sanitizer to audio output messages too, as a no-op on base64 TTS content" do
      audio_content = Base.encode64("contact Kaapi fake audio bytes")

      params = %{
        "data" => %{
          "response" => %{
            "output" => %{
              "type" => "audio",
              "content" => %{"value" => audio_content}
            }
          }
        },
        "metadata" => %{"organization_id" => 1},
        "success" => true
      }

      response = Webhook.parse_callback_response(params)

      assert response["message"] == audio_content
    end
  end

  describe "webhook address checks" do
    setup attrs do
      contact = Fixtures.contact_fixture(attrs)

      {:ok, context} =
        FlowContext.create_flow_context(%{
          flow_id: 1,
          flow_uuid: Ecto.UUID.generate(),
          contact_id: contact.id,
          organization_id: attrs.organization_id
        })

      %{context: Repo.preload(context, [:contact, :flow])}
    end

    @blocked_error "Webhook URL must be a public http or https address"

    defp run_webhook(context, method, url, body \\ %{}) do
      action = %Action{
        headers: %{"Accept" => "application/json"},
        method: method,
        url: url,
        body: Jason.encode!(body)
      }

      assert Webhook.execute(action, context) == nil
      Oban.drain_queue(queue: :webhook)
      Repo.get_by!(WebhookLog, flow_context_id: context.id)
    end

    test "refuses loopback, private network and cloud metadata addresses", %{context: context} do
      Req.Test.stub(Webhook, fn _conn -> flunk("an internal address was requested") end)

      for url <- [
            "http://169.254.169.254/latest/meta-data/iam/security-credentials/",
            "http://127.0.0.1:4000/api",
            "http://10.0.0.5/hook",
            "http://localhost/hook",
            "http://internal.example/hook"
          ] do
        Repo.delete_all(WebhookLog)
        webhook_log = run_webhook(context, "GET", url)
        assert webhook_log.error == @blocked_error
        assert webhook_log.status_code == 400
      end
    end

    test "refuses a host when any address it resolves to is internal", %{context: context} do
      Req.Test.stub(Webhook, fn _conn -> flunk("an internal address was requested") end)

      webhook_log = run_webhook(context, "POST", "https://mixed.example/hook")
      assert webhook_log.error == @blocked_error
    end

    test "refuses schemes other than http and https", %{context: context} do
      Req.Test.stub(Webhook, fn _conn -> flunk("a non-http scheme was requested") end)

      webhook_log = run_webhook(context, "POST", "file:///etc/passwd")
      assert webhook_log.error == @blocked_error
    end

    test "GET sends the body as query parameters, keeping the URL's own", %{context: context} do
      test_pid = self()

      Req.Test.stub(Webhook, fn conn ->
        send(test_pid, {:query, conn.query_string})
        Plug.Conn.send_resp(conn, 200, Jason.encode!(%{"ok" => "yes"}))
      end)

      webhook_log =
        run_webhook(context, "GET", "https://example.com/hook?static=1", %{
          "name" => "Asha Rao",
          "tags" => ["a", "b"]
        })

      assert_received {:query, query_string}
      assert query_string == "static=1&name=Asha+Rao&organization_id=1&tags%5B%5D=a&tags%5B%5D=b"

      assert webhook_log.status_code == 200
      assert webhook_log.response_json == %{"ok" => "yes"}
    end

    test "POST sends the body and headers to a public address", %{context: context} do
      test_pid = self()

      Req.Test.stub(Webhook, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request, conn.method, body, Plug.Conn.get_req_header(conn, "accept")})
        Plug.Conn.send_resp(conn, 200, Jason.encode!(@results))
      end)

      webhook_log = run_webhook(context, "POST", "https://example.com/hook", %{"key" => "value"})

      assert_received {:request, "POST", body, ["application/json"]}
      assert Jason.decode!(body)["key"] == "value"
      assert webhook_log.response_json == @results
    end

    test "a non-2xx JSON reply is logged as text, not decoded", %{context: context} do
      Req.Test.stub(Webhook, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, ~s({"error":"boom"}))
      end)

      webhook_log = run_webhook(context, "POST", "https://example.com/hook")
      assert webhook_log.error == ~s(Did not return a 200..299 status code{"error":"boom"})
    end

    test "a redirect is not followed", %{context: context} do
      Req.Test.stub(Webhook, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://169.254.169.254/")
        |> Plug.Conn.send_resp(302, "")
      end)

      webhook_log = run_webhook(context, "GET", "https://example.com/hook")
      assert webhook_log.error == "Did not return a 200..299 status code"
    end
  end

  test "execute a webhook with a POST request, consecutive webhook calls should not work",
       attrs do
    Tesla.Mock.mock(fn
      %{method: :post} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(@results)
        }
    end)

    attrs = %{
      flow_id: 1,
      flow_uuid: Ecto.UUID.generate(),
      contact_id: Fixtures.contact_fixture(attrs).id,
      organization_id: attrs.organization_id
    }

    {:ok, context} = FlowContext.create_flow_context(attrs)
    context = Repo.preload(context, [:contact, :flow])

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "POST",
      url: "some url",
      body: Jason.encode!(@action_body)
    }

    assert Webhook.execute(action, context) == nil
    assert Webhook.execute(action, context) == nil
    jobs = all_enqueued(worker: Webhook, prefix: "global")
    # although we had 2 webhook calls, only 1 job got enqueued
    assert 1 == length(jobs)
  end

  test "execute a webhook where url is parse_via_gpt_vision, consecutive webhook calls should work",
       attrs do
    Tesla.Mock.mock(fn
      %{url: "https://api.openai.com/v1/chat/completions"} ->
        %Tesla.Env{
          status: 200,
          body: %{
            "choices" => [
              %{
                "message" => %{
                  "content" => "{\"maximum_value\":\"10\",\"minimum_value\":\"1\"}"
                }
              }
            ]
          }
        }
    end)

    attrs = %{
      flow_id: 1,
      flow_uuid: Ecto.UUID.generate(),
      contact_id: Fixtures.contact_fixture(attrs).id,
      organization_id: attrs.organization_id
    }

    {:ok, context} = FlowContext.create_flow_context(attrs)
    context = Repo.preload(context, [:contact, :flow])

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "FUNCTION",
      url: "parse_via_gpt_vision",
      body: Jason.encode!(@action_body)
    }

    assert Webhook.execute(action, context) == nil
    assert Webhook.execute(action, context) == nil

    [%{priority: 0, queue: "gpt_webhook_queue"} | _] =
      jobs = all_enqueued(worker: Webhook, prefix: "global")

    assert 2 == length(jobs)
  end

  test "execute a webhook where url is geolocation, consecutive webhook calls should not work",
       attrs do
    Tesla.Mock.mock(fn
      %{method: :get} ->
        %Tesla.Env{
          status: 200,
          body:
            Jason.encode!(%{
              "results" => [
                %{
                  "address_components" => [
                    %{"long_name" => "San Francisco", "types" => ["locality"]},
                    %{"long_name" => "CA", "types" => ["administrative_area_level_1"]},
                    %{"long_name" => "USA", "types" => ["country"]}
                  ],
                  "formatted_address" => "San Francisco, CA, USA"
                }
              ]
            })
        }
    end)

    attrs = %{
      flow_id: 1,
      flow_uuid: Ecto.UUID.generate(),
      contact_id: Fixtures.contact_fixture(attrs).id,
      organization_id: attrs.organization_id
    }

    {:ok, context} = FlowContext.create_flow_context(attrs)
    context = Repo.preload(context, [:contact, :flow])

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "FUNCTION",
      url: "geolocation",
      body: Jason.encode!(@action_body)
    }

    assert Webhook.execute(action, context) == nil
    assert Webhook.execute(action, context) == nil
    jobs = all_enqueued(worker: Webhook, prefix: "global")
    # although we had 2 webhook calls for geolocation, only 1 job got enqueued
    assert 1 == length(jobs)
  end

  test "execute a webhook function send_wa_group_poll",
       attrs do
    wa_phone = Fixtures.wa_managed_phone_fixture(attrs)
    flow = Fixtures.flow_fixture(%{name: "polls"})

    FlowRevision
    |> where([f], f.flow_id == ^flow.id)
    |> update([f], set: [status: "published"])
    |> Repo.update_all([])

    attrs = %{
      flow_id: flow.id,
      flow_uuid: flow.uuid,
      wa_group_id:
        Fixtures.wa_group_fixture(attrs |> Map.put(:wa_managed_phone_id, wa_phone.id)).id,
      organization_id: attrs.organization_id
    }

    poll = Fixtures.wa_poll_fixture(%{label: "poll_a"})

    action_body = %{
      wa_group: "@wa_group",
      poll_uuid: "#{poll.uuid}"
    }

    {:ok, context} = FlowContext.create_flow_context(attrs)
    context = Repo.preload(context, [:wa_group, :flow])

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "FUNCTION",
      url: "send_wa_group_poll",
      body: Jason.encode!(action_body)
    }

    assert Webhook.execute(action, context) == nil
    jobs = all_enqueued(worker: Webhook, prefix: "global")
    assert 1 == length(jobs)
  end

  test "after executing a webhook the uuids_seen value should be preserved",
       attrs do
    Tesla.Mock.mock(fn
      %{url: "https://api.openai.com/v1/chat/completions"} ->
        %Tesla.Env{
          status: 200,
          body: %{
            "choices" => [
              %{
                "message" => %{
                  "content" => "{\"maximum_value\":\"10\",\"minimum_value\":\"1\"}"
                }
              }
            ]
          }
        }
    end)

    flow_uuid = Ecto.UUID.generate()

    attrs = %{
      flow_id: 1,
      flow_uuid: flow_uuid,
      contact_id: Fixtures.contact_fixture(attrs).id,
      organization_id: attrs.organization_id
    }

    {:ok, context} = FlowContext.create_flow_context(attrs)

    context =
      context
      |> Repo.preload([:contact, :flow])
      |> Map.put(:uuids_seen, %{flow_uuid => 1})

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "FUNCTION",
      url: "parse_via_gpt_vision",
      body: Jason.encode!(@action_body)
    }

    assert Webhook.execute(action, context) == nil
    [job] = all_enqueued(worker: Webhook, prefix: "global")
    assert job.queue == "gpt_webhook_queue"
    context_map = job.args["context"]
    assert context_map["uuids_seen"] == %{flow_uuid => 1}
  end

  test "custom_certificate webhook should run in its own queue",
       attrs do
    flow_uuid = Ecto.UUID.generate()

    attrs = %{
      flow_id: 1,
      flow_uuid: flow_uuid,
      contact_id: Fixtures.contact_fixture(attrs).id,
      organization_id: attrs.organization_id
    }

    {:ok, context} = FlowContext.create_flow_context(attrs)

    context =
      context
      |> Repo.preload([:contact, :flow])
      |> Map.put(:uuids_seen, %{flow_uuid => 1})

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "FUNCTION",
      url: "create_certificate",
      body:
        Jason.encode!(%{
          certificate_id: 1,
          results: "@results"
        })
    }

    assert Webhook.execute(action, context) == nil
    [job] = all_enqueued(worker: Webhook, prefix: "global")
    assert job.queue == "custom_certificate"
  end

  # FUNCTION webhooks store the function name in `url`. A blank URL is a flow-author
  # misconfiguration that used to MatchError in create_log/4 and crash MessageWorker.
  test "FUNCTION webhook with blank URL logs the error and takes the Failure exit",
       attrs do
    flow = Fixtures.flow_fixture(%{name: "blank url function webhook"})
    node_uuid = "5b3a6a3e-6f32-4b7e-9a1c-2f0d8c1e7a11"
    success_node_uuid = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
    failure_node_uuid = "b2c3d4e5-f6a7-8901-bcde-f12345678901"

    definition = %{
      "uuid" => flow.uuid,
      "name" => flow.name,
      "type" => "messaging",
      "language" => "base",
      "spec_version" => "14.3.0",
      "localization" => %{},
      "_ui" => %{
        "nodes" => %{
          node_uuid => %{"type" => "split_by_webhook", "position" => %{"top" => 0, "left" => 0}},
          success_node_uuid => %{"type" => "execute_actions", "position" => %{"top" => 100, "left" => 0}},
          failure_node_uuid => %{"type" => "execute_actions", "position" => %{"top" => 100, "left" => 200}}
        }
      },
      "nodes" => [
        %{
          "uuid" => node_uuid,
          "actions" => [
            %{
              "uuid" => Ecto.UUID.generate(),
              "type" => "call_webhook",
              "url" => "",
              "method" => "FUNCTION",
              "headers" => %{},
              "body" => Jason.encode!(%{custom_key: "asst_test"}),
              "result_name" => "webhook_result"
            }
          ],
          "router" => %{
            "type" => "switch",
            "operand" => "@webhook.status",
            "result_name" => "",
            "default_category_uuid" => "499bb916-ef3b-4772-9ebc-b569540acaaf",
            "categories" => [
              %{
                "uuid" => "7cd46d6b-0544-4b88-abaa-da5fb03b1cbd",
                "name" => "Success",
                "exit_uuid" => "0e239299-c480-40ab-ac7d-cde64a1620ed"
              },
              %{
                "uuid" => "499bb916-ef3b-4772-9ebc-b569540acaaf",
                "name" => "Failure",
                "exit_uuid" => "79d7ccb2-e481-4414-be9f-6c27357da1fd"
              }
            ],
            "cases" => [
              %{
                "uuid" => "9748478e-4f37-4fc5-9e02-0a94e6bd998a",
                "type" => "has_number_between",
                "category_uuid" => "7cd46d6b-0544-4b88-abaa-da5fb03b1cbd",
                "arguments" => ["200", "299"]
              }
            ]
          },
          "exits" => [
            %{
              "uuid" => "0e239299-c480-40ab-ac7d-cde64a1620ed",
              "destination_uuid" => success_node_uuid
            },
            %{
              "uuid" => "79d7ccb2-e481-4414-be9f-6c27357da1fd",
              "destination_uuid" => failure_node_uuid
            }
          ]
        },
        %{
          "uuid" => success_node_uuid,
          "actions" => [
            %{
              "uuid" => Ecto.UUID.generate(),
              "type" => "send_msg",
              "text" => "blank_url_success"
            }
          ],
          "exits" => [
            %{"uuid" => Ecto.UUID.generate(), "destination_uuid" => nil}
          ]
        },
        %{
          "uuid" => failure_node_uuid,
          "actions" => [
            %{
              "uuid" => Ecto.UUID.generate(),
              "type" => "send_msg",
              "text" => "blank_url_failure"
            }
          ],
          "exits" => [
            %{"uuid" => Ecto.UUID.generate(), "destination_uuid" => nil}
          ]
        }
      ]
    }

    FlowRevision
    |> where([f], f.flow_id == ^flow.id)
    |> update([f], set: [status: "published", definition: ^definition])
    |> Repo.update_all([])

    contact = Fixtures.contact_fixture(attrs)

    {:ok, context} =
      FlowContext.create_flow_context(%{
        flow_id: flow.id,
        flow_uuid: flow.uuid,
        node_uuid: node_uuid,
        contact_id: contact.id,
        organization_id: attrs.organization_id
      })

    context = Repo.preload(context, [:contact, :flow])

    action = %Action{
      headers: %{"Accept" => "application/json"},
      method: "FUNCTION",
      url: "",
      body: Jason.encode!(%{custom_key: "asst_test"}),
      result_name: "webhook_result",
      uuid: Ecto.UUID.generate()
    }

    # Must not raise MatchError — MessageWorker previously crashed here.
    assert Webhook.execute(action, context) == nil

    [job] = all_enqueued(worker: Webhook, prefix: "global")
    webhook_log = Repo.get!(WebhookLog, job.args["webhook_log_id"])
    assert webhook_log.url == "(missing)"
    assert webhook_log.error == "Webhook URL can't be blank"
    assert webhook_log.status_code == 400

    assert :ok = perform_job(Webhook, job.args)

    webhook_log = Repo.get!(WebhookLog, job.args["webhook_log_id"])
    assert webhook_log.error == inspect("Webhook URL can't be blank")
    assert webhook_log.status_code == 400

    # Distinct exit destinations: Failure sends blank_url_failure, Success would send
    # blank_url_success. Assert Failure routing (passes only when Failure exit is taken).
    assert {:ok, _} =
             Repo.fetch_by(Message, %{body: "blank_url_failure", contact_id: contact.id})

    assert {:error, _} =
             Repo.fetch_by(Message, %{body: "blank_url_success", contact_id: contact.id})

    updated_context = Repo.get!(FlowContext, context.id)
    assert updated_context.completed_at != nil
    assert is_nil(updated_context.node_uuid)
  end
end
