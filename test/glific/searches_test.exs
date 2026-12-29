defmodule Glific.SearchesTest do
  use Glific.DataCase

  alias Glific.{
    Contacts,
    Fixtures,
    Searches
  }

  describe "searches" do
    alias Glific.Searches.SavedSearch

    @valid_attrs %{args: %{}, label: "some label", shortcode: "short"}
    @update_attrs %{args: %{}, label: "some updated label", shortcode: "code"}
    # no shortcode
    @invalid_attrs %{args: nil, label: "fsdf"}
    # no label
    @invalid_attrs_1 %{args: nil, shortcode: "fsdf"}

    def saved_search_fixture(attrs) do
      {:ok, saved_search} =
        attrs
        |> Enum.into(@valid_attrs)
        |> Searches.create_saved_search()

      saved_search
    end

    test "list_saved_searches/1 returns all searches", attrs do
      saved_search = saved_search_fixture(attrs)
      assert saved_search in Searches.list_saved_searches(%{filter: attrs})
    end

    test "list_saved_searches/1 returns all searches where is_reserved is false", attrs do
      saved_search = saved_search_fixture(attrs)
      assert saved_search in Searches.list_saved_searches(%{filter: %{is_reserved: false}})
    end

    test "count_saved_searches/1 returns count of all saved_searches",
         %{organization_id: organization_id} = attrs do
      saved_searches_count = Searches.count_saved_searches(%{filter: attrs})

      saved_search_fixture(attrs)
      assert Searches.count_saved_searches(%{filter: attrs}) == saved_searches_count + 1

      assert Searches.count_saved_searches(%{
               filter: %{
                 label: "Conversations read but not replied",
                 organization_id: organization_id
               }
             }) == 1
    end

    test "get_saved_search!/1 returns the search with given id", attrs do
      saved_search = saved_search_fixture(attrs)
      assert Searches.get_saved_search!(saved_search.id) == saved_search
    end

    test "create_saved_search/1 with valid data creates a search", attrs do
      assert {:ok, %SavedSearch{} = saved_search} =
               Searches.create_saved_search(Map.merge(attrs, @valid_attrs))

      assert saved_search.args == %{}
      assert saved_search.label == "some label"
    end

    test "create_saved_search/1 with invalid data returns error changeset", attrs do
      assert {:error, %Ecto.Changeset{}} =
               Searches.create_saved_search(Map.merge(attrs, @invalid_attrs))

      assert {:error, %Ecto.Changeset{}} =
               Searches.create_saved_search(Map.merge(attrs, @invalid_attrs_1))
    end

    test "update_saved_search/2 with valid data updates the saved search", attrs do
      saved_search = saved_search_fixture(attrs)

      assert {:ok, %SavedSearch{} = saved_search} =
               Searches.update_saved_search(saved_search, @update_attrs)

      assert saved_search.args == %{}
      assert saved_search.label == "some updated label"
    end

    test "update_saved_search/2 with invalid data returns error changeset", attrs do
      saved_search = saved_search_fixture(attrs)

      assert {:error, %Ecto.Changeset{}} =
               Searches.update_saved_search(saved_search, @invalid_attrs)

      assert saved_search == Searches.get_saved_search!(saved_search.id)
    end

    test "delete_saved_search/1 deletes the saved search", attrs do
      saved_search = saved_search_fixture(attrs)
      assert {:ok, %SavedSearch{}} = Searches.delete_saved_search(saved_search)
      assert_raise Ecto.NoResultsError, fn -> Searches.get_saved_search!(saved_search.id) end
    end

    test "change_saved_search/1 returns a saved search changeset", attrs do
      saved_search = saved_search_fixture(attrs)
      assert %Ecto.Changeset{} = Searches.change_saved_search(saved_search)
    end

    test "search_multi/2 returns the search result and exclude when contact is blocked", attrs do
      message = Fixtures.message_fixture(attrs)

      args = %{
        contact_opts: %{limit: 25, offset: 0},
        message_opts: %{limit: 20, offset: 0}
      }

      search = Searches.search_multi(message.body, args)
      message_count = search.messages |> length()
      assert message_count > 0

      Contacts.get_contact!(message.sender_id)
      |> Contacts.update_contact(%{status: :blocked})

      search_after_block = Searches.search_multi(message.body, args)
      new_message_count = search_after_block.messages |> length()
      assert message_count > new_message_count
    end

    test "search_multi/2 finds a contact once, without joining its messages", attrs do
      contact = Fixtures.contact_fixture(Map.put(attrs, :name, "Searchable Learner"))

      for _n <- 1..3,
          do: Fixtures.message_fixture(Map.merge(attrs, %{sender_id: contact.id, body: "hello"}))

      test_pid = self()
      handler = "search-contacts-sql-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:glific, :repo, :query],
        fn _event, _measurements, %{query: sql, source: source}, _config ->
          if source == "contacts", do: send(test_pid, {:contacts_sql, sql})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Two filter keys used to add a messages join to the contact search.
      args = %{
        filter: %{term: "Searchable", include_groups: []},
        contact_opts: %{limit: 25, offset: 0},
        message_opts: %{limit: 20, offset: 0}
      }

      search = Searches.search_multi("Searchable", args)

      assert [found] = Enum.filter(search.contacts, &(&1.id == contact.id))
      assert found.name == "Searchable Learner"

      assert_received {:contacts_sql, sql}
      refute sql =~ ~s(JOIN "messages")
    end

    test "wa_search_multi/2 returns the search result", attrs do
      Fixtures.wa_managed_phone_fixture(attrs)
      wa_message = Fixtures.wa_message_fixture(attrs)

      args = %{
        wa_message_opts: %{limit: 25, offset: 0},
        wa_group_opts: %{limit: 20, offset: 0}
      }

      search = Searches.wa_search_multi(wa_message.body, args)
      message_count = search.wa_messages |> length()
      assert message_count == 0

      wa_group =
        attrs
        |> Map.put(:label, "wa group")
        |> Map.put(:wa_managed_phone_id, wa_message.wa_managed_phone_id)
        |> Fixtures.wa_group_fixture()

      _wa_message_2 =
        Map.put(attrs, :wa_group_id, wa_group.id)
        |> Map.put(:body, "wa group")
        |> Fixtures.wa_message_fixture()

      search = Searches.wa_search_multi(wa_group.label, args)
      wa_group_count = search.wa_groups |> length()
      assert wa_group_count == 1
    end
  end

  describe "search/2 filtered by channel" do
    setup %{organization_id: organization_id} do
      web_channel_contact = Fixtures.contact_fixture(%{organization_id: organization_id})
      whatsapp_contact = Fixtures.contact_fixture(%{organization_id: organization_id})

      # `create_message/1` derives `contact_id` from the flow direction, so an inbound message's
      # contact is its *sender* — set that, not the receiver, or the conversation lands on the
      # fixture-generated counterpart contact instead.
      Fixtures.message_fixture(%{
        organization_id: organization_id,
        sender_id: web_channel_contact.id,
        channel: :web,
        body: "sent from a browser"
      })

      Fixtures.message_fixture(%{
        organization_id: organization_id,
        sender_id: whatsapp_contact.id,
        body: "sent over whatsapp"
      })

      %{web_channel_contact: web_channel_contact, whatsapp_contact: whatsapp_contact}
    end

    defp search_contact_ids(organization_id, filter) do
      %{
        filter: Map.put(filter, :organization_id, organization_id),
        contact_opts: %{limit: 50, offset: 0},
        message_opts: %{limit: 10, offset: 0}
      }
      |> Searches.search(false)
      |> Enum.map(& &1.contact.id)
    end

    test "returns only contacts with a message on that channel", %{
      organization_id: organization_id,
      web_channel_contact: web_channel_contact,
      whatsapp_contact: whatsapp_contact
    } do
      web_results = search_contact_ids(organization_id, %{channel: :web})

      assert web_channel_contact.id in web_results
      refute whatsapp_contact.id in web_results

      whatsapp_results = search_contact_ids(organization_id, %{channel: :whatsapp})

      assert whatsapp_contact.id in whatsapp_results
      refute web_channel_contact.id in whatsapp_results
    end

    test "returns both when no channel is given", %{
      organization_id: organization_id,
      web_channel_contact: web_channel_contact,
      whatsapp_contact: whatsapp_contact
    } do
      results = search_contact_ids(organization_id, %{term: ""})

      assert web_channel_contact.id in results
      assert whatsapp_contact.id in results
    end
  end

  describe "minimum search term length" do
    setup %{organization_id: organization_id} do
      contact =
        Fixtures.contact_fixture(%{
          organization_id: organization_id,
          name: "Xyzzy Learner",
          phone: "919988776655"
        })

      message =
        Fixtures.message_fixture(%{
          organization_id: organization_id,
          sender_id: contact.id,
          body: "xyzzy unique message",
          flow_label: "xyzzy_flow_label"
        })

      %{contact: contact, message: message}
    end

    defp with_ilike_telemetry(fun) do
      test_pid = self()
      handler = "search-ilike-sql-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:glific, :repo, :query],
        fn _event, _measurements, %{query: sql, source: source}, _config ->
          if source in ["contacts", "messages"] and sql =~ ~r/\bILIKE\b/i do
            send(test_pid, {:ilike_sql, source, sql})
          end
        end,
        nil
      )

      try do
        result = fun.()
        {result, drain_ilike_messages([])}
      after
        :telemetry.detach(handler)
      end
    end

    defp drain_ilike_messages(acc) do
      receive do
        {:ilike_sql, source, sql} -> drain_ilike_messages([{source, sql} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "classify_term/1 handles nil, blank, short, and valid trimmed terms" do
      assert Searches.classify_term(nil) == :empty
      assert Searches.classify_term("") == :empty
      assert Searches.classify_term("   ") == :empty
      assert Searches.classify_term("x") == :too_short
      assert Searches.classify_term("xy") == :too_short
      assert Searches.classify_term("  xy  ") == :too_short
      assert Searches.classify_term("xyz") == {:ok, "xyz"}
      assert Searches.classify_term("  xyz  ") == {:ok, "xyz"}
    end

    test "search_multi/2 skips ILIKE queries for 1- or 2-char terms and searches on 3+ chars", %{
      contact: contact,
      message: message
    } do
      args = %{
        contact_opts: %{limit: 25, offset: 0},
        message_opts: %{limit: 20, offset: 0}
      }

      for short_term <- ["x", "xy", " xy "] do
        {result, ilike_queries} =
          with_ilike_telemetry(fn -> Searches.search_multi(short_term, args) end)

        assert result.contacts == []
        assert result.messages == []
        assert result.labels == []
        assert ilike_queries == []
      end

      for valid_term <- ["xyz", "  xyz  "] do
        result = Searches.search_multi(valid_term, args)

        assert Enum.any?(result.contacts, &(&1.id == contact.id))
        assert Enum.any?(result.messages, &(&1.id == message.id))
        assert Enum.any?(result.labels, &(&1.id == message.id))
      end

      empty_result = Searches.search_multi("", args)
      assert empty_result.contacts != []
      assert empty_result.messages != []
    end

    test "search/2 skips ILIKE for 1- or 2-char terms and preserves empty and 3+ char search",
         %{organization_id: organization_id, contact: contact} do
      base_args = fn term ->
        %{
          filter: %{organization_id: organization_id, term: term},
          contact_opts: %{limit: 50, offset: 0},
          message_opts: %{limit: 10, offset: 0}
        }
      end

      for short_term <- ["x", "xy", " xy "] do
        {results, ilike_queries} =
          with_ilike_telemetry(fn -> Searches.search(base_args.(short_term), false) end)

        assert results == []
        assert ilike_queries == []

        {count, count_ilike_queries} =
          with_ilike_telemetry(fn -> Searches.search(base_args.(short_term), true) end)

        assert count == 0
        assert count_ilike_queries == []
      end

      for valid_term <- ["xyz", "  xyz  "] do
        results = Searches.search(base_args.(valid_term), false)
        assert Enum.any?(results, &(&1.contact.id == contact.id))
        assert Searches.search(base_args.(valid_term), true) >= 1
      end

      for empty_term <- ["", "   "] do
        results = Searches.search(base_args.(empty_term), false)
        assert Enum.any?(results, &(&1.contact.id == contact.id))
      end
    end
  end
end
