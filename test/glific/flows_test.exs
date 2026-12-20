defmodule Glific.FLowsTest do
  use Glific.DataCase

  alias Glific.{
    Contacts.Contact,
    Fixtures,
    Flows,
    Flows.Broadcast,
    Flows.Channels,
    Flows.Flow,
    Flows.FlowContext,
    Flows.FlowRevision,
    Flows.MessageBroadcast,
    Flows.MessageBroadcastContact,
    Groups,
    Messages,
    Messages.Message,
    Notifications.Notification,
    Processor.ConsumerFlow,
    Processor.MessageWorker,
    Repo,
    Seeds.SeedsDev
  }

  describe "flows" do
    @valid_attrs %{
      name: "Test Flow",
      keywords: ["test_keyword"],
      flow_type: :message,
      version_number: "13.1.0"
    }

    @valid_more_attrs %{
      name: "Test Flow More",
      flow_type: :message,
      keywords: ["test_keyword_2"],
      version_number: "13.1.0"
    }

    @invalid_attrs %{
      name: "Test Flow",
      flow_type: :message_2,
      version_number: "13.1.0",
      organization_id: 1
    }

    @update_attrs %{
      name: "Update flow",
      keywords: ["update_keyword"]
    }

    @flow_attrs %{
      name: "Test Flow cache",
      keywords: ["test"],
      flow_type: :message,
      version_number: "13.1.0"
    }

    def flow_fixture(attrs \\ %{}),
      do: Fixtures.flow_fixture(attrs)

    test "list_flows/0 returns all flows", attrs do
      flow = flow_fixture()
      flows = Flows.list_flows(%{filter: attrs})
      assert Enum.filter(flows, fn fl -> fl.name == flow.name end) == [flow]
    end

    test "list_flows/0 with default is_pinned as args should return the searched flow", attrs do
      flow = flow_fixture()
      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id})

      revision
      |> Map.take([:definition, :flow_id, :organization_id, :user_id])
      |> Map.merge(%{revision_number: 1})
      |> FlowRevision.create_flow_revision()

      flows =
        Flows.list_flows(%{
          opts: %{order_with: "is_pinned"},
          filter: %{is_active: true, is_template: false, name_or_keyword_or_tags: "testkeyword"},
          organization_id: attrs.organization_id
        })

      assert Enum.count(flows) == 1
    end

    test "list_flows/1 returns flows filtered by keyword", attrs do
      f0 = flow_fixture(@valid_attrs)
      _f1 = flow_fixture(@valid_more_attrs)

      flows = Flows.list_flows(%{filter: Map.merge(attrs, %{keyword: "testkeyword"})})
      assert flows == [f0]

      flows = Flows.list_flows(%{filter: Map.merge(attrs, %{keyword: "wrongkeyword"})})
      assert flows == []

      flows = Flows.list_flows(%{filter: Map.merge(attrs, %{wrong_filter: "test"})})
      assert length(flows) >= 2
    end

    test "list_flows/1 returns flows filtered by tag_id", attrs do
      tag1 = Fixtures.tag_fixture(Map.merge(attrs, %{label: "test_tag"}))

      f0 = flow_fixture(Map.merge(@valid_attrs, %{tag_id: tag1.id}))
      _f1 = flow_fixture(@valid_more_attrs)

      flows = Flows.list_flows(%{filter: Map.merge(attrs, %{tag_ids: [tag1.id]})})
      assert flows == [f0]
    end

    test "list_flows/1 returns flows filtered by is_pinned", attrs do
      flows = Flows.list_flows(%{filter: %{is_pinned: true}})
      old_count = length(flows)

      assert {:ok, %Flow{} = _flow} =
               @valid_attrs
               |> Map.merge(%{
                 organization_id: attrs.organization_id,
                 is_pinned: true
               })
               |> Flows.create_flow()

      flows = Flows.list_flows(%{filter: %{is_pinned: true}})
      assert length(flows) == old_count + 1
    end

    test "list_flows/1 returns flows filtered by is_template", attrs do
      flows_template_true = Flows.list_flows(%{filter: %{is_template: true}})
      old_count_template_true = length(flows_template_true)

      assert {:ok, %Flow{} = _flow_template_true} =
               @valid_attrs
               |> Map.merge(%{
                 organization_id: attrs.organization_id,
                 is_template: true
               })
               |> Flows.create_flow()

      flows_template_true = Flows.list_flows(%{filter: %{is_template: true}})
      assert length(flows_template_true) == old_count_template_true + 1
    end

    test "list_flows/1 returns flows filtered by name keyword", attrs do
      f0 = flow_fixture(@valid_attrs)
      f1 = flow_fixture(@valid_more_attrs |> Map.merge(%{name: "testkeyword"}))

      flows =
        Flows.list_flows(%{
          filter:
            Map.merge(attrs, %{
              is_active: true,
              is_template: false,
              name_or_keyword_or_tags: "testkeyword"
            })
        })

      assert flows == [f0, f1] || flows == [f1, f0]

      flows =
        Flows.list_flows(%{
          filter:
            Map.merge(attrs, %{
              is_active: true,
              is_template: false,
              name_or_keyword_or_tags: "wrongkeyword"
            })
        })

      assert flows == []

      flows = Flows.list_flows(%{filter: Map.merge(attrs, %{wrong_filter: "test"})})
      assert length(flows) >= 2
    end

    test "count_flows/0 returns count of all flows",
         %{organization_id: organization_id} = attrs do
      flow_count =
        Flow
        |> Ecto.Query.where([q], q.organization_id == ^organization_id)
        |> Repo.aggregate(:count)

      _ = flow_fixture()
      assert Flows.count_flows(%{filter: attrs}) == flow_count + 1

      _ = flow_fixture(@valid_more_attrs)
      assert Flows.count_flows(%{filter: attrs}) == flow_count + 2

      assert Flows.count_flows(%{filter: Map.merge(attrs, %{name: "Help Workflow"})}) == 1
    end

    test "count_flows/0 returns count of flows filtered by is_template",
         %{organization_id: organization_id} = attrs do
      initial_count = Flows.count_flows(%{filter: Map.merge(attrs, %{is_template: true})})

      assert {:ok, %Flow{} = _flow} =
               @valid_attrs
               |> Map.merge(%{organization_id: organization_id, is_template: true})
               |> Flows.create_flow()

      assert Flows.count_flows(%{filter: Map.merge(attrs, %{is_template: true})}) ==
               initial_count + 1
    end

    test "get_flow!/1 returns the flow with given id" do
      flow = flow_fixture()
      assert Flows.get_flow!(flow.id) == flow
    end

    test "fetch_flow/1 returns the flow with given id or returns {:ok, flow} or {:error, any}" do
      flow = flow_fixture()
      {:ok, fetched_flow} = Flows.fetch_flow(flow.id)
      assert fetched_flow.name == flow.name
      assert fetched_flow.status == flow.status
      assert fetched_flow.keywords == flow.keywords
    end

    test "create_flow/1 with valid data creates a flow", attrs do
      [predefine_flow | _tail] = Flows.list_flows(%{filter: attrs})

      assert {:ok, %Flow{} = flow} =
               @valid_attrs
               |> Map.merge(%{organization_id: predefine_flow.organization_id})
               |> Flows.create_flow()

      assert flow.name == @valid_attrs.name
      assert flow.flow_type == @valid_attrs.flow_type
      assert flow.keywords == Enum.map(@valid_attrs.keywords, &Glific.string_clean(&1))
    end

    test "create_flow/1 with valid data creates a background flow", attrs do
      [predefine_flow | _tail] = Flows.list_flows(%{filter: attrs})

      assert {:ok, %Flow{} = flow} =
               @valid_attrs
               |> Map.merge(%{
                 organization_id: predefine_flow.organization_id,
                 is_background: true
               })
               |> Flows.create_flow()

      assert flow.name == @valid_attrs.name
      assert flow.is_background == true
      assert flow.flow_type == @valid_attrs.flow_type
      assert flow.keywords == Enum.map(@valid_attrs.keywords, &Glific.string_clean(&1))
    end

    test "create_flow/1 with invalid data returns error changeset" do
      assert {:error, %Ecto.Changeset{}} = Flows.create_flow(@invalid_attrs)
    end

    test "create_flow/1 with existing keyword returns error changeset", attrs do
      attrs = Map.merge(@valid_attrs, attrs)
      Flows.create_flow(attrs)

      invalid_attrs =
        attrs
        |> Map.merge(%{keywords: ["test_keyword", "test_keyword_2"]})

      assert {:error, %Ecto.Changeset{}} = Flows.create_flow(invalid_attrs)
    end

    test "create_flow/1 with keywords will covert all keywords to downcase", attrs do
      attrs = Map.merge(@valid_attrs, attrs)

      assert {:ok, %Flow{} = flow} =
               attrs
               |> Map.merge(%{keywords: ["Test_Keyword", "TEST_KEYWORD_2"]})
               |> Flows.create_flow()

      assert flow.keywords == ["testkeyword", "testkeyword2"]
    end

    test "create_flow/1 will have a default revision" do
      flow = flow_fixture(@valid_attrs)
      flow = Repo.preload(flow, [:revisions])
      assert flow.name == @valid_attrs.name
      assert flow.flow_type == @valid_attrs.flow_type
      assert is_list(flow.revisions)
      assert length(flow.revisions) > 0
    end

    test "update_flow/2 with valid data updates the flow" do
      flow = flow_fixture()
      assert {:ok, %Flow{} = flow} = Flows.update_flow(flow, @update_attrs)
      assert flow.name == @update_attrs.name
    end

    test "update_flow/2 with invalid data returns error changeset" do
      flow = flow_fixture()
      assert {:error, %Ecto.Changeset{}} = Flows.update_flow(flow, @invalid_attrs)
      assert flow == Flows.get_flow!(flow.id)
    end

    test "update_flow/2 with keywords" do
      flow = flow_fixture()

      valid_attrs =
        @valid_attrs
        |> Map.merge(%{keywords: ["test_keyword", "test_keyword_1"]})

      assert {:ok, %Flow{}} = Flows.update_flow(flow, valid_attrs)

      # update flow with existing keyword should return error
      flow = flow_fixture(@valid_more_attrs)

      invalid_attrs =
        @valid_attrs
        |> Map.merge(%{keywords: ["test_keyword_2", "test_keyword_1"]})

      assert {:error, %Ecto.Changeset{}} = Flows.update_flow(flow, invalid_attrs)
    end

    test "a keyword is unique across channels: a web flow cannot reuse a WhatsApp flow's keyword" do
      flow_fixture(Map.merge(@valid_attrs, %{name: "WhatsApp help", keywords: ["helpdesk"]}))

      assert {:error, %Ecto.Changeset{} = changeset} =
               @valid_attrs
               |> Map.merge(%{name: "Web help", keywords: ["helpdesk"], channel: :web})
               |> Map.put(:organization_id, Fixtures.get_org_id())
               |> Flows.create_flow()

      assert %{keywords: [error]} = errors_on(changeset)
      assert error =~ "helpdesk"
    end

    test "delete_flow/1 deletes the flow" do
      flow = flow_fixture()
      assert {:ok, %Flow{}} = Flows.delete_flow(flow)
      assert_raise Ecto.NoResultsError, fn -> Flows.get_flow!(flow.id) end
    end

    test "change_flow/1 returns a flow changeset" do
      flow = flow_fixture()
      assert %Ecto.Changeset{} = Flows.change_flow(flow)
    end

    test "get_flow_revision_list/1 returns a formatted list of flow revisions" do
      flow =
        flow_fixture()
        |> Repo.preload([:revisions])

      revisions = Flows.get_flow_revision_list(flow.uuid).results
      assert length(flow.revisions) == length(revisions)
    end

    test "get_flow_revision/2 returns a specific revision" do
      flow =
        flow_fixture()
        |> Repo.preload([:revisions])

      [revision] = flow.revisions
      assert Flows.get_flow_revision(flow.uuid, revision.id).definition == revision.definition
    end

    test "create_flow_revision/1 create a specific revision for the flow" do
      user = Repo.get_current_user()

      flow =
        flow_fixture()
        |> Repo.preload([:revisions])

      [revision] = flow.revisions

      Flows.create_flow_revision(revision.definition, user.id)
      current_revisions = Flows.get_flow_revision_list(flow.uuid).results
      assert length(current_revisions) == length(flow.revisions) + 1
    end

    test "check_required_fields/1 check the required field in the json file", attrs do
      [flow | _tail] = Flows.list_flows(%{filter: attrs})
      flow = Repo.preload(flow, [:revisions])
      [revision | _tail] = flow.revisions
      assert Flows.check_required_fields(revision.definition, [:name]) == true
      definition = Map.delete(revision.definition, "name")
      assert_raise ArgumentError, fn -> Flows.check_required_fields(definition, [:name]) end
    end

    test "get_cached_flow/2 save the flow to cache returns a tuple and flow",
         %{organization_id: organization_id} = attrs do
      [flow | _tail] = Flows.list_flows(%{filter: attrs})

      {:ok, loaded_flow} =
        Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

      assert loaded_flow.nodes != nil
    end

    test "update_cached_flow/1 will remove the keys and update the flows" do
      organization_id = Fixtures.get_org_id()
      [flow | _tail] = Flows.list_flows(%{filter: %{organization_id: organization_id}})

      {:ok, loaded_flow} =
        Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

      Flows.update_flow(flow, %{:keywords => ["flow_new"]})
      Flows.update_cached_flow(flow, "published")

      {:ok, loaded_flow_new} =
        Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

      assert loaded_flow.keywords == flow.keywords
      assert loaded_flow_new.keywords != loaded_flow.keywords
    end

    test "publish_flow/2 refuses a web flow carrying a WhatsApp-only node, and publishes once it is removed",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()

      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      on_exit(fn -> clear_flow_cache(flow) end)

      flow = set_channel(flow, :web)

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      version_before = revision.version
      clean_definition = revision.definition
      [first_node | rest] = clean_definition["nodes"]

      wa_group_action = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "set_wa_group_field",
        "field" => %{"key" => "group_name", "name" => "Group Name"},
        "value" => "cohort 1"
      }

      offending_definition =
        Map.put(clean_definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ [wa_group_action]) | rest
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: offending_definition}) |> Repo.update()

      assert {:errors, errors} = Flows.publish_flow(flow, user.id)
      assert Enum.any?(errors, fn error -> error.blocking end)

      assert Enum.any?(errors, fn error ->
               error.message == "Updating a WhatsApp group field"
             end)

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      assert revision.version == version_before

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: clean_definition}) |> Repo.update()

      assert {:ok, %Flow{}} = Flows.publish_flow(flow, user.id)

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      assert revision.version == version_before + 1
    end

    test "publish_flow/2 names every whatsapp-only node in a web flow",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()

      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      on_exit(fn -> clear_flow_cache(flow) end)

      flow = set_channel(flow, :web)

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      [first_node | rest] = revision.definition["nodes"]

      offending_actions = [
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "send_msg",
          "text" => "your appointment is confirmed",
          "templating" => %{"uuid" => Ecto.UUID.generate(), "expression" => "@results.template"}
        },
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "set_wa_group_field",
          "field" => %{"key" => "group_name", "name" => "Group Name"},
          "value" => "cohort 1"
        },
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "call_webhook",
          "url" => "send_wa_group_poll",
          "method" => "FUNCTION",
          "headers" => %{},
          "result_name" => "poll_result"
        }
      ]

      definition =
        Map.put(revision.definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ offending_actions)
          | rest ++ [split_by_collection_node()]
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      assert {:errors, errors} = Flows.publish_flow(flow, user.id)

      blocking_messages =
        errors
        |> Enum.filter(fn error -> error.blocking end)
        |> Enum.map(fn error -> error.message end)

      assert length(blocking_messages) == 4

      for label <- [
            "Sending a WhatsApp template (HSM)",
            "Updating a WhatsApp group field",
            "Sending a WhatsApp group poll",
            "Splitting by collection"
          ] do
        assert Enum.any?(blocking_messages, fn message -> String.starts_with?(message, label) end),
               "expected a blocking error for #{label}"
      end
    end

    test "publish_flow/2 refuses a web flow that enters a whatsapp sub-flow",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()

      SeedsDev.seed_test_flows()

      {:ok, parent} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      on_exit(fn -> clear_flow_cache(parent) end)

      parent = set_channel(parent, :web)

      {:ok, sub_flow} =
        Repo.fetch_by(Flow, %{name: "Help Workflow", organization_id: organization_id})

      assert sub_flow.channel == :whatsapp

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: parent.id, revision_number: 0})
      [first_node | rest] = revision.definition["nodes"]

      enter_flow_action = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "enter_flow",
        "flow" => %{"uuid" => sub_flow.uuid, "name" => sub_flow.name}
      }

      definition =
        Map.put(revision.definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ [enter_flow_action]) | rest
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      assert {:errors, errors} = Flows.publish_flow(parent, user.id)

      assert Enum.any?(errors, fn error ->
               error.blocking and
                 String.contains?(error.message, "Entering the sub-flow")
             end)

      set_channel(sub_flow, :web)
      Glific.Caches.remove(organization_id, [parent.uuid, sub_flow.uuid])

      assert {:ok, %Flow{}} = Flows.publish_flow(parent, user.id)
    end

    test "publish_flow/2 leaves a whatsapp flow with the same node publishable",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()

      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      on_exit(fn -> clear_flow_cache(flow) end)

      assert flow.channel == :whatsapp

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      [first_node | rest] = revision.definition["nodes"]

      wa_group_action = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "set_wa_group_field",
        "field" => %{"key" => "group_name", "name" => "Group Name"},
        "value" => "cohort 1"
      }

      definition =
        Map.put(revision.definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ [wa_group_action]) | rest
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      assert {:ok, %Flow{}} = Flows.publish_flow(flow, user.id)
    end

    test "update_flow/2 refuses to move a flow to another channel",
         %{organization_id: organization_id} = _attrs do
      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      on_exit(fn -> clear_flow_cache(flow) end)

      assert flow.channel == :whatsapp

      assert {:error, changeset} = Flows.update_flow(flow, %{channel: :web})

      assert "cannot be changed after the flow is created" in errors_on(changeset).channel

      {:ok, flow} = Repo.fetch_by(Flow, %{id: flow.id})
      assert flow.channel == :whatsapp

      assert {:ok, flow} = Flows.update_flow(flow, %{channel: :whatsapp, is_pinned: true})
      assert flow.is_pinned
    end

    test "create_flow/1 accepts the channel the flow is created on",
         %{organization_id: organization_id} = _attrs do
      assert {:ok, flow} =
               Flows.create_flow(%{
                 name: "Web only flow",
                 keywords: ["webonly"],
                 channel: :web,
                 organization_id: organization_id
               })

      assert flow.channel == :web
    end

    test "publish_flow/2 allows a web flow to broadcast to another contact",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()

      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      on_exit(fn -> clear_flow_cache(flow) end)

      flow = set_channel(flow, :web)

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      [first_node | rest] = revision.definition["nodes"]

      broadcast_action = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "send_broadcast",
        "text" => "notify the team",
        "contacts" => []
      }

      definition =
        Map.put(revision.definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ [broadcast_action]) | rest
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      assert {:ok, %Flow{}} = Flows.publish_flow(flow, user.id)
    end

    test "publish_flow/1 updates the latest flow revision status",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()

      SeedsDev.seed_test_flows()

      name = "Language Workflow"
      {:ok, flow} = Repo.fetch_by(Flow, %{name: name, organization_id: organization_id})
      flow = Repo.preload(flow, [:revisions])

      # should set status of recent flow revision as "published"
      assert {:ok, %Flow{}} = Flows.publish_flow(flow, user.id)

      {:ok, revision} =
        FlowRevision
        |> Repo.fetch_by(%{flow_id: flow.id, revision_number: 0})

      assert revision.status == "published"

      [revision] = flow.revisions
      # should update the cached flow definition
      {:ok, loaded_flow} =
        Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

      assert loaded_flow.definition == revision.definition

      # If a flow revision is already published
      # should reset previously published flow revision and set status of recent one as "published"
      new_definition = revision.definition |> Map.merge(%{"revision" => 2})
      Flows.create_flow_revision(new_definition, user.id)

      assert {:ok, %Flow{}} = Flows.publish_flow(flow, user.id)

      {:ok, revision} =
        FlowRevision
        |> Repo.fetch_by(%{flow_id: flow.id, revision_number: 0})

      assert revision.status == "published"

      # should update the cached flow definition
      {:ok, loaded_flow} =
        Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

      assert loaded_flow.definition == new_definition
    end

    test "start_contact_flow/2 will setup the flow for a contact", attrs do
      [flow | _tail] = Flows.list_flows(%{filter: attrs})
      # Refreshing the cache which might be updated in other test cases.
      assert {:ok, %Flow{} = flow} = Flows.update_flow(flow, %{is_active: true})
      contact = Fixtures.contact_fixture(attrs)

      {:ok, flow} = Flows.start_contact_flow(flow, contact)

      first_action = hd(hd(flow.nodes).actions)

      assert {:ok, _message} =
               Repo.fetch_by(Message, %{uuid: first_action.node_uuid, contact_id: contact.id})
    end

    test "start_contact_flow/2 if flow is not available", attrs do
      contact = Fixtures.contact_fixture(attrs)

      {:error, error} = Flows.start_contact_flow(9999, contact)

      assert get_in(error, [Access.at(1)]) == "Flow not found"
    end

    test "start_contact_flow/2 if flow is not active", attrs do
      [flow | _tail] = Flows.list_flows(%{filter: attrs})

      contact = Fixtures.contact_fixture(attrs)

      assert {:ok, %Flow{} = flow} = Flows.update_flow(flow, %{is_active: false})

      {:error, error} = Flows.start_contact_flow(flow.id, contact)
      assert get_in(error, [Access.at(1)]) == "Flow is not active"

      assert {:ok, _flow} = Flows.update_flow(flow, %{is_active: true})
    end

    test "start_contact_flow/2 will setup the template flow for a contact", attrs do
      SeedsDev.seed_session_templates()
      [flow | _tail] = Flows.list_flows(%{filter: %{name: "Template Workflow"}})
      contact = Fixtures.contact_fixture(attrs)
      Flows.start_contact_flow(flow, contact)

      assert {:ok, _flow_context} =
               Repo.fetch_by(FlowContext, %{flow_id: flow.id, contact_id: contact.id})
    end

    # #5706: a staff-started flow can target the web channel, so its context — and therefore its
    # replies — route to the widget instead of defaulting to whatsapp.
    test "start_contact_flow/4 starts the flow on the given channel", attrs do
      [flow | _tail] = Flows.list_flows(%{filter: attrs})
      assert {:ok, %Flow{} = flow} = Flows.update_flow(flow, %{is_active: true})
      contact = Fixtures.contact_fixture(attrs)

      {:ok, _flow} = Flows.start_contact_flow(flow, contact, %{}, :web)

      assert {:ok, flow_context} =
               Repo.fetch_by(FlowContext, %{flow_id: flow.id, contact_id: contact.id})

      assert flow_context.channel == :web
    end

    test "start_group_flow/2 will setup the flow for a group of contacts", attrs do
      [flow | _tail] = Flows.list_flows(%{filter: attrs})
      group = Fixtures.group_fixture()
      contact = Fixtures.contact_fixture()
      contact2 = Fixtures.contact_fixture()
      default_results = %{key: "value"}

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

      {:ok, flow} = Flows.start_group_flow(flow, [group.id], default_results)

      assert {:ok, message_broadcast} =
               Repo.fetch_by(MessageBroadcast, %{
                 group_id: group.id,
                 flow_id: flow.id
               })

      assert message_broadcast.completed_at == nil

      # lets sleep for 3 seconds, to ensure that messages have been delivered
      Broadcast.execute_broadcasts(attrs.organization_id)
      Process.sleep(3_000)

      first_action = hd(hd(flow.nodes).actions)

      assert {:ok, _message} =
               Repo.fetch_by(Message, %{uuid: first_action.node_uuid, contact_id: contact.id})

      assert {:ok, _message} =
               Repo.fetch_by(Message, %{uuid: first_action.node_uuid, contact_id: contact2.id})

      Broadcast.execute_broadcasts(attrs.organization_id)

      assert {:ok, message_broadcast} =
               Repo.fetch_by(MessageBroadcast, %{
                 group_id: group.id,
                 flow_id: flow.id
               })

      assert message_broadcast.completed_at != nil

      broadcast_results = message_broadcast.default_results
      assert broadcast_results["key"] == default_results.key
    end

    test "export_flow/1 and import_flow/2 round-trip the channel" do
      user = Repo.get_current_user()
      flow = flow_fixture()
      web_flow = set_channel(flow, :web)

      payload = Flows.export_flow(web_flow.id) |> Jason.encode!() |> Jason.decode!()

      [exported_flow | _] = payload["flows"]
      assert exported_flow["channel"] == "web"

      uuid = exported_flow["definition"]["uuid"]
      Flows.delete_flow(web_flow)

      Flows.import_flow(payload, user.organization_id)

      {:ok, imported} =
        Repo.fetch_by(Flow, %{uuid: uuid, organization_id: user.organization_id})

      assert imported.channel == :web
    end

    test "import_flow/2 defaults a channel-less export to whatsapp" do
      user = Repo.get_current_user()
      flow = flow_fixture()

      payload = Flows.export_flow(flow.id) |> Jason.encode!() |> Jason.decode!()

      legacy_flows = Enum.map(payload["flows"], fn f -> Map.delete(f, "channel") end)
      payload = Map.put(payload, "flows", legacy_flows)

      uuid = hd(legacy_flows)["definition"]["uuid"]
      Flows.delete_flow(flow)

      Flows.import_flow(payload, user.organization_id)

      {:ok, imported} =
        Repo.fetch_by(Flow, %{uuid: uuid, organization_id: user.organization_id})

      assert imported.channel == :whatsapp
    end

    test "copy_flow/2 keeps the channel of the flow it copied" do
      flow = flow_fixture()
      web_flow = set_channel(flow, :web)

      assert {:ok, %Flow{} = copied_flow} =
               Flows.copy_flow(web_flow, %{name: "copied web flow", keywords: []})

      assert copied_flow.channel == :web
    end

    test "copy_flow/2 copies a whatsapp flow onto the web channel, leaving the original as it was" do
      flow = flow_fixture()

      assert {:ok, %Flow{} = copied_flow} =
               Flows.copy_flow(flow, %{name: "web copy", keywords: [], channel: :web})

      assert copied_flow.channel == :web
      assert Repo.get!(Flow, flow.id).channel == :whatsapp
    end

    test "copy_flow/2 to the web channel keeps whatsapp-only nodes, which publishing then names",
         %{organization_id: organization_id} = _attrs do
      user = Repo.get_current_user()
      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      [first_node | rest] = revision.definition["nodes"]

      template_send = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "send_msg",
        "text" => "your appointment is confirmed",
        "templating" => %{"uuid" => Ecto.UUID.generate(), "expression" => "@results.template"}
      }

      poll_send = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "call_webhook",
        "url" => "send_wa_group_poll",
        "method" => "FUNCTION",
        "headers" => %{},
        "result_name" => "poll_result"
      }

      definition =
        Map.put(revision.definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ [template_send, poll_send])
          | rest
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      {:ok, web_copy} =
        Flows.copy_flow(flow, %{name: "Language Workflow (web)", keywords: [], channel: :web})

      on_exit(fn -> clear_flow_cache(web_copy) end)

      {:ok, copied_revision} =
        Repo.fetch_by(FlowRevision, %{flow_id: web_copy.id, revision_number: 0})

      assert length(copied_revision.definition["nodes"]) == length(definition["nodes"])

      assert {:errors, errors} = Flows.publish_flow(web_copy, user.id)

      assert Enum.any?(errors, fn error ->
               error.blocking and
                 String.starts_with?(error.message, "Sending a WhatsApp template")
             end)

      {:ok, warnings} = Flows.channel_warnings(web_copy, :web)

      assert Enum.all?(warnings, fn warning ->
               warning.node_uuid == first_node["uuid"] and not warning.blocking
             end)

      assert warnings |> Enum.map(& &1.message) |> Enum.sort() == [
               "Sending a WhatsApp group poll",
               "Sending a WhatsApp template (HSM)"
             ]

      assert Flows.channel_warnings(flow, :web) == {:ok, warnings}
      assert Flows.channel_warnings(flow, :whatsapp) == {:ok, []}
      assert Repo.get!(Flow, flow.id).channel == :whatsapp
    end

    test "copy_flow/2 saves nothing when the source has no draft revision to copy" do
      flow = flow_fixture()
      Repo.delete_all(from(r in FlowRevision, where: r.flow_id == ^flow.id))

      assert {:error, _} = Flows.copy_flow(flow, %{name: "half copy", keywords: []})
      refute Repo.get_by(Flow, %{name: "half copy"})
    end

    test "channel_warnings/2 is empty for a flow the channel can run" do
      flow = flow_fixture()
      assert Flows.channel_warnings(flow, :web) == {:ok, []}
    end

    test "channel_warnings/2 reports only what the channel cannot run, not other publish errors" do
      SeedsDev.seed_test_flows()
      {:ok, flow} = Repo.fetch_by(Flow, %{name: "Test Workflow"})

      assert Enum.any?(
               Flow.validate_flow(flow.organization_id, "draft", %{id: flow.id}),
               &(elem(&1, 0) != :channel)
             )

      {:ok, warnings} = Flows.channel_warnings(flow, :web)
      assert warnings != []

      assert Enum.all?(warnings, fn warning ->
               warning.category == "Warning" and
                 (warning.message in [
                    "Sending a WhatsApp template (HSM)",
                    "Sending a WhatsApp group poll",
                    "Updating a WhatsApp group field",
                    "Splitting by collection"
                  ] or String.starts_with?(warning.message, "Entering the sub-flow"))
             end)
    end

    test "channel_warnings/2 finds the same nodes as the channel rules run on the loaded flow",
         %{organization_id: organization_id} do
      SeedsDev.seed_test_flows()

      {:ok, flow} =
        Repo.fetch_by(Flow, %{name: "Language Workflow", organization_id: organization_id})

      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      [first_node | rest] = revision.definition["nodes"]

      offending_actions = [
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "send_msg",
          "text" => "your appointment is confirmed",
          "templating" => %{"uuid" => Ecto.UUID.generate(), "expression" => "@results.template"}
        },
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "set_wa_group_field",
          "field" => %{"key" => "group_name", "name" => "Group Name"},
          "value" => "cohort 1"
        },
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "call_webhook",
          "url" => "send_wa_group_poll",
          "method" => "FUNCTION",
          "headers" => %{},
          "result_name" => "poll_result"
        },
        %{
          "uuid" => Ecto.UUID.generate(),
          "type" => "enter_flow",
          "flow" => %{"name" => "Help Workflow", "uuid" => "3fa22108-f464-41e5-81d9-d8a298854429"}
        }
      ]

      definition =
        Map.put(revision.definition, "nodes", [
          Map.put(first_node, "actions", first_node["actions"] ++ offending_actions)
          | rest ++ [split_by_collection_node()]
        ])

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      on_exit(fn -> clear_flow_cache(flow) end)

      loaded_flow = Flow.get_loaded_flow(organization_id, "draft", %{id: flow.id})
      from_loaded_flow = Channels.validate_nodes(:web, loaded_flow.nodes)
      from_definition = Channels.validate_definition(:web, definition)

      assert length(from_definition) == 5
      assert Enum.sort(from_definition) == Enum.sort(from_loaded_flow)
    end

    test "channel_warnings/2 records no notification for a template that no longer exists" do
      flow = flow_fixture()
      {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
      node_uuid = Ecto.UUID.generate()

      missing_template_send = %{
        "uuid" => Ecto.UUID.generate(),
        "type" => "send_msg",
        "text" => "",
        "templating" => %{
          "uuid" => Ecto.UUID.generate(),
          "template" => %{"uuid" => Ecto.UUID.generate(), "name" => "Deleted template"},
          "variables" => []
        }
      }

      definition =
        revision.definition
        |> Map.put("nodes", [
          %{
            "uuid" => node_uuid,
            "actions" => [missing_template_send],
            "exits" => [%{"uuid" => Ecto.UUID.generate(), "destination_uuid" => nil}]
          }
        ])
        |> Map.put("_ui", %{
          "nodes" => %{node_uuid => %{"position" => %{"left" => 0, "top" => 0}}}
        })

      {:ok, _revision} =
        revision |> FlowRevision.changeset(%{definition: definition}) |> Repo.update()

      notification_count = Repo.aggregate(Notification, :count)

      assert {:ok, [%{message: "Sending a WhatsApp template (HSM)"}]} =
               Flows.channel_warnings(flow, :web)

      assert Repo.aggregate(Notification, :count) == notification_count

      Flow.get_loaded_flow(flow.organization_id, "draft", %{id: flow.id})
      assert Repo.aggregate(Notification, :count) == notification_count + 1
    end

    test "channel_warnings/2 returns an error for a flow with no draft revision" do
      flow = flow_fixture()
      Repo.delete_all(from(r in FlowRevision, where: r.flow_id == ^flow.id))

      assert {:error, ["Flow", "Could not check this flow's nodes"]} =
               Flows.channel_warnings(flow, :web)
    end

    test "copy_flow/2 with valid data makes a copy of flow" do
      flow = flow_fixture()

      attrs = %{
        name: "copied flow",
        keywords: []
      }

      assert {:ok, %Flow{} = copied_flow} = Flows.copy_flow(flow, attrs)
      assert copied_flow.name == attrs.name

      # it should create a copy of flow revision
      {:ok, flow_revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})

      assert {:ok, copied_flow_revision} =
               Repo.fetch_by(FlowRevision, %{flow_id: copied_flow.id, revision_number: 0})

      assert copied_flow_revision.definition ==
               flow_revision.definition |> Map.merge(%{"uuid" => copied_flow.uuid})

      # copy a flow without a name gives an error
      assert {:error, %Ecto.Changeset{}} = Flows.copy_flow(flow, %{})
    end

    test "flow keyword map keys are always in lower case", attrs do
      flow = flow_fixture()

      assert {:ok, %Flow{} = flow} =
               Flows.update_flow(flow, %{keywords: ["Hello", "Greetings", "ABCD"]})

      keyword_map = Flows.flow_keywords_map(attrs.organization_id)

      assert nil ==
               Enum.find(keyword_map[flow.status], fn {keyword, _flow_id} ->
                 keyword != Glific.string_clean(keyword)
               end)
    end

    test "flow keyword map records each flow's channel", attrs do
      flow = flow_fixture(%{name: "Web channel flow", keywords: ["webchannel"], channel: :web})
      Glific.Caches.remove(attrs.organization_id, ["flow_keywords_map"])

      assert Flows.flow_keywords_map(attrs.organization_id)["channels"][flow.id] == :web
    end
  end

  describe "published_keyword_flow_id/3" do
    @keyword_map %{
      "published" => %{"adopt" => 1, "help" => 2, "outofoffice" => 3},
      "channels" => %{1 => :web, 2 => :whatsapp}
    }

    test "finds a keyword's flow only on the flow's own channel" do
      assert Flows.published_keyword_flow_id(@keyword_map, "adopt", :web) == 1
      assert Flows.published_keyword_flow_id(@keyword_map, "adopt", :whatsapp) == nil
      assert Flows.published_keyword_flow_id(@keyword_map, "help", :whatsapp) == 2
      assert Flows.published_keyword_flow_id(@keyword_map, "help", :web) == nil
    end

    # Out of office and the default flow are added as keywords without a row of their own.
    test "treats a flow with no recorded channel as WhatsApp's" do
      assert Flows.published_keyword_flow_id(@keyword_map, "outofoffice", :whatsapp) == 3
      assert Flows.published_keyword_flow_id(@keyword_map, "outofoffice", :web) == nil
    end

    test "is nil for a word that is no flow's keyword" do
      assert Flows.published_keyword_flow_id(@keyword_map, "hello", :web) == nil
      assert Flows.published_keyword_flow_id(@keyword_map, nil, :whatsapp) == nil
    end
  end

  defp clear_flow_cache(flow) do
    keys =
      for status <- ["draft", "published"],
          key <-
            [{:flow_uuid, flow.uuid, status}, {:flow_id, flow.id, status}] ++
              Enum.map(flow.keywords, &{:flow_keyword, &1, status}),
          do: key

    Glific.Caches.remove(flow.organization_id, keys)
  end

  defp set_channel(flow, channel) do
    updated = flow |> Ecto.Changeset.change(channel: channel) |> Repo.update!()
    clear_flow_cache(flow)
    updated
  end

  defp split_by_collection_node do
    exit_uuid = Ecto.UUID.generate()
    other_category_uuid = Ecto.UUID.generate()

    %{
      "uuid" => Ecto.UUID.generate(),
      "actions" => [],
      "exits" => [%{"uuid" => exit_uuid, "destination_uuid" => nil}],
      "router" => %{
        "type" => "switch",
        "operand" => "@contact.groups",
        "cases" => [],
        "categories" => [
          %{"uuid" => other_category_uuid, "name" => "Other", "exit_uuid" => exit_uuid}
        ],
        "default_category_uuid" => other_category_uuid
      }
    }
  end

  defp expected_error(str) do
    errors = [
      "Your flow has dangling nodes",
      "Could not find Contact:",
      "Could not find Group:",
      "The next message after a long wait for time should be a template",
      "Could not find Sub Flow:",
      "Could not parse",
      "\"newcontact\" has already been used as a keyword for a flow",
      "The next message after a long no response should be a template",
      "An Interactive template does not exist",
      "A template could not be found in the flow",
      "Language is a required field",
      "The next node after interactive Node 731b should be wait for response",
      "Node af33 is missing translations in Hindi",
      "Node 3964 is missing translations in Hindi",
      "Node a0f7 is missing translations in Hindi",
      "Node bc66 is missing translations in Hindi",
      "Node cee6 is missing translations in Hindi",
      "is missing template translations in Hindi"
    ]

    Enum.any?(errors, &String.contains?(str, &1))
  end

  test "test validate and response_other on test workflow" do
    SeedsDev.seed_test_flows()

    {:ok, flow} = Repo.fetch_by(Flow, %{name: "Test Workflow"})

    errors =
      Flow.validate_flow(flow.organization_id, "draft", %{id: flow.id})

    assert is_list(errors)

    Enum.each(
      errors,
      fn e -> assert expected_error(elem(e, 1)) end
    )
  end

  test "test not setting other option on test workflow",
       %{organization_id: organization_id} = _attrs do
    SeedsDev.seed_test_flows()

    contact = Fixtures.contact_fixture()

    opts = [
      contact_id: contact.id,
      sender_id: contact.id,
      receiver_id: contact.id,
      flow: :inbound
    ]

    message = Messages.create_temp_message(organization_id, "some random message", opts)

    message_count = Repo.aggregate(Message, :count)

    {:ok, flow} = Repo.fetch_by(Flow, %{name: "Test Workflow"})
    {:ok, flow} = Flows.update_flow(flow, %{respond_other: true})

    {:ok, flow} = Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

    {:ok, context} = FlowContext.seed_context(flow, contact, "published")

    context |> FlowContext.load_context(flow) |> FlowContext.execute([message])
    new_count = Repo.aggregate(Message, :count)

    assert message_count < new_count
    # since we should have recd 2 messages, hello and hello
    assert message_count + 2 == new_count
  end

  test "test executing the new contact workflow and ensuring parent and child are set",
       %{organization_id: organization_id} = _attrs do
    contact = Fixtures.contact_fixture()

    message_count = Repo.aggregate(Message, :count)
    context_count = Repo.aggregate(FlowContext, :count)

    {:ok, flow} = Repo.fetch_by(Flow, %{name: "New Contact Workflow"})
    {:ok, flow} = Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

    {:ok, context} = FlowContext.seed_context(flow, contact, "published")

    {:ok, context, _msgs} =
      context
      |> FlowContext.load_context(flow)
      |> FlowContext.execute([])

    Tesla.Mock.mock(fn
      %{method: :post} ->
        %Tesla.Env{
          status: 200,
          body:
            Jason.encode!(%{
              "status" => "submitted",
              "messageId" => Faker.String.base64(36)
            })
        }
    end)

    state = MessageWorker.load_state(organization_id)

    message = Fixtures.message_fixture(%{body: "👍", sender_id: contact.id})
    MessageWorker.process_message(message, state)

    message = Fixtures.message_fixture(%{body: "2", sender_id: contact.id})
    MessageWorker.process_message(message, state)

    db_context = Repo.get!(FlowContext, context.id)
    assert !is_nil(db_context.results)
    assert !is_nil(db_context.results["child"])

    child_context =
      FlowContext
      |> where([fc], is_nil(fc.completed_at))
      |> where([fc], fc.parent_id == ^context.id)
      |> Repo.one!()

    assert !is_nil(child_context.results)
    assert !is_nil(child_context.results["parent"])

    assert message_count < Repo.aggregate(Message, :count)
    assert context_count < Repo.aggregate(FlowContext, :count)
  end

  test "publishing multiple flow revision of a same flow throws and error",
       %{organization_id: organization_id} = _attrs do
    SeedsDev.seed_test_flows()
    user = Repo.get_current_user()
    name = "Language Workflow"
    {:ok, flow} = Repo.fetch_by(Flow, %{name: name, organization_id: organization_id})
    flow = Repo.preload(flow, [:revisions])

    # should set status of recent flow revision as "published"
    assert {:ok, %Flow{}} = Flows.publish_flow(flow, user.id)

    {:ok, revision} =
      FlowRevision
      |> Repo.fetch_by(%{flow_id: flow.id, revision_number: 0})

    assert revision.status == "published"

    [flow_revision | _tail] =
      FlowRevision
      |> where([fr], fr.flow_id == ^flow.id)
      |> Repo.all()

    assert {:error, %Ecto.Changeset{}} =
             flow_revision
             |> FlowRevision.changeset(%{status: "published", revision_number: 0})
             |> Repo.update()
  end

  test "start_group_flow/4 returns an error when no group IDs are provided", attrs do
    [flow | _tail] = Flows.list_flows(%{filter: attrs})
    default_results = %{key: "value"}

    {:error, message} = Flows.start_group_flow(flow, [], default_results)
    assert message == "Group ID is empty"
  end

  test "copy_flow/2 with valid data makes a copy of a template flow",
       %{organization_id: organization_id} = _attrs do
    user = Repo.get_current_user()
    name = "Language Workflow"

    {:ok, flow} = Repo.fetch_by(Flow, %{name: name, organization_id: organization_id})
    flow = Repo.preload(flow, [:revisions])
    flow = Map.merge(flow, %{is_template: true})

    attrs = %{
      name: "copied flow",
      keywords: ["temp"]
    }

    {:ok, temp_flow} = Flows.copy_flow(flow, attrs)
    assert temp_flow.name == attrs.name
    assert temp_flow.is_template == false
    temp_flow = Repo.preload(temp_flow, [:revisions])
    {:ok, temp_flow} = Flows.publish_flow(temp_flow, user.id)

    {:ok, revision} =
      FlowRevision
      |> Repo.fetch_by(%{flow_id: temp_flow.id, revision_number: 0})

    assert revision.status == "published"

    # check if the keyword is starting a flow
    state = ConsumerFlow.load_state(Fixtures.get_org_id())
    body = hd(attrs.keywords)

    # keep track of current messages
    message_count = Repo.aggregate(Message, :count)

    sender = Fixtures.contact_fixture(%{organization_id: organization_id})

    message =
      Fixtures.message_fixture(%{body: body, sender_id: sender.id})
      |> Repo.preload([:contact])

    ConsumerFlow.process_message({message, state}, message.body)

    new_message_count = Repo.aggregate(Message, :count)
    assert new_message_count > message_count + 1
  end

  test "get_cached_flow/3 should return the skip_validation field in flow cache",
       %{organization_id: organization_id} = _attrs do
    {:ok, flow} =
      @flow_attrs
      |> Map.merge(%{
        organization_id: organization_id,
        skip_validation: true
      })
      |> Flows.create_flow()

    flow = Repo.preload(flow, [:revisions])

    [revision] = flow.revisions

    revision
    |> Ecto.Changeset.change(status: "published")
    |> Repo.update()

    {:ok, loaded_flow} =
      Flows.get_cached_flow(organization_id, {:flow_uuid, flow.uuid, "published"})

    assert loaded_flow.skip_validation == true
  end

  test "publish_flow/1 handles invalid expression errors",
       %{organization_id: organization_id} = _attrs do
    user = Repo.get_current_user()

    SeedsDev.seed_test_flows()

    name = "Invalid expression"
    {:ok, flow} = Repo.fetch_by(Flow, %{name: name, organization_id: organization_id})
    flow = Repo.preload(flow, [:revisions])

    assert {:errors, errors} = Flows.publish_flow(flow, user.id)

    # In this flow there are 3 split-by expressions in which 2 of them are not valid/unsupported
    assert Enum.count(errors, fn error ->
             error.category == "Critical" and String.contains?(error.message, "expression")
           end) == 2

    # Validation errors are reported to the author but do not block publishing:
    # do_publish_flow/2 still runs and stamps the revision with the user.
    {:ok, revision} = Repo.fetch_by(FlowRevision, %{flow_id: flow.id, revision_number: 0})
    assert revision.user_id == user.id
  end

  describe "flows for a contact without a phone" do
    setup %{organization_id: organization_id} do
      %{contact: Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})}
    end

    defp active_flow(organization_id) do
      [flow | _] = Flows.list_flows(%{filter: %{organization_id: organization_id}})
      {:ok, flow} = Flows.update_flow(flow, %{is_active: true})
      flow
    end

    test "a flow started on the web channel runs and replies on the web",
         %{contact: contact, organization_id: organization_id} do
      flow = active_flow(organization_id)
      contact = Fixtures.opt_in_to_web(contact)

      {:ok, _flow} = Flows.start_contact_flow(flow, contact, %{}, :web)

      assert {:ok, %FlowContext{channel: :web}} =
               Repo.fetch_by(FlowContext, %{flow_id: flow.id, contact_id: contact.id})

      replies =
        Message
        |> where([m], m.contact_id == ^contact.id and m.flow == :outbound)
        |> Repo.all()

      assert replies != []
      assert Enum.all?(replies, &(&1.channel == :web and &1.status != :error))
    end

    test "a flow started on WhatsApp stops without sending or touching other contacts",
         %{contact: contact, organization_id: organization_id} do
      flow = active_flow(organization_id)
      opted_out_before = Repo.aggregate(where(Contact, [c], not is_nil(c.optout_time)), :count)

      Flows.start_contact_flow(flow, contact)

      assert {:ok, %FlowContext{}} =
               Repo.fetch_by(FlowContext, %{flow_id: flow.id, contact_id: contact.id})

      assert [] ==
               Message
               |> where([m], m.contact_id == ^contact.id and m.flow == :outbound)
               |> where([m], m.status != :error)
               |> Repo.all()

      assert opted_out_before ==
               Repo.aggregate(where(Contact, [c], not is_nil(c.optout_time)), :count)
    end

    test "a WhatsApp collection flow completes, and sends nothing to the contact without a phone",
         %{contact: contact, organization_id: organization_id} do
      flow = active_flow(organization_id)
      with_phone = Fixtures.contact_fixture(%{organization_id: organization_id})
      group = Fixtures.group_fixture(%{organization_id: organization_id})

      for member <- [contact, with_phone] do
        Groups.create_contact_group(%{
          group_id: group.id,
          contact_id: member.id,
          organization_id: organization_id
        })
      end

      {:ok, _flow} = Flows.start_group_flow(flow, [group.id], %{})
      Broadcast.execute_broadcasts(organization_id)
      Broadcast.execute_broadcasts(organization_id)

      {:ok, broadcast} = Repo.fetch_by(MessageBroadcast, %{group_id: group.id, flow_id: flow.id})

      statuses =
        MessageBroadcastContact
        |> where([mbc], mbc.message_broadcast_id == ^broadcast.id)
        |> select([mbc], {mbc.contact_id, mbc.status})
        |> Repo.all()
        |> Map.new()

      assert statuses[with_phone.id] == "processed"
      assert statuses[contact.id] == "processed"
      assert broadcast.completed_at != nil

      assert [] ==
               Message
               |> where([m], m.contact_id == ^contact.id and m.flow == :outbound)
               |> where([m], m.status != :error)
               |> Repo.all()
    end
  end
end
