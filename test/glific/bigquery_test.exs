defmodule Glific.BigQueryTest do
  @moduledoc false
  use Glific.DataCase
  use Oban.Pro.Testing, repo: Glific.Repo
  use ExUnit.Case
  import Mock

  alias Glific.{
    BigQuery,
    BigQuery.BigQueryJob,
    BigQuery.BigQueryWorker,
    BigQuery.Schema,
    Communications.WebMessage,
    Contacts.Contact,
    Contacts.ContactHistory,
    Contacts.ContactIdentity,
    Flows.Flow,
    Flows.FlowResult,
    Flows.FlowRevision,
    Flows.MessageBroadcast,
    Partners,
    Partners.Saas,
    Repo,
    RepoReplica,
    Seeds.SeedsDev
  }

  import Glific.Fixtures

  alias GoogleApi.BigQuery.V2.Connection

  setup_with_mocks([
    {
      Goth.Token,
      [:passthrough],
      [
        for_scope: fn _url ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end,
        fetch: fn _source ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ]
    }
  ]) do
    %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}
  end

  setup do
    organization = SeedsDev.seed_organizations()

    default_goth_json = """
    {
    "project_id": "DEFAULTPROJECTID",
    "private_key_id": "DEFAULT API KEY",
    "client_email": "DEFAULT CLIENT EMAIL",
    "private_key": "DEFAULT PRIVATE KEY"
    }
    """

    valid_attrs = %{
      secrets: %{"service_account" => default_goth_json},
      is_active: true,
      shortcode: "bigquery",
      organization_id: organization.id
    }

    Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 200, body: "{}"} end)
    {:ok, _credential} = Partners.create_credential(valid_attrs)
    SeedsDev.seed_contacts(organization)
    SeedsDev.seed_messages()
    SeedsDev.seed_flows()
    SeedsDev.seed_flow_results(organization)
    :ok
  end

  test "periodic_updates/4 should create job for to remove duplicate contact",
       %{global_schema: global_schema} = attrs do
    BigQueryWorker.periodic_updates(attrs.organization_id)
    assert_enqueued(worker: BigQueryWorker, prefix: global_schema)
    Oban.drain_queue(queue: :bigquery)
  end

  test "periodic_updates/1 skips dedup jobs for insert-only tables",
       %{global_schema: global_schema} = attrs do
    BigQueryWorker.periodic_updates(attrs.organization_id)

    # Updatable tables still get a duplicate-removal job enqueued.
    assert_enqueued(
      worker: BigQueryWorker,
      args: %{table: "contacts", remove_duplicates: true},
      prefix: global_schema
    )

    # Insert-only tables (see BigQuery.ignore_updates_for_table/0) are never re-synced,
    # so no dedup job should be enqueued for them.
    for table <- BigQuery.ignore_updates_for_table() do
      refute_enqueued(
        worker: BigQueryWorker,
        args: %{table: table, remove_duplicates: true},
        prefix: global_schema
      )
    end

    Oban.drain_queue(queue: :bigquery)
  end

  test "handle_insert_query_response/3 should deactivate bigquery credentials", attrs do
    BigQuery.handle_insert_query_response(
      {:error, %{body: "{\"error\":{\"code\":404,\"status\":\"PERMISSION_DENIED\"}}"}},
      attrs.organization_id,
      table: "messages",
      max_id: 10
    )

    {:ok, credential} = Partners.get_credential(%{organization_id: 1, shortcode: "bigquery"})
    assert false == credential.is_active
  end

  test "make_job_to_remove_duplicate/2 should delete duplicate messages", attrs do
    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
          end
        ]
      }
    ]) do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      assert :ok == BigQuery.make_job_to_remove_duplicate("messages", attrs.organization_id)
    end
  end

  test "make_job_to_remove_duplicate/2 should raise info log", attrs do
    Tesla.Mock.mock(fn
      %{method: :post} ->
        %Tesla.Env{
          status: 200
        }
    end)

    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
          end
        ]
      }
    ]) do
      # we'll need to figure out how to check if this did the right thing
      # making sure the log message is printed is quite useless
      BigQuery.make_job_to_remove_duplicate("messages", attrs.organization_id)
    end
  end

  test "make_job_to_remove_duplicate/2 should override Hackney's default recv_timeout",
       attrs do
    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
          end
        ]
      }
    ]) do
      Tesla.Mock.mock(fn %{method: :post} = env ->
        assert env.opts[:adapter][:recv_timeout] == 150_000
        assert Jason.decode!(env.body)["timeoutMs"] == 120_000
        assert env.url =~ "/queries"

        %Tesla.Env{status: 200}
      end)

      assert :ok == BigQuery.make_job_to_remove_duplicate("messages", attrs.organization_id)
    end
  end

  describe "bigquery_error_summary/1" do
    @envelope_body """
    {
      "error": {
        "code": 400,
        "message": "TIMESTAMP_SUB does not support the MONTH date part when the argument is TIMESTAMP type at [10:33]",
        "errors": [
          {
            "message": "TIMESTAMP_SUB does not support the MONTH date part when the argument is TIMESTAMP type at [10:33]",
            "domain": "global",
            "reason": "invalidQuery",
            "location": "q",
            "locationType": "parameter"
          },
          {
            "message": "Query was stopped",
            "domain": "global",
            "reason": "stopped"
          }
        ],
        "status": "INVALID_ARGUMENT"
      }
    }
    """

    test "keeps the status, every reason and the whole body on a single line" do
      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: @envelope_body})

      assert String.starts_with?(
               summary,
               "http_status=400 bq_status=INVALID_ARGUMENT reason=invalidQuery,stopped body="
             )

      assert summary =~ "TIMESTAMP_SUB does not support the MONTH date part"
      assert summary =~ "Query was stopped"
      refute summary =~ "\n"
      refute summary =~ "\\n"
    end

    test "logs a long response in full after the status and reason" do
      body =
        ~s({"error":{"code":400,"message":"Syntax error: ) <>
          String.duplicate("very long query text ", 300) <>
          ~s(","errors":[{"domain":"global","reason":"invalidQuery"}],"status":"INVALID_ARGUMENT"}})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

      assert byte_size(body) > 4096

      assert String.starts_with?(
               summary,
               "http_status=400 bq_status=INVALID_ARGUMENT reason=invalidQuery body="
             )

      assert String.ends_with?(summary, ~s("status":"INVALID_ARGUMENT"}}))
      refute summary =~ "<> ..."
      refute summary =~ "\n"
    end

    test "falls back to inspect for a body that is not JSON" do
      summary =
        BigQuery.bigquery_error_summary(%Tesla.Env{status: 503, body: "upstream\nunavailable"})

      assert summary == ~s(http_status=503 body="upstream\\nunavailable")
    end

    test "lifts the reason out of a top-level errors array" do
      body =
        ~s({"kind":"bigquery#queryResponse","jobComplete":true,"errors":) <>
          ~s([{"reason":"invalidQuery","location":"query","message":"UPDATE or DELETE ) <>
          ~s(statement over table would affect rows in the streaming buffer"}]})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

      assert String.starts_with?(summary, "http_status=400 reason=invalidQuery body=")
      assert summary =~ "would affect rows in the streaming buffer"
      refute summary =~ "\n"
    end

    test "prints the reason from every record in the errors array" do
      body =
        ~s({"error":{"code":400,"status":"INVALID_ARGUMENT","errors":[) <>
          ~s({"domain":"global","reason":"invalidQuery","message":"first"},) <>
          ~s({"domain":"global","reason":"accessDenied","message":"second"},) <>
          ~s({"domain":"global","reason":"rateLimitExceeded","message":"third"}]}})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

      assert String.starts_with?(
               summary,
               "http_status=400 bq_status=INVALID_ARGUMENT " <>
                 "reason=invalidQuery,accessDenied,rateLimitExceeded body="
             )
    end

    test "prints every reason from a top-level errors array too" do
      body = ~s({"errors":[{"reason":"invalidQuery"},{"reason":"accessDenied"}]})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

      assert String.starts_with?(
               summary,
               "http_status=400 reason=invalidQuery,accessDenied body="
             )
    end

    test "skips records whose reason is missing or not a string" do
      body =
        ~s({"error":{"status":"INVALID_ARGUMENT","errors":[) <>
          ~s({"reason":"invalidQuery"},{"domain":"global"},{"reason":{"a":1}},) <>
          ~s("not-a-map",{"reason":"accessDenied"}]}})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

      assert String.starts_with?(
               summary,
               "http_status=400 bq_status=INVALID_ARGUMENT reason=invalidQuery,accessDenied body="
             )
    end

    test "renders a blank reason when the errors value is not a populated list" do
      for errors <- [~s({}), ~s([]), ~s("accessDenied"), ~s([{"domain":"global"}]), "null"] do
        body = ~s({"error":{"code":403,"errors":#{errors},"status":"PERMISSION_DENIED"}})

        summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 403, body: body})

        assert String.starts_with?(
                 summary,
                 "http_status=403 bq_status=PERMISSION_DENIED reason= body="
               )
      end
    end

    test "renders a blank reason when the reason is not a string" do
      for reason <- [~s({"a":1}), ~s([{"a":1}]), "42", "true", "null"] do
        body = ~s({"error":{"errors":[{"reason":#{reason}}],"status":"INVALID_ARGUMENT"}})

        summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

        assert String.starts_with?(
                 summary,
                 "http_status=400 bq_status=INVALID_ARGUMENT reason= body="
               )
      end
    end

    test "collapses whitespace in every reason so the entry stays on one line" do
      body =
        ~s({"error":{"errors":[{"reason":"access\\n  denied\\tnow"},) <>
          ~s({"reason":"quota\\nexceeded"}]}})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 403, body: body})

      assert String.starts_with?(
               summary,
               "http_status=403 bq_status= reason=access denied now,quota exceeded "
             )

      refute summary =~ "\n"
      refute summary =~ "\t"
    end

    test "renders no fields when the body is neither known shape" do
      for body <- [~s({"error":"invalid_grant"}), ~s({"errors":[]}), "upstream unavailable", ""] do
        summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 503, body: body})

        assert String.starts_with?(summary, "http_status=503 body=")
      end
    end

    test "never leaks the Tesla client middleware" do
      summary =
        BigQuery.bigquery_error_summary(%Tesla.Env{
          status: 400,
          body: @envelope_body,
          __client__: %Tesla.Client{}
        })

      refute summary =~ "__client__"
      refute summary =~ "Bearer"
    end

    test "handles a non-response error term" do
      assert BigQuery.bigquery_error_summary(:timeout) == ":timeout"
    end

    test "logs an oversized body in full" do
      body =
        ~s({"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Syntax error: ) <>
          String.duplicate("very long query text ", 500) <> ~s("}})

      summary = BigQuery.bigquery_error_summary(%Tesla.Env{status: 400, body: body})

      assert byte_size(body) > 8192
      assert summary =~ "bq_status=INVALID_ARGUMENT"
      assert summary =~ String.duplicate("very long query text ", 500)
      refute summary =~ "<> ..."
      refute summary =~ "\n"
    end
  end

  test "handle_insert_query_response/3 should raise error", attrs do
    assert_raise RuntimeError, fn ->
      BigQuery.handle_insert_query_response(
        {:error, %{body: "{\"error\":{\"code\":404,\"status\":\"UNKNOWN_ERROR\"}}"}},
        attrs.organization_id,
        table: "messages",
        max_id: 10
      )
    end
  end

  @delete_query """
  DELETE FROM `test_dataset.messages`
  WHERE struct(id, updated_at, bq_uuid) IN (
    SELECT STRUCT(id, updated_at, bq_uuid)  FROM (
      SELECT id, updated_at, bq_uuid, ROW_NUMBER() OVER (
        PARTITION BY delta.id ORDER BY delta.updated_at DESC
      ) AS rn
      FROM `test_dataset.messages` delta
      WHERE updated_at < DATETIME(TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 3 HOUR),
        'Asia/Kolkata')
      AND inserted_at >= DATETIME(TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 90 DAY), 'Asia/Kolkata')) a WHERE a.rn <> 1 ORDER BY id);
  """

  test "generate_duplicate_removal_query/3 should create sql query", attrs do
    Tesla.Mock.mock(fn
      %{method: :post} ->
        %Tesla.Env{
          status: 200,
          body: "{\"clear\":{\"code\":200,\"status\":\"TABLE_CREATED\"}}"
        }
    end)

    conn = %Tesla.Client{
      adapter: nil,
      fun: nil,
      post: [],
      pre: [
        {Tesla.Middleware.Headers, :call,
         [
           [
             {"authorization", "Bearer ya29.c.Kp0B9Acz3QK1"}
           ]
         ]}
      ]
    }

    assert @delete_query ==
             BigQuery.generate_duplicate_removal_query(
               "messages",
               %{conn: conn, project_id: "test_project", dataset_id: "test_dataset"},
               attrs.organization_id
             )
  end

  test "generate_duplicate_removal_query/3 omits the inserted_at filter for non-partitioned tables",
       attrs do
    query =
      BigQuery.generate_duplicate_removal_query(
        "contacts",
        %{project_id: "test_project", dataset_id: "test_dataset"},
        attrs.organization_id
      )

    assert query =~ "DELETE FROM `test_dataset.contacts`"
    refute query =~ "INTERVAL 90 DAY"
  end

  test "generate_duplicate_removal_query/3 only uses date parts TIMESTAMP_SUB accepts", attrs do
    # BigQuery's TIMESTAMP_SUB rejects anything larger than DAY, and the failure is a
    # query-analysis error, so an invalid part breaks the dedup for every org silently.
    for table <- ~w(messages flow_contexts flow_results wa_messages messages_media contacts) do
      query =
        BigQuery.generate_duplicate_removal_query(
          table,
          %{project_id: "test_project", dataset_id: "test_dataset"},
          attrs.organization_id
        )

      parts =
        Regex.scan(~r/TIMESTAMP_SUB\(.*?INTERVAL \d+ (\w+)\)/s, query, capture: :all_but_first)

      refute parts == [], "#{table}: expected at least one TIMESTAMP_SUB in the dedup query"

      for [part] <- parts do
        assert part in ~w(MICROSECOND MILLISECOND SECOND MINUTE HOUR DAY),
               "#{table}: TIMESTAMP_SUB does not support the #{part} date part"
      end
    end
  end

  test "handle_insert_query_response/3 should update table", attrs do
    job_table1 = Glific.Jobs.get_bigquery_job(attrs.organization_id, "messages")

    BigQuery.handle_insert_query_response(
      {:ok, %{insertErrors: nil}},
      attrs.organization_id,
      table: "messages",
      max_id: 10
    )

    job_table2 = Glific.Jobs.get_bigquery_job(attrs.organization_id, "messages")
    assert job_table2.table_id > job_table1.table_id

    # Incident #274: insertErrors used to raise and crash-loop the Oban job. It is now
    # logged (see Glific.log_error/2) and the function falls through to its :ok return.
    assert :ok ==
             BigQuery.handle_insert_query_response(
               {:ok, %{insertErrors: %{error: "Some errors"}}},
               attrs.organization_id,
               table: "messages",
               max_id: 10
             )

    assert :ok ==
             BigQuery.handle_insert_query_response(
               {:ok, %{insertErrors: nil}},
               attrs.organization_id,
               table: "messages",
               max_id: nil
             )
  end

  test "alter_tables/4 logs a dataset or table schema update that BigQuery refuses", %{
    organization_id: org_id
  } do
    level = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: level) end)
    conn = Connection.new("0xFAKETOKEN_Q=")

    dataset_url =
      "https://bigquery.googleapis.com/bigquery/v2/projects/DEFAULTPROJECTID/datasets/917834811114"

    Tesla.Mock.mock(fn %Tesla.Env{method: :get, url: ^dataset_url} ->
      %Tesla.Env{status: 404, body: Jason.encode!(%{"error" => %{"status" => "NOT_FOUND"}})}
    end)

    assert ExUnit.CaptureLog.capture_log(fn ->
             BigQuery.alter_tables(conn, org_id, "917834811114", "DEFAULTPROJECTID")
           end) =~ "BigQuery schema update failed for org_id: #{org_id}, dataset 917834811114"

    test_pid = self()
    contacts_url = dataset_url <> "/tables/contacts"

    # The table updates run in supervised tasks, whose ancestor is the task supervisor rather than
    # this test, so they only see a global mock.
    refused_contacts_update = fn
      %Tesla.Env{method: :get, url: ^dataset_url} ->
        %Tesla.Env{status: 200, body: "{}"}

      %Tesla.Env{method: :put, url: ^contacts_url} ->
        send(test_pid, :contacts_update_refused)

        %Tesla.Env{
          status: 400,
          body: Jason.encode!(%{"error" => %{"status" => "INVALID_ARGUMENT"}})
        }

      %Tesla.Env{method: :put} ->
        %Tesla.Env{status: 200, body: "{}"}
    end

    Tesla.Mock.mock(refused_contacts_update)
    Tesla.Mock.mock_global(refused_contacts_update)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        BigQuery.alter_tables(conn, org_id, "917834811114", "DEFAULTPROJECTID")
        assert_receive :contacts_update_refused, 5_000
        Process.sleep(200)
      end)

    assert log =~ "BigQuery schema update failed for org_id: #{org_id}, contacts"
    refute log =~ "BigQuery schema update failed for org_id: #{org_id}, messages"
  end

  test "make_insert_query/4 does not raise when BigQuery reports insertErrors (regression for incident #274)",
       %{organization_id: org_id} do
    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
          end
        ]
      }
    ]) do
      url =
        "https://bigquery.googleapis.com/bigquery/v2/projects/DEFAULTPROJECTID/datasets/917834811114/tables/messages/insertAll"

      Tesla.Mock.mock(fn
        %Tesla.Env{method: :post, url: ^url} ->
          %Tesla.Env{
            status: 200,
            body:
              Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
                kind: "bigquery#tableDataInsertAllResponse",
                insertErrors: [
                  %GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponseInsertErrors{
                    index: 0,
                    errors: [
                      %GoogleApi.BigQuery.V2.Model.ErrorProto{
                        reason: "invalid",
                        message: "Malformed row: missing required field"
                      }
                    ]
                  }
                ]
              })
          }
      end)

      # Previously (pre-incident-274-fix) this call raised a RuntimeError from inside
      # handle_insert_query_response/3 and never returned, crash-looping the Oban job
      # that called it. Now it should complete normally and return :ok.
      assert :ok ==
               BigQuery.make_insert_query(
                 [%{json: %{id: 1, name: "test"}}],
                 "messages",
                 org_id,
                 max_id: 10,
                 last_updated_at: nil
               )
    end
  end

  test "handle_sync_errors/2 return ok atom when status is not ALREADY_EXISTS", attrs do
    error = %{
      "error" => %{
        "code" => 404,
        "status" => "NOT_FOUND"
      }
    }

    assert {:error, error} =
             BigQuery.handle_sync_errors(
               %{body: Jason.encode!(error)},
               attrs.organization_id,
               attrs
             )

    assert error == "Account deactivated with error code 404 status NOT_FOUND"
  end

  test "handle_sync_errors/2 should raise error when status is not ALREADY_EXISTS", attrs do
    assert_raise RuntimeError, fn ->
      BigQuery.handle_sync_errors(
        %{body: ""},
        attrs.organization_id,
        attrs
      )
    end
  end

  test "fetch_bigquery_credentials/2 should return credentials in ok tuple format", attrs do
    with_mock(
      Goth.Token,
      [],
      fetch: fn _url ->
        {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
      end
    ) do
      assert {:ok, value} = BigQuery.fetch_bigquery_credentials(attrs.organization_id)
      assert true == is_map(value)
    end
  end

  test "fetch_bigquery_credentials/2 should return nil and disable credentials", attrs do
    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:error,
             "Could not retrieve token, response: {\"error\":\"invalid_grant\",\"error_description\":\"Invalid grant: account not found\"}"}
          end
        ]
      }
    ]) do
      Glific.Caches.remove(attrs.organization_id, [{:provider_token, "bigquery"}])
      assert {:error, error} = BigQuery.fetch_bigquery_credentials(attrs.organization_id)
      assert error == "Error fetching token with Service Account JSON"

      {:ok, cred} =
        Partners.get_credential(%{organization_id: attrs.organization_id, shortcode: "bigquery"})

      assert cred.is_active == false
    end
  end

  test "decode_bigquery_credential/3 returns error for a missing service account without raising",
       attrs do
    credentials = %{secrets: %{}}
    org_contact = %{phone: "919999999999"}

    assert {:error, "Missing Service Account JSON"} =
             BigQuery.decode_bigquery_credential(credentials, org_contact, attrs.organization_id)
  end

  test "decode_bigquery_credential/3 returns error for a nil service account without raising",
       attrs do
    credentials = %{secrets: %{"service_account" => nil}}
    org_contact = %{phone: "919999999999"}

    assert {:error, "Missing Service Account JSON"} =
             BigQuery.decode_bigquery_credential(credentials, org_contact, attrs.organization_id)
  end

  test "decode_bigquery_credential/3 returns error for an invalid service account without raising",
       attrs do
    credentials = %{secrets: %{"service_account" => "not-a-json"}}
    org_contact = %{phone: "919999999999"}

    assert {:error, "Invalid Service Account JSON"} =
             BigQuery.decode_bigquery_credential(credentials, org_contact, attrs.organization_id)
  end

  test "decode_bigquery_credential/3 returns error for non-object service account json without raising",
       attrs do
    org_contact = %{phone: "919999999999"}

    for service_account_json <- ["[]", "null", "{}", ~s({"project_id": ""})] do
      credentials = %{secrets: %{"service_account" => service_account_json}}

      assert {:error, "Invalid Service Account JSON"} =
               BigQuery.decode_bigquery_credential(
                 credentials,
                 org_contact,
                 attrs.organization_id
               )
    end
  end

  test "handle_duplicate_removal_job_error/2 should log info on successful deletion",
       attrs do
    # we need to figure out how to check that this function did the right thing
    BigQuery.handle_duplicate_removal_job_error(
      {:ok, "successful"},
      "messages",
      %{},
      attrs.organization_id
    )
  end

  test "create_tables/3 should create tables" do
    Tesla.Mock.mock(fn
      %{method: :post} ->
        %Tesla.Env{
          status: 200,
          body: "{\"clear\":{\"code\":200,\"status\":\"TABLE_CREATED\"}}"
        }
    end)

    conn = %Tesla.Client{
      adapter: nil,
      fun: nil,
      post: [],
      pre: [
        {Tesla.Middleware.Headers, :call,
         [
           [
             {"authorization", "Bearer ya29.c.Kp0B9Acz3QK1"}
           ]
         ]}
      ]
    }

    assert :ok == BigQuery.create_tables(conn, 1, "test_dataset", "test_table")
  end

  test "create_tables/3 sets partitioning and clustering only where configured" do
    test_pid = self()

    Tesla.Mock.mock(fn %{method: :post} = env ->
      send(test_pid, {:insert_body, env.body})

      %Tesla.Env{
        status: 200,
        body: "{\"clear\":{\"code\":200,\"status\":\"TABLE_CREATED\"}}"
      }
    end)

    conn = %Tesla.Client{
      adapter: nil,
      fun: nil,
      post: [],
      pre: [
        {Tesla.Middleware.Headers, :call,
         [
           [
             {"authorization", "Bearer ya29.c.Kp0B9Acz3QK1"}
           ]
         ]}
      ]
    }

    assert :ok == BigQuery.create_tables(conn, 1, "test_dataset", "test_table")

    bodies = collect_insert_bodies()

    # Every partitioned table is MONTH-partitioned on inserted_at, clustered by its keys.
    partitioned_tables = %{
      "messages" => ["contact_phone", "flow_id"],
      "flow_contexts" => ["contact_phone", "flow_id"],
      "flow_results" => ["contact_phone", "name"],
      "contact_histories" => ["phone", "event_type"],
      "wa_messages" => ["wa_group_id", "contact_phone"],
      "messages_media" => ["content_type"]
    }

    for {table, cluster_fields} <- partitioned_tables do
      body = fetch_table_body(bodies, table)
      assert body["timePartitioning"] == %{"type" => "MONTH", "field" => "inserted_at"}
      assert body["clustering"] == %{"fields" => cluster_fields}
    end

    # Unpartitioned fact table: clustered (leading inserted_at) but not partitioned.
    conversations = fetch_table_body(bodies, "message_conversations")
    refute Map.has_key?(conversations, "timePartitioning")
    assert conversations["clustering"] == %{"fields" => ["inserted_at", "phone"]}

    # Dimension table: neither partitioned nor clustered.
    tags = fetch_table_body(bodies, "tags")
    refute Map.has_key?(tags, "timePartitioning")
    refute Map.has_key?(tags, "clustering")
  end

  # Drains the test mailbox of the JSON insert bodies captured by the mock.
  @spec collect_insert_bodies(list()) :: list(map())
  defp collect_insert_bodies(acc \\ []) do
    receive do
      {:insert_body, body} -> collect_insert_bodies([Jason.decode!(body) | acc])
    after
      0 -> acc
    end
  end

  @spec fetch_table_body(list(map()), String.t()) :: map() | nil
  defp fetch_table_body(bodies, table_id),
    do: Enum.find(bodies, &(get_in(&1, ["tableReference", "tableId"]) == table_id))

  test "alter_tables/3 should throw error tables" do
    Tesla.Mock.mock(fn
      %{method: :get} ->
        %Tesla.Env{
          headers: [
            {"x-goog-api-client", "gl-elixir/1.10.4 gax/0.4.0 gdcl/0.47.0"},
            {"authorization", "Bearer ya29.c.Kp0B9Acz3QK1"}
          ],
          method: :get,
          url:
            "https://bigquery.googleapis.com/bigquery/v2/projects/test_table/datasets/test_dataset"
        }
    end)

    conn = %Tesla.Client{
      adapter: nil,
      fun: nil,
      post: [],
      pre: [
        {Tesla.Middleware.Headers, :call,
         [
           [
             {"authorization", "Bearer ya29.c.Kp0B9Acz3QK1"}
           ]
         ]}
      ]
    }

    assert :ok == BigQuery.alter_tables(conn, 1, "test_dataset", "test_table")
  end

  @unix_time 1_464_096_368
  @formatted_time "2016-05-24 18:56:08"
  test "format_date/2 should create job for contacts", attrs do
    {:ok, datetime} = DateTime.from_unix(@unix_time)
    assert nil == BigQuery.format_date(nil, attrs.organization_id)
    assert @formatted_time == BigQuery.format_date(datetime, attrs.organization_id)

    assert @formatted_time ==
             BigQuery.format_date(DateTime.to_string(datetime), attrs.organization_id)

    # There are cases where we get date as a iso date only type, so handling that too
    assert "#{String.split(@formatted_time, " ") |> List.first()} 00:00:00" ==
             BigQuery.format_date(DateTime.to_date(datetime) |> to_string, attrs.organization_id)
  end

  test "make_job/4 forwards the real action, not \"unknown\"" do
    # Drives make_job -> make_insert_query -> handle_insert_query_response -> record so a
    # regression in forwarding :action is caught. Asserting on handle_insert_query_response
    # alone cannot see this — the action is dropped upstream of it.
    #
    # Mocks our own Instrumentation module rather than Appsignal: Appsignal is called from
    # every module in the app, so mocking it globally leaks into unrelated tests.
    parent = self()

    with_mocks([
      {Goth.Token, [:passthrough],
       [
         fetch: fn _ ->
           {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
         end
       ]},
      {Glific.BigQuery.Instrumentation, [:passthrough],
       [
         record: fn table, status, action, organization_id ->
           send(parent, {:record, table, status, action, organization_id})
           :ok
         end
       ]}
    ]) do
      Tesla.Mock.mock(fn %Tesla.Env{method: :post} ->
        %Tesla.Env{
          status: 200,
          body:
            Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
              kind: "bigquery#tableDataInsertAllResponse",
              insertErrors: nil
            })
        }
      end)

      BigQueryWorker.make_job([%{json: %{id: 1}}], :contacts, 1, %{
        action: :update,
        max_id: nil,
        last_updated_at: DateTime.utc_now()
      })

      assert_receive {:record, "contacts", :success, :update, 1}

      # The invariant is exactly one increment per job — assert_receive alone would pass
      # with a duplicate success counter still sitting in the mailbox.
      refute_received {:record, _, _, _, _}
    end
  end

  test "queue_table_data/3 should process and queue data correctly", %{organization_id: org_id} do
    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
          end
        ]
      }
    ]) do
      url =
        "https://bigquery.googleapis.com/bigquery/v2/projects/DEFAULTPROJECTID/datasets/917834811114/tables/contacts/insertAll"

      Tesla.Mock.mock(fn
        %Tesla.Env{method: :post, url: ^url} ->
          %Tesla.Env{
            status: 200,
            body:
              Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
                kind: "bigquery#tableDataInsertAllResponse",
                insertErrors: nil
              })
          }
      end)

      result = BigQueryWorker.queue_table_data("contacts", org_id, %{some_attr: "value"})
      assert result == :ok
    end
  end

  test "queue_table_data/3 exports a contact without a phone and its messages with a null phone",
       %{
         organization_id: organization_id
       } do
    contact = contact_without_phone_fixture(%{organization_id: organization_id})
    {:ok, message} = WebMessage.receive_message(contact, %{body: "hello"}, :text)

    BigQuery.insert_bigquery_jobs(organization_id)
    test_pid = self()

    Tesla.Mock.mock(fn
      %Tesla.Env{method: :post, url: url} = env ->
        table = url |> String.split("/tables/") |> List.last() |> String.split("/") |> hd()
        send(test_pid, {:insert_body, table, Jason.decode!(env.body)})

        %Tesla.Env{
          status: 200,
          body:
            Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
              kind: "bigquery#tableDataInsertAllResponse",
              insertErrors: nil
            })
        }
    end)

    assert :ok =
             BigQueryWorker.queue_table_data("contacts", organization_id, %{
               action: :insert,
               min_id: contact.id - 1,
               max_id: contact.id
             })

    assert :ok =
             BigQueryWorker.queue_table_data("messages", organization_id, %{
               action: :insert,
               min_id: message.id - 1,
               max_id: message.id
             })

    assert_receive {:insert_body, "contacts", %{"rows" => contact_rows}}
    assert %{"json" => contact_row} = Enum.find(contact_rows, &(&1["json"]["id"] == contact.id))
    assert contact_row["phone"] == nil

    assert_receive {:insert_body, "messages", %{"rows" => message_rows}}
    assert %{"json" => message_row} = Enum.find(message_rows, &(&1["json"]["id"] == message.id))
    assert message_row["contact_phone"] == nil
    assert message_row["sender_phone"] == nil
  end

  test "schemas of the tables with a channel include the channel column" do
    for schema <- [
          Schema.message_schema(),
          Schema.contact_history_schema(),
          Schema.flow_schema(),
          Schema.flow_context_schema(),
          Schema.message_broadcasts_schema()
        ] do
      assert %{type: "STRING", mode: "NULLABLE"} = Enum.find(schema, &(&1.name == "channel"))
    end
  end

  test "queue_table_data/3 exports the channel of messages and contact histories",
       %{organization_id: organization_id} do
    contact = contact_without_phone_fixture(%{organization_id: organization_id})
    {:ok, message} = WebMessage.receive_message(contact, %{body: "hello"}, :text)

    {:ok, history} =
      %ContactHistory{}
      |> ContactHistory.changeset(%{
        contact_id: contact.id,
        event_type: "contact_flow_started",
        event_label: "Flow Started",
        event_datetime: DateTime.utc_now(),
        channel: :web,
        organization_id: organization_id
      })
      |> Repo.insert()

    BigQuery.insert_bigquery_jobs(organization_id)
    test_pid = self()

    Tesla.Mock.mock(fn
      %Tesla.Env{method: :post, url: url} = env ->
        table = url |> String.split("/tables/") |> List.last() |> String.split("/") |> hd()
        send(test_pid, {:insert_body, table, Jason.decode!(env.body)})

        %Tesla.Env{
          status: 200,
          body:
            Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
              kind: "bigquery#tableDataInsertAllResponse",
              insertErrors: nil
            })
        }
    end)

    assert :ok =
             BigQueryWorker.queue_table_data("messages", organization_id, %{
               action: :insert,
               min_id: message.id - 1,
               max_id: message.id
             })

    assert :ok =
             BigQueryWorker.queue_table_data("contact_histories", organization_id, %{
               action: :insert,
               min_id: history.id - 1,
               max_id: history.id
             })

    assert_receive {:insert_body, "messages", %{"rows" => message_rows}}
    assert %{"json" => message_row} = Enum.find(message_rows, &(&1["json"]["id"] == message.id))
    assert message_row["channel"] == "web"

    assert_receive {:insert_body, "contact_histories", %{"rows" => history_rows}}
    assert %{"json" => history_row} = Enum.find(history_rows, &(&1["json"]["id"] == history.id))
    assert history_row["channel"] == "web"
  end

  test "queue_table_data/3 exports the channel of flows, flow contexts and message broadcasts",
       %{organization_id: organization_id} do
    flow_context = flow_context_fixture(%{channel: :web})

    {:ok, message_broadcast} =
      %MessageBroadcast{channel: :web}
      |> MessageBroadcast.changeset(%{
        group_id: group_fixture().id,
        message_id: message_fixture().id,
        started_at: DateTime.utc_now(),
        organization_id: organization_id
      })
      |> Repo.insert()

    revision =
      FlowRevision
      |> where([revision], revision.status == "published")
      |> first()
      |> Repo.one!()

    Flow
    |> where([flow], flow.id == ^revision.flow_id)
    |> Repo.update_all(set: [channel: :web])

    BigQuery.insert_bigquery_jobs(organization_id)
    test_pid = self()

    Tesla.Mock.mock(fn
      %Tesla.Env{method: :post, url: url} = env ->
        table = url |> String.split("/tables/") |> List.last() |> String.split("/") |> hd()
        send(test_pid, {:insert_body, table, Jason.decode!(env.body)})

        %Tesla.Env{
          status: 200,
          body:
            Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
              kind: "bigquery#tableDataInsertAllResponse",
              insertErrors: nil
            })
        }
    end)

    for {table, row} <- [
          {"flow_contexts", flow_context},
          {"message_broadcasts", message_broadcast},
          {"flows", revision}
        ] do
      assert :ok =
               BigQueryWorker.queue_table_data(table, organization_id, %{
                 action: :insert,
                 min_id: row.id - 1,
                 max_id: row.id
               })

      assert_receive {:insert_body, ^table, %{"rows" => rows}}
      exported_id = if table == "flows", do: revision.flow_id, else: row.id
      assert %{"json" => exported} = Enum.find(rows, &(&1["json"]["id"] == exported_id))
      assert exported["channel"] == "web"
    end
  end

  test "contact_identities is exported from ContactIdentity with its own schema" do
    assert BigQuery.get_table_struct("contact_identities") == ContactIdentity

    names = Enum.map(Schema.contact_identity_schema(), & &1.name)
    assert ["id", "contact_id", "phone", "channel", "identifier"] -- names == []
  end

  test "queue_table_data/3 exports contact identities with their channel and consent",
       %{organization_id: organization_id} do
    optin_time = DateTime.utc_now() |> DateTime.truncate(:second)

    identity =
      contact_identity_fixture(%{
        identifier: "ravi_web",
        optin_status: true,
        optin_time: optin_time,
        optin_method: "web"
      })

    BigQuery.insert_bigquery_jobs(organization_id)
    test_pid = self()

    Tesla.Mock.mock(fn
      %Tesla.Env{method: :post, url: url} = env ->
        table = url |> String.split("/tables/") |> List.last() |> String.split("/") |> hd()
        send(test_pid, {:insert_body, table, Jason.decode!(env.body)})

        %Tesla.Env{
          status: 200,
          body:
            Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
              kind: "bigquery#tableDataInsertAllResponse",
              insertErrors: nil
            })
        }
    end)

    assert :ok =
             BigQueryWorker.queue_table_data("contact_identities", organization_id, %{
               action: :insert,
               min_id: identity.id - 1,
               max_id: identity.id
             })

    assert_receive {:insert_body, "contact_identities", %{"rows" => rows}}
    assert %{"json" => exported} = Enum.find(rows, &(&1["json"]["id"] == identity.id))

    assert %{
             "contact_id" => contact_id,
             "channel" => "web",
             "identifier" => "ravi_web",
             "optin_status" => true,
             "optin_method" => "web"
           } = exported

    assert contact_id == identity.contact_id
    assert exported["optin_time"] != nil
  end

  test "queue_table_data/3 JSON-encodes list and map profile field values", %{
    organization_id: organization_id
  } do
    inserted_at = "2026-03-19T10:00:00Z"

    profile =
      profile_fixture(%{
        "fields" => %{
          "string_field" => %{
            "label" => "Name",
            "inserted_at" => inserted_at,
            "type" => "string",
            "value" => "John"
          },
          "map_field" => %{
            "label" => "Settings",
            "inserted_at" => inserted_at,
            "type" => "string",
            "value" => %{"email_notifications" => "allowed", "push_notifications" => false}
          },
          "list_field" => %{
            "label" => "",
            "inserted_at" => inserted_at,
            "type" => "string",
            "value" => ["a", "b", ""]
          }
        }
      })

    BigQuery.insert_bigquery_jobs(organization_id)
    test_pid = self()

    url =
      "https://bigquery.googleapis.com/bigquery/v2/projects/DEFAULTPROJECTID/datasets/917834811114/tables/profiles/insertAll"

    Tesla.Mock.mock(fn
      %Tesla.Env{method: :post, url: ^url} = env ->
        send(test_pid, {:profiles_insert_body, Jason.decode!(env.body)})

        %Tesla.Env{
          status: 200,
          body:
            Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
              kind: "bigquery#tableDataInsertAllResponse",
              insertErrors: nil
            })
        }
    end)

    assert :ok =
             BigQueryWorker.queue_table_data("profiles", organization_id, %{
               action: :insert,
               min_id: profile.id,
               max_id: profile.id
             })

    assert_receive {:profiles_insert_body, %{"rows" => [%{"json" => row}]}}

    values_by_label = Map.new(row["fields"], &{&1["label"], &1["value"]})

    assert values_by_label == %{
             "Name" => "John",
             "Settings" => ~s({"email_notifications":"allowed","push_notifications":false}),
             "" => ~s(["a","b",""])
           }

    assert %BigQueryJob{table_id: table_id} =
             Repo.get_by(BigQueryJob, organization_id: organization_id, table: "profiles")

    assert table_id == profile.id
  end

  test "queue_table_data/3 should process and skip simulator contacts, ensuring table_id should be updated for flow_results table" do
    with_mocks([
      {
        Goth.Token,
        [:passthrough],
        [
          fetch: fn _url ->
            {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
          end
        ]
      }
    ]) do
      url =
        "https://bigquery.googleapis.com/bigquery/v2/projects/DEFAULTPROJECTID/datasets/917834811114/tables/contacts/insertAll"

      Tesla.Mock.mock(fn
        %Tesla.Env{method: :post, url: ^url} ->
          %Tesla.Env{
            status: 200,
            body:
              Poison.encode!(%GoogleApi.BigQuery.V2.Model.TableDataInsertAllResponse{
                kind: "bigquery#tableDataInsertAllResponse",
                insertErrors: nil
              })
          }
      end)

      org_id = 1

      # check the table id before syncing the flow_results table
      job_before =
        BigQueryJob
        |> where([b], b.organization_id == ^org_id and b.table == "flow_results")
        |> Repo.one()

      initial_table_id = job_before.table_id

      # add the simulator contact's entry only in the flow results
      phone = "9876543210_1"
      {:ok, contact} = Repo.fetch_by(Contact, %{phone: phone})

      Repo.delete_all(
        from fr in FlowResult,
          where: fr.organization_id == ^org_id
      )

      1..100
      |> Enum.each(fn _ ->
        Repo.insert!(%FlowResult{
          results: %{language: %{input: Enum.random(0..10), category: "English"}},
          contact_id: contact.id,
          flow_id: 1,
          flow_uuid: Ecto.UUID.generate(),
          flow_version: 1,
          organization_id: org_id
        })
      end)

      job = %Oban.Job{
        args: %{
          "table" => "flow_results",
          "organization_id" => org_id,
          "action" => "insert"
        }
      }

      BigQueryWorker.perform(job)

      job_after =
        BigQueryJob
        |> where([b], b.organization_id == ^org_id and b.table == "flow_results")
        |> Repo.one()

      assert job_after.table_id != initial_table_id
    end
  end

  describe "validate_bigquery_credentials/1" do
    test "returns {:ok, :valid} when token fetch and all API steps succeed" do
      Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 200, body: "{}"} end)

      service_account = %{
        "project_id" => "test_project",
        "type" => "service_account",
        "client_email" => "test@test.iam.gserviceaccount.com",
        "private_key_id" => "key_id"
      }

      assert {:ok, :valid} = BigQuery.validate_bigquery_credentials(service_account)
    end

    test "returns error when token fetch fails" do
      service_account = %{"project_id" => "test_project"}

      with_mock Goth.Token, [:passthrough],
        fetch: fn _source -> {:error, %{reason: "invalid_grant"}} end do
        assert {:error, error} = BigQuery.validate_bigquery_credentials(service_account)
        assert error =~ "Error fetching token from service account"
      end
    end
  end

  describe "validate_bigquery_permissions/2" do
    setup do
      conn = Connection.new("0xFAKETOKEN_Q=")
      {:ok, conn: conn}
    end

    test "returns {:ok, :valid} when all validation steps succeed", %{conn: conn} do
      Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 200, body: "{}"} end)

      assert {:ok, :valid} = BigQuery.validate_bigquery_permissions(conn, "test_project")
    end

    test "returns error when create dataset is denied", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: method, url: url} ->
        if method == :post && String.contains?(url, "/datasets") do
          %Tesla.Env{
            status: 403,
            body:
              ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
          }
        else
          %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, error} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      assert error =~ "bigquery.datasets.create"
    end

    test "returns error when create table is denied", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: method, url: url} ->
        cond do
          method == :post && String.contains?(url, "/tables") ->
            %Tesla.Env{
              status: 403,
              body:
                ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
            }

          method == :delete ->
            %Tesla.Env{status: 200, body: "{}"}

          true ->
            %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, error} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      assert error =~ "bigquery.tables.create"
    end

    test "returns error when insert rows is denied", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: method, url: url} ->
        cond do
          method == :post && String.contains?(url, "/insertAll") ->
            %Tesla.Env{
              status: 403,
              body:
                ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
            }

          method == :delete ->
            %Tesla.Env{status: 200, body: "{}"}

          true ->
            %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, error} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      assert error =~ "bigquery.tables.updateData"
    end

    test "returns error when update table schema is denied", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: method, url: url} ->
        cond do
          method == :put && String.contains?(url, "/tables/") ->
            %Tesla.Env{
              status: 403,
              body:
                ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
            }

          method == :delete ->
            %Tesla.Env{status: 200, body: "{}"}

          true ->
            %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, error} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      assert error =~ "bigquery.tables.update"
    end

    test "returns error when delete table is denied", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: method, url: url} ->
        if method == :delete && String.contains?(url, "/tables/") do
          %Tesla.Env{
            status: 403,
            body:
              ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
          }
        else
          %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, error} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      assert error =~ "bigquery.tables.delete"
    end

    test "returns error when delete dataset is denied", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: method, url: url} ->
        if method == :delete && !String.contains?(url, "/tables/") do
          %Tesla.Env{
            status: 403,
            body:
              ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
          }
        else
          %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, error} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      assert error =~ "bigquery.datasets.delete"
    end

    test "cleans up temp dataset even when a step fails", %{conn: conn} do
      delete_calls = :counters.new(1, [])

      Tesla.Mock.mock(fn %{method: method, url: url} ->
        cond do
          method == :delete ->
            :counters.add(delete_calls, 1, 1)
            %Tesla.Env{status: 200, body: "{}"}

          method == :post && String.contains?(url, "/insertAll") ->
            %Tesla.Env{
              status: 403,
              body:
                ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
            }

          true ->
            %Tesla.Env{status: 200, body: "{}"}
        end
      end)

      assert {:error, _} = BigQuery.validate_bigquery_permissions(conn, "test_project")
      # cleanup_validation_dataset should have been called
      assert :counters.get(delete_calls, 1) >= 1
    end
  end

  describe "wa_groups BigQuery serialization" do
    test "wa_groups_phones_schema/0 includes all expected fields" do
      schema = Schema.wa_groups_phones_schema()
      field_names = Enum.map(schema, & &1.name)

      assert "id" in field_names
      assert "wa_group_id" in field_names
      assert "wa_managed_phone_id" in field_names
      assert "is_primary" in field_names
      assert "is_active" in field_names
      assert "inserted_at" in field_names
      assert "updated_at" in field_names
    end

    test "wa_message_schema/0 includes wa_phone_id field" do
      schema = Schema.wa_message_schema()
      field_names = Enum.map(schema, & &1.name)
      assert "wa_phone_id" in field_names
    end

    test "wa_groups_phones is registered in bigquery_tables" do
      tables = BigQuery.bigquery_tables(1)
      assert Map.has_key?(tables, "wa_groups_phones")
    end

    test "primary_wa_phone/1 returns phone from primary membership", %{
      organization_id: org_id
    } do
      phone = wa_managed_phone_fixture(%{organization_id: org_id})
      group = wa_group_fixture(%{organization_id: org_id, wa_managed_phone_id: phone.id})

      wa_group_phone_fixture(%{
        organization_id: org_id,
        wa_group_id: group.id,
        wa_managed_phone_id: phone.id,
        is_primary: true
      })

      group_with_preloads =
        Repo.preload(group, [:wa_managed_phone, wa_groups_phones: :wa_managed_phone])

      assert BigQueryWorker.primary_wa_phone(group_with_preloads) == phone.phone
    end

    test "primary_wa_phone/1 falls back to wa_managed_phone when no primary membership", %{
      organization_id: org_id
    } do
      phone = wa_managed_phone_fixture(%{organization_id: org_id})
      group = wa_group_fixture(%{organization_id: org_id, wa_managed_phone_id: phone.id})

      group_with_preloads =
        Repo.preload(group, [:wa_managed_phone, wa_groups_phones: :wa_managed_phone])

      assert BigQueryWorker.primary_wa_phone(group_with_preloads) == phone.phone
    end
  end

  describe "organizations BigQuery serialization" do
    test "organization_schema/0 includes the curated fields and excludes PII/secrets" do
      field_names = Schema.organization_schema() |> Enum.map(& &1.name)

      for expected <- ~w(id name shortcode status is_active is_approved is_suspended
                         suspended_until is_trial_org trial_expiration_date deleted_at
                         inserted_at updated_at) do
        assert expected in field_names
      end

      for excluded <- ~w(email team_emails signature_phrase setting fields last_communication_at) do
        refute excluded in field_names
      end
    end

    test "organizations is registered only for the SaaS org" do
      saas_tables = BigQuery.bigquery_tables(Saas.organization_id())
      assert Map.has_key?(saas_tables, "organizations")

      other_tables = BigQuery.bigquery_tables(Saas.organization_id() + 1)
      refute Map.has_key?(other_tables, "organizations")
    end

    test "organizations is synced on updates and never deduped" do
      # It must stay OUT of ignore_updates_for_table/0 so the update pass re-syncs changed
      # orgs, and OUT of the dedup list so those re-syncs accumulate as a change log
      # rather than collapsing to one row per org.
      refute "organizations" in BigQuery.ignore_updates_for_table()
    end

    test "fetch_data/3 for organizations returns every org, not just the current process organization_id",
         %{organization_id: organization_id} do
      other_organization = organization_fixture()

      Repo.put_process_state(organization_id)
      RepoReplica.put_process_state(organization_id)

      organization_ids =
        BigQueryWorker.fetch_data("organizations", organization_id, %{})
        |> Enum.map(& &1.id)

      assert organization_id in organization_ids
      assert other_organization.id in organization_ids
    end
  end
end
