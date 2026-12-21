defmodule GlificWeb.Schema.FlowTest do
  alias Glific.Flows.FlowContext
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  alias Glific.{
    Contacts,
    Fixtures,
    Flows,
    Flows.Action,
    Flows.Broadcast,
    Flows.Flow,
    Flows.FlowRevision,
    Flows.MessageBroadcast,
    Flows.Node,
    Groups,
    Groups.GroupContacts,
    Groups.WAGroup,
    Groups.WaGroupsCollections,
    Partners,
    Partners.Credential,
    Repo,
    Seeds.SeedsDev,
    State,
    Templates.InteractiveTemplates
  }

  import Ecto.Query

  setup do
    SeedsDev.seed_test_flows()
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_contacts()
    SeedsDev.seed_wa_managed_phones()
    SeedsDev.seed_wa_groups()

    :ok
  end

  load_gql(:list, GlificWeb.Schema, "assets/gql/flows/list.gql")
  load_gql(:by_id, GlificWeb.Schema, "assets/gql/flows/by_id.gql")
  load_gql(:create, GlificWeb.Schema, "assets/gql/flows/create.gql")
  load_gql(:update, GlificWeb.Schema, "assets/gql/flows/update.gql")
  load_gql(:export_flow, GlificWeb.Schema, "assets/gql/flows/export_flow.gql")
  load_gql(:import_flow, GlificWeb.Schema, "assets/gql/flows/import_flow.gql")
  load_gql(:delete, GlificWeb.Schema, "assets/gql/flows/delete.gql")
  load_gql(:publish, GlificWeb.Schema, "assets/gql/flows/publish.gql")
  load_gql(:contact_flow, GlificWeb.Schema, "assets/gql/flows/contact_flow.gql")
  load_gql(:contact_resume, GlificWeb.Schema, "assets/gql/flows/contact_resume.gql")
  load_gql(:group_flow, GlificWeb.Schema, "assets/gql/flows/group_flow.gql")
  load_gql(:copy, GlificWeb.Schema, "assets/gql/flows/copy.gql")
  load_gql(:channel_warnings, GlificWeb.Schema, "assets/gql/flows/channel_warnings.gql")
  load_gql(:flow_get, GlificWeb.Schema, "assets/gql/flows/flow_get.gql")
  load_gql(:flow_rel, GlificWeb.Schema, "assets/gql/flows/flow_release.gql")
  load_gql(:broadcast_stats, GlificWeb.Schema, "assets/gql/flows/broadcast_stats.gql")

  load_gql(
    :terminate_contact_flows,
    GlificWeb.Schema,
    "assets/gql/flows/terminate_contact_flows.gql"
  )

  load_gql(
    :reset_flow_count,
    GlificWeb.Schema,
    "assets/gql/flows/reset_flow_count.gql"
  )

  load_gql(:wa_group_flow, GlificWeb.Schema, "assets/gql/flows/wa_group_flow.gql")

  load_gql(
    :wa_group_collection_flow,
    GlificWeb.Schema,
    "assets/gql/flows/wa_group_collection_flow.gql"
  )

  test "flows field returns list of flows", %{manager: user} do
    result = auth_query_gql_by(:list, user)
    assert {:ok, query_data} = result

    flows = get_in(query_data, [:data, "flows"])
    assert [_ | _] = flows

    res =
      flows |> get_in([Access.all(), "name"]) |> Enum.find(fn name -> name == "Help Workflow" end)

    assert res == "Help Workflow"

    [flow | _] = flows
    assert get_in(flow, ["id"]) > 0
  end

  test "flows field returns list of filtered flows", %{manager: user} do
    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"keyword" => "help"}})
    assert {:ok, query_data} = result

    flows = get_in(query_data, [:data, "flows"])
    assert length(flows) == 1

    name = "Test Workflow"
    {:ok, flow} = Repo.fetch_by(Flow, %{name: name, organization_id: user.organization_id})

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"uuid" => flow.uuid}})
    assert {:ok, query_data} = result

    flow_uuid = get_in(query_data, [:data, "flows", Access.at(0), "uuid"])
    assert flow_uuid == flow.uuid

    # testing flow filter with is_active
    result =
      auth_query_gql_by(:list, user, variables: %{"filter" => %{"is_active" => flow.is_active}})

    assert {:ok, query_data} = result
    flow_name = get_in(query_data, [:data, "flows", Access.at(0), "name"])
    assert flow_name == "Help Workflow"

    result =
      auth_query_gql_by(:list, user,
        variables: %{"filter" => %{"is_background" => flow.is_background}}
      )

    assert {:ok, query_data} = result
    flow_name = get_in(query_data, [:data, "flows", Access.at(0), "name"])
    assert flow_name == "Help Workflow"
  end

  test "flows field returns list of flows filtered by status", %{manager: user} do
    # Create a new flow
    auth_query_gql_by(:create, user,
      variables: %{
        "input" => %{"name" => "New Flow", "keywords" => "new", "description" => "desc"}
      }
    )

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"status" => "draft"}})
    assert {:ok, query_data} = result
    flows = get_in(query_data, [:data, "flows"])
    assert length(flows) == 1
  end

  test "flows field returns list of flows filtered by template, active and name_or_keyword_or_tags",
       %{manager: user} do
    result =
      auth_query_gql_by(:list, user,
        variables: %{
          "filter" => %{
            "is_active" => true,
            "is_template" => true,
            "name_or_keyword_or_tags" => "direct"
          }
        }
      )

    assert {:ok, query_data} = result
    flows = get_in(query_data, [:data, "flows"])
    assert length(flows) == 1

    # Marking flow as inactive
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Direct with GPT", organization_id: user.organization_id})

    auth_query_gql_by(:update, user,
      variables: %{
        "id" => flow.id,
        "input" => %{"is_active" => false}
      }
    )

    # Fetching active template flow again and it should nothing as flow is inactive now
    result =
      auth_query_gql_by(:list, user,
        variables: %{
          "filter" => %{
            "is_active" => true,
            "is_template" => true,
            "name_or_keyword_or_tags" => "direct"
          }
        }
      )

    assert {:ok, query_data} = result
    flows = get_in(query_data, [:data, "flows"])
    assert Enum.empty?(flows) == true
  end

  test "is_template should be true for template flows", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Clear_Variables flow", organization_id: user.organization_id})

    assert flow.is_template == true

    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Direct with GPT", organization_id: user.organization_id})

    assert flow.is_template == true
  end

  test "flows field returns list of flows filtered by isPinned flag", %{manager: user} do
    # Create a new flow
    old_results = auth_query_gql_by(:list, user, variables: %{"filter" => %{"isPinned" => true}})
    assert {:ok, query_data} = old_results
    flows = get_in(query_data, [:data, "flows"])
    old_count = length(flows)

    auth_query_gql_by(:create, user,
      variables: %{
        "input" => %{
          "name" => "New Flow",
          "keywords" => "new",
          "description" => "desc",
          "isPinned" => true
        }
      }
    )

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"isPinned" => true}})
    assert {:ok, query_data} = result
    flows = get_in(query_data, [:data, "flows"])
    ## it depends on the test sequence how many flows have pinned.
    assert length(flows) == old_count + 1
  end

  test "flow field id returns one flow or nil", %{manager: user} do
    name = "Test Workflow"
    {:ok, flow} = Repo.fetch_by(Flow, %{name: name, organization_id: user.organization_id})

    result = auth_query_gql_by(:by_id, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result

    flow = get_in(query_data, [:data, "flow", "flow", "name"])
    assert flow == name

    result = auth_query_gql_by(:by_id, user, variables: %{"id" => 123_456})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "flow", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "definition field returns one flow definition or nil", %{manager: user} do
    [flow | _] = Flows.list_flows(%{filter: %{name: "activity"}})

    name = flow.name
    flow_id = flow.id

    {:ok, flow} =
      Repo.fetch_by(FlowRevision, %{flow_id: flow_id, organization_id: user.organization_id})

    result = auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.flow_id})
    assert {:ok, query_data} = result

    data =
      get_in(query_data, [:data, "exportFlow", "export_data"])
      |> Jason.decode!()

    assert [_ | _] = data["flows"]

    assert Enum.any?(data["flows"], fn flow -> flow["definition"]["name"] == name end)
  end

  test "export flow and the import flow with template when published returns no error",
       %{manager: user} = _attrs do
    [flow | _] = Flows.list_flows(%{filter: %{name: "Import Workflow"}})

    flow_id = flow.id

    Repo.fetch_by(FlowRevision, %{flow_id: flow_id, organization_id: user.organization_id})

    result = auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result

    data =
      get_in(query_data, [:data, "exportFlow", "export_data"])
      |> Jason.decode!()

    # Deleting only import flows as importing same flow
    Flows.list_flows(%{id: flow.id})
    |> Enum.each(fn flow -> Flows.delete_flow(flow) end)

    assert [_ | _] = data["flows"]
    import_flow = data |> Jason.encode!()
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result
    import_status = get_in(query_data, [:data, "importFlow", "status", Access.at(0)])
    assert import_status["flowName"] == "Import Workflow"
    assert import_status["status"] == "Successfully imported"

    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Import Workflow", organization_id: user.organization_id})

    result = auth_query_gql_by(:publish, user, variables: %{"uuid" => flow.uuid})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "publishFlow", "errors"]) == nil
    assert get_in(query_data, [:data, "publishFlow", "success"]) == true
  end

  test "export flow and the import flow", %{manager: user} do
    [flow | _] = Flows.list_flows(%{filter: %{name: "New Contact Workflow"}})

    result = auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result

    data =
      get_in(query_data, [:data, "exportFlow", "export_data"])
      |> Jason.decode!()

    assert [_ | _] = data["flows"]

    # Deleting all existing flows as importing New Contact Flow creates sub flows as well
    Flows.list_flows(%{id: flow.id})
    |> Enum.each(fn flow -> Flows.delete_flow(flow) end)

    # Deleting all existing collections as importing New Contact Flow creates collections
    Groups.list_groups(%{})
    |> Enum.each(fn group -> Groups.delete_group(group) end)

    # Deleting all existing interactive templates as importing New Contact Flow creates interactive templates
    InteractiveTemplates.list_interactives(%{})
    |> Enum.each(fn interactive_template ->
      InteractiveTemplates.delete_interactive_template(interactive_template)
    end)

    import_flow = data |> Jason.encode!()
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result
    import_status = get_in(query_data, [:data, "importFlow", "status", Access.at(0)])
    assert import_status["flowName"] == "New Contact Workflow"
    assert import_status["status"] == "Successfully imported"
    [group | _] = Groups.list_groups(%{filter: %{label: "Optin contacts"}})
    assert group.label == "Optin contacts"

    [interactive_template | _] =
      InteractiveTemplates.list_interactives(%{filter: %{label: "Optin template"}})

    assert interactive_template.label == "Optin template"
  end

  test "import flow returns an error when import the same flow ",
       %{manager: user} = _attrs do
    [flow | _] = Flows.list_flows(%{filter: %{name: "Import Workflow"}})

    flow_id = flow.id

    Repo.fetch_by(FlowRevision, %{flow_id: flow_id, organization_id: user.organization_id})

    result = auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result

    data =
      get_in(query_data, [:data, "exportFlow", "export_data"])
      |> Jason.decode!()

    assert [_ | _] = data["flows"]
    import_flow = data |> Jason.encode!()
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result
    import_status = get_in(query_data, [:data, "importFlow", "status", Access.at(0)])
    assert import_status["flowName"] == "Import Workflow"

    assert import_status["status"] ==
             "The keyword `importtest` was already used in the `Import Workflow` Flow."
  end

  test "create a flow and test possible scenarios and errors", %{manager: user} do
    name = "Flow Test Name"
    keywords = ["test_keyword", "test_keyword_2"]
    description = "test description"

    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{"name" => name, "keywords" => keywords, "description" => description}
        }
      )

    assert {:ok, query_data} = result

    flow_name = get_in(query_data, [:data, "createFlow", "flow", "name"])
    assert flow_name == name

    # create message without required attributes
    result = auth_query_gql_by(:create, user, variables: %{"input" => %{}})

    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "createFlow", "errors", Access.at(0), "message"]) =~
             "can't be blank"

    # create flow with existing keyword
    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "name" => "name_2",
            "keywords" => ["test_keyword"],
            "description" => "desc_2"
          }
        }
      )

    assert {:ok, query_data} = result

    assert "keywords" = get_in(query_data, [:data, "createFlow", "errors", Access.at(0), "key"])

    assert get_in(query_data, [:data, "createFlow", "errors", Access.at(0), "message"]) =~
             "The keyword `testkeyword` was already used in the `Flow Test Name` Flow."
  end

  test "flows field returns list of flows filtered by channel", %{manager: user} do
    auth_query_gql_by(:create, user,
      variables: %{
        "input" => %{
          "name" => "Web Only Flow",
          "keywords" => ["web_only"],
          "description" => "desc",
          "channel" => "WEB"
        }
      }
    )

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"channel" => "WEB"}})
    assert {:ok, query_data} = result
    flows = get_in(query_data, [:data, "flows"])
    assert length(flows) == 1
    assert get_in(flows, [Access.at(0), "name"]) == "Web Only Flow"

    result = auth_query_gql_by(:list, user, variables: %{"filter" => %{"channel" => "WHATSAPP"}})
    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "flows"])
           |> Enum.all?(fn flow -> flow["channel"] == "WHATSAPP" end)
  end

  test "create a flow with the channel it runs on", %{manager: user} do
    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "name" => "Web Flow",
            "keywords" => ["web_flow"],
            "description" => "desc",
            "channel" => "WEB"
          }
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "createFlow", "flow", "channel"]) == "WEB"

    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "name" => "Unstated Channel Flow",
            "keywords" => ["unstated"],
            "description" => "desc"
          }
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "createFlow", "flow", "channel"]) == "WHATSAPP"
  end

  test "create a flow with is_template field", %{manager: user} do
    name = "Flow Test Name"
    keywords = ["test_keyword"]
    description = "test description"
    is_template = true

    result =
      auth_query_gql_by(:create, user,
        variables: %{
          "input" => %{
            "name" => name,
            "keywords" => keywords,
            "description" => description,
            "is_template" => is_template
          }
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "createFlow", "flow", "isTemplate"]) == is_template
  end

  test "update a flow and test possible scenarios and errors", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    name = "Flow Test Name"
    keywords = ["test_keyword"]
    description = "test description"

    result =
      auth_query_gql_by(:update, user,
        variables: %{
          "id" => flow.id,
          "input" => %{"name" => name, "keywords" => keywords, "description" => description}
        }
      )

    assert {:ok, query_data} = result

    new_name = get_in(query_data, [:data, "updateFlow", "flow", "name"])
    assert new_name == name
  end

  test "delete a flow", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    result = auth_query_gql_by(:delete, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "deleteFlow", "errors"]) == nil

    result = auth_query_gql_by(:delete, user, variables: %{"id" => 123_456_789})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "deleteFlow", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "Publish a valid flow, and report an unknown uuid as a non-blocking error", %{
    manager: user
  } do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: user.organization_id})

    result = auth_query_gql_by(:publish, user, variables: %{"uuid" => flow.uuid})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "publishFlow", "errors"]) == nil
    assert get_in(query_data, [:data, "publishFlow", "success"]) == true

    result = auth_query_gql_by(:publish, user, variables: %{"uuid" => Ecto.UUID.generate()})
    assert {:ok, query_data} = result

    error = get_in(query_data, [:data, "publishFlow", "errors", Access.at(0)])
    assert error["message"] == "Resource not found"
    assert error["blocking"] == false
  end

  test "Publish a flow which has warnings", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    result = auth_query_gql_by(:publish, user, variables: %{"uuid" => flow.uuid})
    assert {:ok, query_data} = result
    errors = get_in(query_data, [:data, "publishFlow", "errors"])
    assert is_list(errors)
    assert get_in(query_data, [:data, "publishFlow", "success"]) == false

    assert Enum.all?(errors, fn error -> error["blocking"] == false end)
  end

  test "Publish a flow with a dangling node returns the dangling node uuid as the key", %{
    manager: user
  } do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: user.organization_id})

    {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})

    dangling_node = %{
      "uuid" => "0808cc85-a9dd-424c-bd5e-040fbbcc6d42",
      "actions" => [],
      "exits" => [%{"uuid" => Ecto.UUID.generate(), "destination_uuid" => nil}]
    }

    definition = Map.update!(revision.definition, "nodes", &(&1 ++ [dangling_node]))

    {:ok, _revision} =
      revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

    result = auth_query_gql_by(:publish, user, variables: %{"uuid" => flow.uuid})
    assert {:ok, query_data} = result
    assert query_data[:errors] == nil

    error =
      query_data
      |> get_in([:data, "publishFlow", "errors"])
      |> Enum.find(&(&1["message"] == "Your flow has dangling nodes"))

    assert error["key"] == "0808cc85-a9dd-424c-bd5e-040fbbcc6d42"
    assert error["category"] == "Warning"
    assert error["blocking"] == false
  end

  test "Start flow for a contact", %{manager: user} = attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    [contact | _tail] = Contacts.list_contacts(%{filter: attrs})

    result =
      auth_query_gql_by(:contact_flow, user,
        variables: %{"flowId" => flow.id, "contactId" => contact.id}
      )

    assert {:ok, query_data} = result

    # flows don't care about the contact state, we allow each flow node to check
    # and figure out if the operation is permitted
    assert get_in(query_data, [:data, "startContactFlow", "success"]) == true

    # will add test for success with integration tests
  end

  test "Start flow for a contact on the web channel", %{manager: user} = attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    [contact | _tail] = Contacts.list_contacts(%{filter: attrs})

    result =
      auth_query_gql_by(:contact_flow, user,
        variables: %{"flowId" => flow.id, "contactId" => contact.id, "channel" => "WEB"}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "startContactFlow", "success"]) == true

    # the context the flow runs in — and therefore where its replies route — is the web channel
    assert {:ok, flow_context} =
             Repo.fetch_by(FlowContext, %{flow_id: flow.id, contact_id: contact.id})

    assert flow_context.channel == :web
  end

  # An explicit `channel: null` is a present-but-nil arg; the resolver coalesces it to whatsapp
  # rather than letting nil through (which would complete the contact's flows on every channel).
  test "Start flow for a contact coalesces an explicit null channel to whatsapp",
       %{manager: user} = attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    [contact | _tail] = Contacts.list_contacts(%{filter: attrs})

    result =
      auth_query_gql_by(:contact_flow, user,
        variables: %{"flowId" => flow.id, "contactId" => contact.id, "channel" => nil}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "startContactFlow", "success"]) == true

    assert {:ok, flow_context} =
             Repo.fetch_by(FlowContext, %{flow_id: flow.id, contact_id: contact.id})

    assert flow_context.channel == :whatsapp
  end

  test "Resume flow for a contact", %{manager: user} = attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    [contact | _tail] = Contacts.list_contacts(%{filter: attrs})

    data = %{one: "1", two: "2"} |> Jason.encode!()

    result =
      auth_query_gql_by(:contact_resume, user,
        variables: %{"flowId" => flow.id, "contactId" => contact.id, "result" => data}
      )

    assert {:ok, query_data} = result

    # this flow is not waiting, so it should return error
    # we'll expand test case for a flow waiting soon
    assert get_in(query_data, [:data, "resumeContactFlow", "success"]) == true
    assert !is_nil(get_in(query_data, [:data, "resumeContactFlow", "errors"]))

    # will add test for success with integration tests
    # need to start the flow, setup the context, toggle the DB field
    # and then resume the flow
  end

  test "Terminate all flows for a contact", %{manager: user} = attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    [contact | _tail] = Contacts.list_contacts(%{filter: attrs})

    result =
      auth_query_gql_by(:terminate_contact_flows, user,
        variables: %{"flowId" => flow.id, "contactId" => contact.id}
      )

    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "terminateContactFlows", "success"]) == true
  end

  test "terminating a contact's flows on one channel leaves the other channel's running",
       %{manager: user} = attrs do
    contact = Fixtures.contact_fixture()

    [whatsapp, web] =
      Enum.map([:whatsapp, :web], fn channel ->
        {:ok, context} =
          FlowContext.create_flow_context(%{
            contact_id: contact.id,
            flow_id: 1,
            flow_uuid: Ecto.UUID.generate(),
            uuid_map: %{},
            channel: channel,
            organization_id: attrs.organization_id
          })

        context
      end)

    result =
      auth_query_gql_by(:terminate_contact_flows, user,
        variables: %{"contactId" => contact.id, "channel" => "WEB"}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "terminateContactFlows", "success"]) == true

    assert Repo.get!(FlowContext, web.id).completed_at != nil
    assert is_nil(Repo.get!(FlowContext, whatsapp.id).completed_at)
  end

  test "terminating a contact's flows without a channel leaves the web flows running",
       %{manager: user} = attrs do
    contact = Fixtures.contact_fixture()

    [whatsapp, web] =
      Enum.map([:whatsapp, :web], fn channel ->
        {:ok, context} =
          FlowContext.create_flow_context(%{
            contact_id: contact.id,
            flow_id: 1,
            flow_uuid: Ecto.UUID.generate(),
            uuid_map: %{},
            channel: channel,
            organization_id: attrs.organization_id
          })

        context
      end)

    result =
      auth_query_gql_by(:terminate_contact_flows, user, variables: %{"contactId" => contact.id})

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "terminateContactFlows", "success"]) == true

    assert Repo.get!(FlowContext, whatsapp.id).completed_at != nil
    assert is_nil(Repo.get!(FlowContext, web.id).completed_at)
  end

  test "Reset all the counts for a flows", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    result = auth_query_gql_by(:reset_flow_count, user, variables: %{"flowId" => flow.id})

    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "resetFlowCount", "success"]) == true
  end

  test "Start flow for contacts of a group", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    group = Fixtures.group_fixture()
    # when there are contacts in the group
    contact =
      Fixtures.contact_fixture(%{organization_id: user.organization_id})

    GroupContacts.update_group_members(%{
      group_id: group.id,
      add_contact_ids: [contact.id],
      delete_contact_ids: [],
      organization_id: user.organization_id
    })

    result =
      auth_query_gql_by(:group_flow, user,
        variables: %{"flowId" => flow.id, "groupId" => group.id}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "startGroupFlow", "success"]) == true
  end

  test "Start flow for contacts of group when the collection is empty", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    group = Fixtures.group_fixture()

    # where there are no contacts in the flow
    result =
      auth_query_gql_by(:group_flow, user,
        variables: %{"flowId" => flow.id, "groupId" => group.id}
      )

    assert {:ok, query_data} = result
    # Even if the contact_ids is empty, it doesn't have to return error
    assert get_in(query_data, [:data, "startGroupFlow", "success"]) == true
  end

  test "copy a flow and test possible scenarios and errors", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    name = "Flow Test Name"
    keywords = ["test_keyword"]
    description = "test description"

    result =
      auth_query_gql_by(:copy, user,
        variables: %{
          "id" => flow.id,
          "input" => %{"name" => name, "keywords" => keywords, "description" => description}
        }
      )

    assert {:ok, query_data} = result

    assert name == get_in(query_data, [:data, "copyFlow", "flow", "name"])
    assert get_in(query_data, [:data, "copyFlow", "warnings"]) == nil
  end

  test "copying a whatsapp flow onto web warns about the nodes web cannot run",
       %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    template_node_uuid = "9e93d5eb-c808-408e-8e16-80ad7f31af33"

    result =
      auth_query_gql_by(:copy, user,
        variables: %{
          "id" => flow.id,
          "input" => %{"name" => "Test Workflow (web)", "keywords" => [], "channel" => "WEB"}
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "copyFlow", "flow", "name"]) == "Test Workflow (web)"

    warnings = get_in(query_data, [:data, "copyFlow", "warnings"])

    assert Enum.all?(warnings, fn warning -> warning["blocking"] == false end)

    assert Enum.any?(warnings, fn warning ->
             warning["nodeUuid"] == template_node_uuid and
               warning["message"] == "Sending a WhatsApp template (HSM)"
           end)
  end

  test "flowChannelWarnings lists the nodes web cannot run without copying the flow",
       %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: user.organization_id})

    flow_count = Repo.aggregate(Flow, :count)

    result =
      auth_query_gql_by(:channel_warnings, user,
        variables: %{"id" => flow.id, "channel" => "WEB"}
      )

    assert {:ok, query_data} = result
    warnings = get_in(query_data, [:data, "flowChannelWarnings", "warnings"])

    assert Enum.any?(warnings, fn warning ->
             warning["nodeUuid"] == "9e93d5eb-c808-408e-8e16-80ad7f31af33" and
               warning["message"] == "Sending a WhatsApp template (HSM)" and
               warning["blocking"] == false
           end)

    assert Repo.aggregate(Flow, :count) == flow_count
    assert Repo.get!(Flow, flow.id).channel == :whatsapp

    result =
      auth_query_gql_by(:channel_warnings, user,
        variables: %{"id" => flow.id, "channel" => "WHATSAPP"}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "flowChannelWarnings", "warnings"]) == []
  end

  test "copyFlow of a flow that is not in the caller's org returns an error, not a crash",
       %{manager: user} do
    other_org_flow = Fixtures.flow_fixture(%{organization_id: Fixtures.organization_fixture().id})

    result =
      auth_query_gql_by(:copy, user,
        variables: %{
          "id" => other_org_flow.id,
          "input" => %{"name" => "Stolen copy", "keywords" => []}
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "copyFlow", "flow"]) == nil

    assert [%{"message" => "Resource not found"}] =
             get_in(query_data, [:data, "copyFlow", "errors"])

    refute Repo.get_by(Flow, %{name: "Stolen copy"})
  end

  test "flowChannelWarnings is refused to staff and for another org's flow",
       %{manager: manager, staff: staff} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Test Workflow", organization_id: manager.organization_id})

    result =
      auth_query_gql_by(:channel_warnings, staff,
        variables: %{"id" => flow.id, "channel" => "WEB"}
      )

    assert {:ok, query_data} = result
    assert hd(query_data.errors).message == "Unauthorized"

    other_org_flow = Fixtures.flow_fixture(%{organization_id: Fixtures.organization_fixture().id})

    result =
      auth_query_gql_by(:channel_warnings, manager,
        variables: %{"id" => other_org_flow.id, "channel" => "WEB"}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "flowChannelWarnings", "warnings"]) == nil

    assert [%{"message" => "Resource not found"}] =
             get_in(query_data, [:data, "flowChannelWarnings", "errors"])
  end

  test "flow get returns a flow contact",
       %{manager: staff, user: user} do
    State.reset(user.organization_id)

    result = auth_query_gql_by(:flow_get, staff, variables: %{"id" => 1})
    assert {:ok, query_data} = result

    assert String.contains?(
             get_in(query_data, [:data, "flowGet", "flow", "name"]),
             "Help Workflow"
           )

    user = Map.put(user, :fingerprint, Ecto.UUID.generate())
    result = auth_query_gql_by(:flow_get, user, variables: %{"id" => 1})
    assert {:ok, query_data} = result

    assert get_in(query_data, [:data, "flowGet", "errors", Access.at(0), "message"]) ==
             "This flow is being edited by some name right now!"

    # now release a flow and try again
    result = auth_query_gql_by(:flow_rel, staff, variables: %{})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "flowRelease"]) == nil

    user = Map.put(user, :fingerprint, Ecto.UUID.generate())
    result = auth_query_gql_by(:flow_get, user, variables: %{"id" => 1})
    assert {:ok, query_data} = result

    assert String.contains?(
             get_in(query_data, [:data, "flowGet", "flow", "name"]),
             "Help Workflow"
           )
  end

  test "message broadcast stats", %{glific_admin: glific_admin} = attrs do
    [flow | _tail] = Flows.list_flows(%{filter: attrs})
    group = Fixtures.group_fixture()

    [contact, contact2 | _] =
      Contacts.list_contacts(%{
        filter: %{organization_id: attrs.organization_id, name: "Glific Simulator"}
      })

    Groups.create_contact_group(%{
      group_id: group.id,
      contact_id: contact.id,
      organization_id: attrs.organization_id
    })

    Groups.create_contact_group(%{
      group_id: group.id,
      contact_id: contact2.id,
      organization_id: attrs.organization_id
    })

    {:ok, flow} = Flows.start_group_flow(flow, [group.id])

    assert {:ok, message_broadcast} =
             Repo.fetch_by(MessageBroadcast, %{
               group_id: group.id,
               flow_id: flow.id
             })

    assert message_broadcast.completed_at == nil

    {:ok, query_data} =
      auth_query_gql_by(:broadcast_stats, glific_admin,
        variables: %{"messageBroadcastId" => message_broadcast.id}
      )

    assert %{"success" => 0, "failed" => 0, "pending" => 2} =
             query_data
             |> get_in([:data, "broadcastStats"])
             |> Jason.decode!()

    # lets sleep for 3 seconds, to ensure that messages have been delivered
    Broadcast.execute_broadcasts(attrs.organization_id)
    Process.sleep(3_000)

    result =
      auth_query_gql_by(:broadcast_stats, glific_admin,
        variables: %{
          "messageBroadcastId" => message_broadcast.id
        }
      )

    # test case should be checking the message categories as well
    # but currently as bsp_status is returning null, msg_categories is not populated. Will come back at later time
    assert {:ok, query_data} = result
    broadcast_stats = get_in(query_data, [:data, "broadcastStats"])
    broadcast_map = Jason.decode!(broadcast_stats)
    assert %{"success" => 2, "failed" => 0, "pending" => 0} = broadcast_map
    assert true == Map.has_key?(broadcast_map, "msg_categories")
  end

  test "message broadcast stats rejects another organization's broadcast",
       %{manager: manager} = attrs do
    [flow | _tail] = Flows.list_flows(%{filter: attrs})
    group = Fixtures.group_fixture()
    {:ok, flow} = Flows.start_group_flow(flow, [group.id])

    {:ok, message_broadcast} =
      Repo.fetch_by(MessageBroadcast, %{group_id: group.id, flow_id: flow.id})

    other_organization =
      Fixtures.organization_fixture(%{shortcode: "other_organization_broadcast_stats"})

    Repo.put_organization_id(other_organization.id)

    other_manager =
      Fixtures.user_fixture(%{roles: ["manager"], organization_id: other_organization.id})

    Repo.put_organization_id(manager.organization_id)

    {:ok, query_data} =
      auth_query_gql_by(:broadcast_stats, other_manager,
        variables: %{"messageBroadcastId" => message_broadcast.id}
      )

    assert %{"errors" => [%{"message" => [message]}]} =
             query_data
             |> get_in([:data, "broadcastStats"])
             |> Jason.decode!()

    assert message == "Message broadcast not found or permission denied."
  end

  test "message broadcast stats rejects a non-numeric id", %{manager: manager} do
    {:ok, query_data} =
      auth_query_gql_by(:broadcast_stats, manager,
        variables: %{"messageBroadcastId" => "0 UNION SELECT 1, 'sent', now(), 'x', 'read', NULL"}
      )

    assert %{"errors" => [%{"message" => [message]}]} =
             query_data
             |> get_in([:data, "broadcastStats"])
             |> Jason.decode!()

    assert message == "Message broadcast not found or permission denied."
  end

  test "message broadcast stats rejects a staff user", %{staff: staff} = attrs do
    [flow | _tail] = Flows.list_flows(%{filter: attrs})
    group = Fixtures.group_fixture()
    {:ok, flow} = Flows.start_group_flow(flow, [group.id])

    {:ok, message_broadcast} =
      Repo.fetch_by(MessageBroadcast, %{group_id: group.id, flow_id: flow.id})

    {:ok, query_data} =
      auth_query_gql_by(:broadcast_stats, staff,
        variables: %{"messageBroadcastId" => message_broadcast.id}
      )

    assert [error] = get_in(query_data, [:errors])
    assert error.message == "Unauthorized"
  end

  test "Start flow for a whatsapp group", %{manager: user} = _attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Whatsapp Group", organization_id: user.organization_id})

    [wa_grp | _] =
      WAGroup
      |> where([wa_group], wa_group.organization_id == 1)
      |> limit(1)
      |> Repo.all()

    result =
      auth_query_gql_by(:wa_group_flow, user,
        variables: %{"flowId" => flow.id, "waGroupId" => wa_grp.id}
      )

    assert {:ok, _query_data} = result
  end

  test "Start flow for contacts of group for a deleted collection", %{manager: user} do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Help Workflow", organization_id: user.organization_id})

    group = Fixtures.group_fixture()
    node = %Node{uuid: "Test UUID"}

    json = %{
      "uuid" => "UUID 1",
      "type" => "start_session",
      "contacts" => [%{"name" => "NGO Admin", "uuid" => "14"}],
      "create_contact" => false,
      "exclusions" => %{"in_a_flow" => false},
      "groups" => %{
        "uuid" => group.id,
        "name" => group.label
      },
      "flow" => %{
        "name" => "Help Workflow",
        "uuid" => "3fa22108-f464-41e5-81d9-d8a298854429"
      }
    }

    Action.process(json, %{}, node)

    _delete_group = Groups.delete_group(group)

    result =
      auth_query_gql_by(:group_flow, user,
        variables: %{"flowId" => flow.id, "groupId" => group.id}
      )

    assert {:ok, query_data} = result

    assert get_in(query_data, [:errors, Access.at(0), :message]) ==
             "No valid groups found"
  end

  test "export flow failed due to sub flow not existing", %{manager: user} do
    [flow | _] = Flows.list_flows(%{filter: %{name: "New Contact Workflow"}})

    flow_id = flow.id

    Repo.fetch_by(FlowRevision, %{flow_id: flow_id, organization_id: user.organization_id})
    uuid = "dd8d0a16-b8c3-4b61-bf8e-e5cad6fa8a2f"

    from(f in Flow, where: f.uuid == ^uuid)
    |> Repo.delete_all([])

    result = auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result
    assert length(get_in(query_data, [:errors])) == 1
  end

  test "Start flow for a whatsapp group collection", %{manager: user} = _attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Whatsapp Group", organization_id: user.organization_id})

    wa_managed_phone = Fixtures.wa_managed_phone_fixture(%{organization_id: user.organization_id})

    wa_group_1 =
      Fixtures.wa_group_with_primary_fixture(%{
        organization_id: user.organization_id,
        wa_managed_phone_id: wa_managed_phone.id
      })

    group = Fixtures.group_fixture(%{organization_id: user.organization_id})

    WaGroupsCollections.update_collection_wa_group(%{
      organization_id: user.organization_id,
      group_id: group.id,
      add_wa_group_ids: [wa_group_1.id, wa_group_1.id],
      delete_wa_group_ids: []
    })

    result =
      auth_query_gql_by(:wa_group_collection_flow, user,
        variables: %{"flowId" => flow.id, "groupId" => group.id}
      )

    assert {:ok, _query_data} = result
  end

  test "Start flow for a whatsapp group when gupshup creds are inactive",
       %{manager: user} = _attrs do
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Whatsapp Group", organization_id: user.organization_id})

    # clearing the org cache that's setup at the beginning of test
    Partners.remove_organization_cache(1, "glific")

    # Setting the gupshup cred active status to false, which will then not create
    # a bsp key in the organization.services map

    {1, _} =
      Credential
      |> where([c], c.organization_id == ^user.organization_id and c.provider_id == 1)
      |> update([c], set: [is_active: false])
      |> select([c], {c.provider_id})
      |> Repo.update_all([])

    [wa_grp | _] =
      WAGroup
      |> where([wa_group], wa_group.organization_id == 1)
      |> limit(1)
      |> Repo.all()

    result =
      auth_query_gql_by(:wa_group_flow, user,
        variables: %{"flowId" => flow.id, "waGroupId" => wa_grp.id}
      )

    assert {:ok, %{data: _}} = result
  end

  test "import flow with assistant returns the node uuids and message, without calling kaapi",
       %{manager: user} do
    Tesla.Mock.mock(fn _ ->
      flunk("no HTTP calls should be made when importing a flow with an assistant")
    end)

    [flow | _] = Flows.list_flows(%{filter: %{name: "call_and_wait"}})

    result = auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.id})
    assert {:ok, query_data} = result
    export_data = get_in(query_data, [:data, "exportFlow", "export_data"])
    data = Jason.decode!(export_data)

    expected_node_uuids =
      data["flows"]
      |> hd()
      |> get_in(["definition", "nodes"])
      |> Enum.filter(fn node ->
        Enum.any?(node["actions"] || [], fn action ->
          action["type"] == "call_webhook" and
            is_binary(action["body"]) and
            String.contains?(action["body"], "assistant_id")
        end)
      end)
      |> Enum.map(fn node -> String.slice(node["uuid"], -4..-1//1) end)

    assert expected_node_uuids != []

    # Delete the flow before importing
    Flows.list_flows(%{filter: %{id: flow.id}})
    |> Enum.each(fn flow -> Flows.delete_flow(flow) end)

    import_flow = Jason.encode!(data)
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result

    import_status = get_in(query_data, [:data, "importFlow", "status", Access.at(0)])

    assert import_status["flowName"] == "call_and_wait"
    assert import_status["status"] == "Successfully imported"
    assert Enum.sort(import_status["assistantNodeUuids"]) == Enum.sort(expected_node_uuids)

    [imported_flow | _] = Flows.list_flows(%{filter: %{name: "call_and_wait"}})

    revision =
      FlowRevision
      |> where([fr], fr.flow_id == ^imported_flow.id)
      |> order_by([fr], desc: fr.inserted_at)
      |> limit(1)
      |> Repo.one!()

    imported_assistant_ids =
      revision.definition
      |> Map.get("nodes", [])
      |> Enum.flat_map(fn node -> node["actions"] || [] end)
      |> Enum.filter(fn action -> action["type"] == "call_webhook" end)
      |> Enum.map(fn action ->
        case Jason.decode(action["body"] || "") do
          {:ok, decoded} -> decoded["assistant_id"]
          _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    assert imported_assistant_ids != []
    assert Enum.all?(imported_assistant_ids, &(&1 == ""))
  end

  test "import flow with an invalid google sheet url does not crash and reports the node",
       %{manager: user} do
    sheet_node_uuid = "f23c5b9a-1111-2222-3333-44445555aaaa"
    # No "type" key in the imported sheet action, so `Sheets.create_sheet/1` rejects it with
    # `{:error, "Invalid sheet URL"}` rather than hitting the network.
    sheet_url = "https://docs.google.com/spreadsheets/d/placeholder-invalid/edit"

    import_data = %{
      "flows" => [
        %{
          "keywords" => ["sheetimporttest"],
          "definition" => %{
            "name" => "Sheet Import Flow",
            "uuid" => Ecto.UUID.generate(),
            "nodes" => [
              %{
                "uuid" => sheet_node_uuid,
                "actions" => [
                  %{
                    "type" => "link_google_sheet",
                    "uuid" => Ecto.UUID.generate(),
                    "name" => "My Sheet",
                    "url" => sheet_url,
                    "sheet_id" => 999
                  }
                ]
              }
            ]
          }
        }
      ],
      "contact_field" => [],
      "collections" => [],
      "interactive_templates" => []
    }

    import_flow = Jason.encode!(import_data)
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result

    import_status = get_in(query_data, [:data, "importFlow", "status", Access.at(0)])

    # The import succeeds instead of crashing with a MatchError.
    assert import_status["flowName"] == "Sheet Import Flow"
    assert import_status["status"] == "Successfully imported"

    # The offending node is surfaced by its last-4 UUID label.
    assert import_status["invalidSheetNodeUuids"] == [String.slice(sheet_node_uuid, -4..-1//1)]
    assert import_status["assistantNodeUuids"] == []

    # The flow is saved without a linked sheet_id so the user can fix it manually.
    {:ok, flow} =
      Repo.fetch_by(Flow, %{name: "Sheet Import Flow", organization_id: user.organization_id})

    revision =
      FlowRevision
      |> where([fr], fr.flow_id == ^flow.id)
      |> order_by([fr], desc: fr.inserted_at, desc: fr.id)
      |> limit(1)
      |> Repo.one!()

    sheet_action =
      revision.definition
      |> Map.fetch!("nodes")
      |> hd()
      |> Map.fetch!("actions")
      |> hd()

    refute Map.has_key?(sheet_action, "sheet_id")
  end

  test "import flow with a valid google sheet url links the existing sheet",
       %{manager: user} do
    sheet_node_uuid = "a1b2c3d4-5555-6666-7777-88889999bbbb"

    # A sheet with this url already exists in the org, so `get_or_create_sheet/2`
    # resolves it via `Repo.fetch_by/2` (the happy path) instead of hitting the network.
    existing_sheet = Fixtures.sheet_fixture(%{organization_id: user.organization_id})

    import_data = %{
      "flows" => [
        %{
          "keywords" => ["validsheetimporttest"],
          "definition" => %{
            "name" => "Valid Sheet Import Flow",
            "uuid" => Ecto.UUID.generate(),
            "nodes" => [
              %{
                "uuid" => sheet_node_uuid,
                "actions" => [
                  %{
                    "type" => "link_google_sheet",
                    "uuid" => Ecto.UUID.generate(),
                    "name" => existing_sheet.label,
                    "url" => existing_sheet.url,
                    # A stale sheet_id from the source org that must be replaced with
                    # the resolved sheet's real id.
                    "sheet_id" => 999
                  }
                ]
              }
            ]
          }
        }
      ],
      "contact_field" => [],
      "collections" => [],
      "interactive_templates" => []
    }

    import_flow = Jason.encode!(import_data)
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result

    import_status = get_in(query_data, [:data, "importFlow", "status", Access.at(0)])

    assert import_status["flowName"] == "Valid Sheet Import Flow"
    assert import_status["status"] == "Successfully imported"

    # The node is not flagged because the sheet linked successfully.
    assert import_status["invalidSheetNodeUuids"] == []
    assert import_status["assistantNodeUuids"] == []

    {:ok, flow} =
      Repo.fetch_by(Flow, %{
        name: "Valid Sheet Import Flow",
        organization_id: user.organization_id
      })

    revision =
      FlowRevision
      |> where([fr], fr.flow_id == ^flow.id)
      |> order_by([fr], desc: fr.inserted_at, desc: fr.id)
      |> limit(1)
      |> Repo.one!()

    sheet_action =
      revision.definition
      |> Map.fetch!("nodes")
      |> hd()
      |> Map.fetch!("actions")
      |> hd()

    # The stale sheet_id is replaced with the resolved sheet's real id.
    assert sheet_action["sheet_id"] == existing_sheet.id
  end

  test "terminate inactive flows", attrs do
    {:ok, context} =
      FlowContext.create_flow_context(%{
        contact_id: Fixtures.contact_fixture().id,
        flow_id: 1,
        flow_uuid: Ecto.UUID.generate(),
        uuid_map: %{},
        organization_id: attrs.organization_id
      })

    assert context.id != nil
    assert is_nil(context.completed_at)

    {:ok, flow} =
      Repo.fetch_by(Flow, %{id: 1})

    description = "test description"

    # updating the description of flow shouldnt do anything on the flowcontexts
    result =
      auth_query_gql_by(:update, attrs.manager,
        variables: %{
          "id" => flow.id,
          "input" => %{"description" => description}
        }
      )

    assert {:ok, _query_data} = result

    fc =
      FlowContext
      |> where([fc], fc.id == ^context.id)
      |> Repo.one()

    assert is_nil(fc.completed_at)

    # updating the is_active to false should kill the running flowcontexts of the flow
    result =
      auth_query_gql_by(:update, attrs.manager,
        variables: %{
          "id" => flow.id,
          "input" => %{"is_active" => false}
        }
      )

    assert {:ok, _query_data} = result

    fc =
      FlowContext
      |> where([fc], fc.id == ^context.id)
      |> Repo.one()

    refute is_nil(fc.completed_at)
    assert fc.is_killed
  end

  test "import flow with adding and deleting collections", %{manager: user} do
    [flow | _] = Flows.list_flows(%{filter: %{name: "wait_for_result"}})
    _flow_id = flow.id

    result =
      auth_query_gql_by(:export_flow, user, variables: %{"id" => flow.id})

    assert {:ok, query_data} = result

    export_data = get_in(query_data, [:data, "exportFlow", "export_data"])
    data = Jason.decode!(export_data)

    # Delete the flow before importing
    Flows.list_flows(%{filter: %{id: flow.id}})
    |> Enum.each(fn flow -> Flows.delete_flow(flow) end)

    import_flow = Jason.encode!(data)
    result = auth_query_gql_by(:import_flow, user, variables: %{"flow" => import_flow})
    assert {:ok, query_data} = result

    import_status =
      get_in(query_data, [:data, "importFlow", "status", Access.at(0)])

    assert import_status["flowName"] == "wait_for_result"
    assert import_status["status"] == "Successfully imported"

    # Publish will return success true now, since we update the group ids in the flow json while importing
    result = auth_query_gql_by(:publish, user, variables: %{"uuid" => flow.uuid})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "publishFlow", "errors"]) == nil
    assert get_in(query_data, [:data, "publishFlow", "success"]) == true
  end
end
