defmodule GlificWeb.Flows.FlowEditorControllerTest do
  use GlificWeb.ConnCase

  alias Glific.{
    Fixtures,
    Flows,
    Flows.FlowLabel,
    GcsFixtures,
    Groups,
    PublicHttpStub,
    Seeds.SeedsDev,
    Settings,
    Templates,
    Templates.InteractiveTemplates,
    Users
  }

  alias GlificWeb.Flows.FlowEditorController

  @password "Secret12345!"
  @valid_language_attrs %{
    label: "English",
    label_locale: "English",
    locale: "en",
    is_active: true
  }

  @valid_attrs %{
    label: "some label",
    body: "some body",
    type: :text,
    is_active: true,
    is_reserved: true,
    status: "APPROVED"
  }

  setup do
    organization = SeedsDev.seed_organizations()
    SeedsDev.seed_interactives(organization)
    :ok
  end

  defp get_auth_token(conn, token) do
    conn
    |> Plug.Conn.put_req_header("authorization", token)
  end

  defp get_params do
    user = Fixtures.user_fixture()

    %{
      "user" => %{
        "phone" => user.phone,
        "name" => user.name,
        "password" => @password
      }
    }
  end

  defp get_token(valid_params, organization_id, conn) do
    params = put_in(valid_params, ["user", "organization_id"], organization_id)
    authed_conn = post(conn, Routes.api_v1_session_path(conn, :create, params))
    :timer.sleep(100)
    {:ok, access_token: authed_conn.private[:api_access_token]}
  end

  describe "flow_editor_routes" do
    setup %{conn: conn, organization_id: organization_id} do
      valid_params = get_params()
      get_token(valid_params, organization_id, conn)
    end

    test "globals", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/globals", %{})

      assert json_response(conn, 200) == %{"results" => []}
    end

    test "groups", %{conn: conn, access_token: token} do
      groups = Groups.list_groups(%{filter: %{organization_id: conn.assigns[:organization_id]}})

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/groups", %{})

      assert length(json_response(conn, 200)["results"]) == length(groups)
    end

    test "creating a group", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/groups", %{"name" => "testgroup"})

      assert json_response(conn, 200)["name"] == "testgroup"
    end

    test "creating a group with duplicate name", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/groups", %{"name" => "Optin contacts"})

      assert json_response(conn, 400) == %{
               "error" => %{
                 "message" => "Cannot create new collection with name Optin contacts",
                 "status" => 400
               }
             }
    end

    test "fields", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/fields", %{})

      assert [_ | _] = json_response(conn, 200)["results"]
    end

    test "fields with scope group", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/fields", %{"scope" => "wa_group"})

      assert Enum.empty?(json_response(conn, 200)["results"])
    end

    test "fields_post", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/fields", %{"label" => "Some Field name"})

      assert json_response(conn, 200) == %{
               "key" => "some_field_name",
               "name" => "Some Field name",
               "label" => "Some Field name",
               "value_type" => "text",
               "scope" => "contact"
             }
    end

    test "fields_post with scope group", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/fields", %{"label" => "Some Field name", "scope" => "wa_group"})

      assert json_response(conn, 200) == %{
               "key" => "some_field_name",
               "name" => "Some Field name",
               "label" => "Some Field name",
               "value_type" => "text",
               "scope" => "wa_group"
             }
    end

    test "creating a field with duplicate name in fields_post should return error", %{
      conn: conn,
      access_token: token
    } do
      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/fields", %{"label" => "Name"})

      assert json_response(conn, 400) == %{
               "error" => %{
                 "message" => "Cannot create new field with label Name",
                 "status" => 400
               }
             }
    end

    test "users", %{conn: conn, access_token: token} do
      users = Users.list_users(%{filter: %{organization_id: conn.assigns[:organization_id]}})

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/users", %{})

      assert length(json_response(conn, 200)["results"]) == length(users)
    end

    test "labels", %{conn: conn, access_token: token} do
      flows = FlowLabel.get_all_flowlabel(conn.assigns[:organization_id])

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/labels", %{})

      assert length(json_response(conn, 200)["results"]) == length(flows)
    end

    test "labels_post", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/labels", %{"name" => "Test Label"})

      results = json_response(conn, 200)
      assert results["name"] == "Test Label"
    end

    test "channels", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/channels", %{})

      data = json_response(conn, 200)
      assert [map] = data["results"]
      assert map["name"] == "WhatsApp"
    end

    test "classifiers", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/classifiers", %{})

      data = json_response(conn, 200)
      assert [map] = data["results"]
      assert map["name"] == "Dialogflow"
    end

    test "ticketers", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/ticketers", %{})

      assert json_response(conn, 200)["results"] == []
    end

    test "resthooks", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/resthooks", %{})

      assert json_response(conn, 200)["results"] == []
    end

    test "templates", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/templates", %{})

      templates = json_response(conn, 200)["results"]

      assert length(
               Templates.list_session_templates(%{
                 filter: %{organization_id: conn.assigns[:organization_id]}
               })
             ) ==
               length(templates)
    end

    test "interactives", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/interactive-templates", %{})

      interactives = json_response(conn, 200)["results"]

      assert length(
               InteractiveTemplates.list_interactives(%{
                 filter: %{organization_id: conn.assigns[:organization_id]}
               })
             ) ==
               length(interactives)
    end

    test "fetching single interactive template", %{conn: conn, access_token: token} do
      [interactive_template | _] =
        InteractiveTemplates.list_interactives(%{
          filter: %{organization_id: conn.assigns[:organization_id]}
        })

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/interactive-templates/#{interactive_template.id}", %{})

      db_interactive_template =
        InteractiveTemplates.get_interactive_template!(interactive_template.id)

      assert json_response(conn, 200)["interactive_content"] ==
               db_interactive_template.interactive_content
    end

    def language_fixture(attrs \\ %{}) do
      {:ok, language} =
        attrs
        |> Enum.into(@valid_language_attrs)
        |> Settings.language_upsert()

      language
    end

    test "languages", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/languages", %{})

      languages = json_response(conn, 200)["results"]

      organization =
        Glific.Partners.organization(conn.assigns[:organization_id])
        |> Glific.Repo.preload(:default_language)

      default_language = Enum.find(languages, fn lang -> lang["default"] == true end)

      assert organization.default_language.locale == default_language["iso"]

      assert length(organization.languages) ==
               length(languages)
    end

    test "environment", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/environment", %{})

      assert json_response(conn, 200) == %{}
    end

    test "recipients", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/recipients", %{})

      # we have already create quite a few users and contacts, so this will
      # have a gew recipients
      assert json_response(conn, 200)["results"] != []
    end

    test "completion with unified_stt_tts flag disabled excludes stt/tts webhooks",
         %{conn: conn, access_token: token} do
      organization_id = conn.assigns[:organization_id]

      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})

      webhook_names =
        json_response(conn, 200)["webhook"]
        |> Enum.map(& &1["name"])

      refute "speech_to_text" in webhook_names
      refute "text_to_speech" in webhook_names
    end

    test "completion with unified_stt_tts flag enabled includes stt/tts webhooks",
         %{conn: conn, access_token: token} do
      organization_id = conn.assigns[:organization_id]

      FunWithFlags.enable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})

      webhook_names =
        json_response(conn, 200)["webhook"]
        |> Enum.map(& &1["name"])

      assert "speech_to_text" in webhook_names
      assert "text_to_speech" in webhook_names

      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )
    end

    test "completion without unified_stt_tts flag set defaults to excluding stt/tts webhooks",
         %{conn: conn, access_token: token} do
      FunWithFlags.clear(:unified_stt_tts)

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})

      webhook_names =
        json_response(conn, 200)["webhook"]
        |> Enum.map(& &1["name"])

      refute "speech_to_text" in webhook_names
      refute "text_to_speech" in webhook_names
    end

    test "completion returns non-stt/tts webhooks regardless of flag state",
         %{conn: conn, access_token: token} do
      organization_id = conn.assigns[:organization_id]

      all_webhooks =
        File.read!(Path.join(:code.priv_dir(:glific), "data/flows/webhook.json"))
        |> Jason.decode!()

      non_stt_tts_names =
        all_webhooks
        |> Enum.map(& &1["name"])
        |> Enum.reject(&(&1 in ["speech_to_text", "text_to_speech"]))

      # Flag disabled
      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      resp_disabled =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})
        |> json_response(200)

      disabled_names = Enum.map(resp_disabled["webhook"], & &1["name"])
      assert Enum.all?(non_stt_tts_names, &(&1 in disabled_names))

      # Flag enabled
      FunWithFlags.enable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      resp_enabled =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})
        |> json_response(200)

      enabled_names = Enum.map(resp_enabled["webhook"], & &1["name"])
      assert Enum.all?(non_stt_tts_names, &(&1 in enabled_names))

      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )
    end

    test "completion webhook count matches expectation based on flag state",
         %{conn: conn, access_token: token} do
      organization_id = conn.assigns[:organization_id]

      all_webhook_count =
        File.read!(Path.join(:code.priv_dir(:glific), "data/flows/webhook.json"))
        |> Jason.decode!()
        |> length()

      # Flag enabled — full list
      FunWithFlags.enable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      resp_enabled =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})
        |> json_response(200)

      assert length(resp_enabled["webhook"]) == all_webhook_count

      # Flag disabled — minus 2
      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      resp_disabled =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})
        |> json_response(200)

      assert length(resp_disabled["webhook"]) == all_webhook_count - 2
    end

    test "completion context and functions keys unchanged regardless of flag",
         %{conn: conn, access_token: token} do
      organization_id = conn.assigns[:organization_id]

      completion =
        File.read!(Path.join(:code.priv_dir(:glific), "data/flows/completion.json"))
        |> Jason.decode!()

      functions =
        File.read!(Path.join(:code.priv_dir(:glific), "data/flows/functions.json"))
        |> Jason.decode!()

      # Flag disabled
      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      resp_disabled =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})
        |> json_response(200)

      assert resp_disabled["context"] == completion
      assert resp_disabled["functions"] == functions

      # Flag enabled
      FunWithFlags.enable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )

      resp_enabled =
        get_auth_token(conn, token)
        |> get("/flow-editor/completion", %{})
        |> json_response(200)

      assert resp_enabled["context"] == completion
      assert resp_enabled["functions"] == functions

      FunWithFlags.disable(:unified_stt_tts,
        for_actor: %{organization_id: organization_id}
      )
    end

    test "activity", %{conn: conn, access_token: token} do
      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/activity", %{})

      response = json_response(conn, 200)
      assert Map.has_key?(response, "nodes")
      assert Map.has_key?(response, "segments")
    end

    test "listing templates in Flow should return the list of approved templates",
         %{conn: conn, access_token: _token} = attrs do
      language = language_fixture()

      attrs =
        attrs
        |> Map.merge(@valid_attrs)
        |> Map.merge(%{language_id: language.id})

      Templates.create_session_template(attrs)

      {:ok, results} = FlowEditorController.templates(conn, %{}).resp_body |> Jason.decode()

      approved_templates =
        Templates.list_session_templates(%{
          filter: %{organization_id: conn.assigns[:organization_id], status: "APPROVED"}
        })

      assert length(results["results"]) == length(approved_templates)
    end

    test "get all the flows", %{conn: conn, access_token: token} do
      flows =
        Flows.list_flows(%{
          filter: %{organization_id: conn.assigns[:organization_id], is_template: false}
        })

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/flows", %{})

      results = json_response(conn, 200)["results"]
      assert length(flows) == length(results)
    end

    test "Flow with UUID should return the latest definition", %{conn: conn, access_token: token} do
      [flow | _tail] =
        Flows.list_flows(%{filter: %{organization_id: conn.assigns[:organization_id]}})

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/flows/#{flow.uuid}", %{})

      results = json_response(conn, 200)["results"]
      assert results == Flows.Flow.get_latest_definition(flow.id)
    end

    test "Get a list of all flow revisions", %{conn: conn, access_token: token} do
      [flow | _tail] =
        Flows.list_flows(%{filter: %{organization_id: conn.assigns[:organization_id]}})

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/revisions/#{flow.uuid}", %{})

      results = json_response(conn, 200)["results"]
      assert length(Flows.get_flow_revision_list(flow.uuid)[:results]) == length(results)
    end

    test "Get a specific revision for a flow", %{conn: conn, access_token: token} do
      [flow | _tail] =
        Flows.list_flows(%{filter: %{organization_id: conn.assigns[:organization_id]}})

      [revision | _tail] = Flows.get_flow_revision_list(flow.uuid)[:results]

      conn =
        get_auth_token(conn, token)
        |> get("/flow-editor/revisions/#{flow.uuid}/#{revision.id}", %{})

      results = json_response(conn, 200)["definition"]
      assert Flows.get_flow_revision(flow.uuid, revision.id)[:definition] == results
    end

    test "validate-media returns a signed preview URL for the organization's bucket media",
         %{conn: conn, access_token: token, organization_id: organization_id} do
      {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()
      bucket = "org-#{organization_id}-media"

      GcsFixtures.create_gcs_credential(
        organization_id,
        bucket,
        "media@example.iam.gserviceaccount.com",
        private_key_pem
      )

      raw_url =
        "https://storage.googleapis.com/#{bucket}/uploads/preview-#{System.unique_integer([:positive])}.png"

      PublicHttpStub.respond(200, "png-bytes", [{"content-type", "image/png"}])

      FunWithFlags.enable(:gcs_signed_urls_enabled,
        for_actor: %{organization_id: organization_id}
      )

      response =
        get_auth_token(conn, token)
        |> get("/flow-editor/validate-media", %{"url" => raw_url, "type" => "image"})
        |> json_response(200)

      FunWithFlags.disable(:gcs_signed_urls_enabled,
        for_actor: %{organization_id: organization_id}
      )

      assert response["is_valid"] == true
      assert String.starts_with?(response["preview_url"], raw_url <> "?")
      assert response["preview_url"] =~ "X-Goog-Expires=86400"
    end

    test "validate-media returns no preview URL to a user below staff", %{
      organization_id: organization_id
    } do
      {private_key_pem, _public_key} = GcsFixtures.generate_rsa_keypair()
      bucket = "org-#{organization_id}-media"

      GcsFixtures.create_gcs_credential(
        organization_id,
        bucket,
        "media@example.iam.gserviceaccount.com",
        private_key_pem
      )

      raw_url =
        "https://storage.googleapis.com/#{bucket}/uploads/preview-#{System.unique_integer([:positive])}.png"

      PublicHttpStub.respond(200, "png-bytes", [{"content-type", "image/png"}])

      FunWithFlags.enable(:gcs_signed_urls_enabled,
        for_actor: %{organization_id: organization_id}
      )

      response =
        build_conn()
        |> assign(:organization_id, organization_id)
        |> assign(:current_user, %{roles: [:none]})
        |> FlowEditorController.validate_media(%{
          "url" => raw_url,
          "type" => "image"
        })
        |> json_response(200)

      FunWithFlags.disable(:gcs_signed_urls_enabled,
        for_actor: %{organization_id: organization_id}
      )

      assert response["is_valid"] == true
      refute Map.has_key?(response, "preview_url")
    end

    test "validate-media returns no preview URL for invalid media", %{
      conn: conn,
      access_token: token
    } do
      PublicHttpStub.respond(404)

      response =
        get_auth_token(conn, token)
        |> get("/flow-editor/validate-media", %{
          "url" => "https://example.com/missing.png",
          "type" => "image"
        })
        |> json_response(200)

      assert response["is_valid"] == false
      refute Map.has_key?(response, "preview_url")
    end

    test "Save a revision for a flow", %{conn: conn, access_token: token} do
      [flow | _tail] =
        Flows.list_flows(%{filter: %{organization_id: conn.assigns[:organization_id]}})

      flow = Glific.Repo.preload(flow, :revisions)
      [revision | _tail] = flow.revisions

      conn =
        get_auth_token(conn, token)
        |> post("/flow-editor/revisions", revision.definition)

      revision_id = json_response(conn, 200)["revision"]

      assert Glific.Repo.get!(Flows.FlowRevision, revision_id) != nil
    end
  end

  describe "role checks" do
    setup %{conn: conn, organization_id: organization_id} do
      tokens =
        Map.new(["none", "staff", "manager"], fn role ->
          user = Fixtures.user_fixture(%{roles: [role]})

          params = %{
            "user" => %{"phone" => user.phone, "name" => user.name, "password" => @password}
          }

          {:ok, access_token: token} = get_token(params, organization_id, conn)
          {role, token}
        end)

      [flow | _] = Flows.list_flows(%{filter: %{organization_id: organization_id}})
      [revision | _] = Glific.Repo.preload(flow, :revisions).revisions

      %{tokens: tokens, flow: flow, revision: revision}
    end

    test "only a manager can save a flow revision", %{
      conn: conn,
      tokens: tokens,
      revision: revision
    } do
      for role <- ["none", "staff"] do
        response =
          get_auth_token(conn, tokens[role])
          |> post("/flow-editor/revisions", revision.definition)

        assert json_response(response, 403) == %{
                 "error" => %{"code" => 403, "message" => "Unauthorized"}
               }
      end

      response =
        get_auth_token(conn, tokens["manager"])
        |> post("/flow-editor/revisions", revision.definition)

      assert is_integer(json_response(response, 200)["revision"])
    end

    test "editor endpoints are refused below manager", %{conn: conn, tokens: tokens, flow: flow} do
      requests = [
        {:get, "/flow-editor/flows/#{flow.uuid}", %{}},
        {:get, "/flow-editor/revisions/#{flow.uuid}", %{}},
        {:get, "/flow-editor/groups", %{}},
        {:post, "/flow-editor/groups", %{"name" => "role check group"}},
        {:post, "/flow-editor/labels", %{"name" => "role check label"}},
        {:post, "/flow-editor/fields", %{"label" => "role check field"}},
        {:get, "/flow-editor/templates", %{}},
        {:get, "/flow-editor/users", %{}}
      ]

      for role <- ["none", "staff"], {method, path, params} <- requests do
        response = get_auth_token(conn, tokens[role]) |> dispatch(@endpoint, method, path, params)
        assert response.status == 403, "#{role} #{method} #{path} returned #{response.status}"
      end

      for {:get, path, params} <- requests do
        response = get_auth_token(conn, tokens["manager"]) |> get(path, params)
        assert response.status == 200, "manager GET #{path} returned #{response.status}"
      end
    end

    test "staff keep the endpoints chat screens use", %{conn: conn, tokens: tokens} do
      for path <- ["/flow-editor/fields", "/flow-editor/completion"] do
        assert get_auth_token(conn, tokens["staff"]) |> get(path) |> json_response(200)
        assert get_auth_token(conn, tokens["none"]) |> get(path) |> json_response(403)
      end
    end
  end
end
