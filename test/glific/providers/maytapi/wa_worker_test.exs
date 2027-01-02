defmodule Glific.Providers.Maytapi.WAWorkerTest do
  use Glific.DataCase, async: false

  alias Glific.{
    Communications.GroupMessage,
    Fixtures,
    Groups.ContactWAGroup,
    Groups.ContactWAGroups,
    Groups.WAGroup,
    Groups.WAGroups,
    Groups.WAGroupsCollection,
    Groups.WaGroupsCollections,
    Partners,
    Providers.Maytapi.WAWorker,
    Repo,
    Seeds.SeedsDev,
    WAGroup.WAManagedPhone,
    WAGroup.WAMessage,
    WAManagedPhones,
    WAMessages
  }

  setup do
    organization = SeedsDev.seed_organizations()
    Fixtures.wa_managed_phone_fixture(%{organization_id: organization.id})

    Partners.create_credential(%{
      organization_id: organization.id,
      shortcode: "maytapi",
      keys: %{},
      secrets: %{
        "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
        "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
      },
      is_active: true
    })

    %{organization_id: organization.id}
  end

  @active_phones ~s([{"id":242,"number":"9829627508","status":"active","type":"whatsapp","name":""}])
  @groups_body ~s({"count":1,"data":[{"admins":["917834811115@c.us"],"config":{"disappear":false,"edit":"all","send":"all"},"id":"120363213149844251@g.us","name":"Expenses","participants":["917834811115@c.us"]}],"limit":500,"success":true,"total":1})

  describe "perform_periodic/1" do
    test "syncs groups and returns :ok on success (contact_sync succeeds)",
         %{organization_id: organization_id} do
      Tesla.Mock.mock(fn
        %{url: "https://api.maytapi.com/api/3fa22108-f464-41e5-81d9-d8a298854430/listPhones"} ->
          %Tesla.Env{status: 200, body: @active_phones}

        _env ->
          %Tesla.Env{status: 200, body: @groups_body}
      end)

      assert :ok = WAWorker.perform_periodic(organization_id)
      assert {:ok, _group} = Repo.fetch_by(WAGroup, %{label: "Expenses"})
    end

    test "returns :ok without crashing when the sync can't reach maytapi (contact_sync fails)",
         %{organization_id: organization_id} do
      # listPhones reports failure, so fetch_wa_managed_phones -> sync_wa_groups
      # returns {:error, _}. The cron must still complete cleanly — the failure
      # is surfaced via the contact_sync action counter, not a raised error.
      Tesla.Mock.mock(fn _env ->
        %Tesla.Env{status: 200, body: ~s({"success":false,"message":"instance not found"})}
      end)

      assert :ok = WAWorker.perform_periodic(organization_id)
      assert {:error, _reason} = Repo.fetch_by(WAGroup, %{label: "Expenses"})
    end
  end

  describe "perform/1 after the credential is saved" do
    @product_id "3fa22108-f464-41e5-81d9-d8a298854430"
    @shared_group "120363213149844251@g.us"

    setup %{organization_id: organization_id} do
      {:ok, phone} = Repo.fetch_by(WAManagedPhone, %{organization_id: organization_id})
      %{phone: phone, job: credential_job(organization_id)}
    end

    test "keeps groups, collections and messages when only the token changed", attrs do
      data = group_with_data(attrs, @shared_group)
      mock_maytapi([{242, attrs.phone.phone}], %{242 => [@shared_group]})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)

      assert_kept(data, attrs.phone.id)
      assert Repo.get(WAManagedPhone, attrs.phone.id).product_id == @product_id
    end

    test "reuses a number that moved to another Maytapi product", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)
      mock_maytapi([{901, attrs.phone.phone}], %{901 => [@shared_group]})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)

      assert_kept(data, attrs.phone.id)
      phone = Repo.get(WAManagedPhone, attrs.phone.id)
      assert {phone.phone_id, phone.product_id} == {901, @product_id}
    end

    test "removes only stale phones and hands shared groups over", attrs do
      set_product(attrs.phone, "old-product")
      shared = group_with_data(attrs, @shared_group)
      stale_only = group_with_data(attrs, "stale-only@g.us")
      mock_maytapi([{902, "918888888888"}], %{902 => [@shared_group]})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)

      {:ok, new_phone} = Repo.fetch_by(WAManagedPhone, %{phone: "918888888888"})
      refute Repo.get(WAManagedPhone, attrs.phone.id)
      assert_kept(shared, new_phone.id)
      refute Repo.get(WAGroup, stale_only.group.id)
      assert WAGroups.next_active_member(shared.group.id).id == new_phone.id

      contact = Fixtures.contact_fixture(%{organization_id: attrs.organization_id})

      assert {:ok, _membership} =
               ContactWAGroups.create_contact_wa_group(%{
                 organization_id: attrs.organization_id,
                 wa_group_id: shared.group.id,
                 contact_id: contact.id
               })

      Tesla.Mock.mock(fn %{url: url, method: :post} ->
        assert String.ends_with?(url, "/902/group/remove")
        %Tesla.Env{status: 200, body: ~s({"success":true})}
      end)

      assert %{number_deleted: 1} =
               ContactWAGroups.update_contact_wa_groups(%{
                 organization_id: attrs.organization_id,
                 wa_group_id: shared.group.id,
                 add_wa_contact_ids: [],
                 delete_wa_contact_ids: [contact.id]
               })
    end

    test "handover keeps an existing primary on a remaining phone", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)

      phones =
        Enum.map([{902, "918888888888"}, {903, "919999999999"}], fn {phone_id, number} ->
          phone =
            Fixtures.wa_managed_phone_fixture(%{
              organization_id: attrs.organization_id,
              phone: number,
              phone_id: phone_id,
              product_id: @product_id
            })

          Fixtures.wa_group_phone_fixture(%{
            organization_id: attrs.organization_id,
            wa_group_id: data.group.id,
            wa_managed_phone_id: phone.id,
            is_active: true,
            is_primary: false
          })

          phone
        end)

      [first_phone, primary_phone] = phones
      assert {:ok, _promotion} = WAGroups.set_primary_phone(data.group.id, primary_phone.id)

      assert :ok =
               WAManagedPhones.delete_stale_wa_managed_phones(attrs.organization_id, @product_id)

      refute Repo.get(WAManagedPhone, attrs.phone.id)
      assert_kept(data, first_phone.id)
      assert WAGroups.primary_phone(data.group.id).id == primary_phone.id
    end

    test "deletes nothing when Maytapi rejects the credential", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)

      Tesla.Mock.mock(fn _env ->
        %Tesla.Env{status: 200, body: ~s({"success":false,"message":"invalid token"})}
      end)

      WAWorker.perform(attrs.job)

      assert_kept(data, attrs.phone.id)
    end

    test "keeps stale phone data when a listed phone has no matching number", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)
      mock_maytapi([{901, nil}, {902, "918888888888"}], %{902 => []})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)
      assert Repo.get_by!(WAManagedPhone, phone_id: 902).product_id == @product_id
    end

    test "keeps stale phone data when a moved number cannot be reconciled", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)

      mock_maytapi([{"invalid-id", attrs.phone.phone}, {902, "918888888888"}], %{902 => []})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)
      assert Repo.get_by!(WAManagedPhone, phone_id: 902).product_id == @product_id
    end

    test "does not write phones from a list fetched before the product switched", attrs do
      set_product(attrs.phone, @product_id)
      data = group_with_data(attrs, @shared_group)

      {:ok, credential} =
        Partners.get_credential(%{organization_id: attrs.organization_id, shortcode: "maytapi"})

      on_phones = fn ->
        assert {:ok, _credential} =
                 Partners.update_credential(credential, %{
                   secrets: Map.put(credential.secrets, "product_id", "new-product")
                 })

        attrs.phone
        |> Ecto.Changeset.change(phone_id: 901, product_id: "new-product")
        |> Repo.update!()
      end

      mock_maytapi([{242, attrs.phone.phone}], %{242 => []}, fn -> :ok end, on_phones)

      assert :ok = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)
      phone = Repo.get!(WAManagedPhone, attrs.phone.id)
      assert {phone.phone_id, phone.product_id} == {901, "new-product"}
    end

    test "keeps stale phones when some groups could not be fetched", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)
      mock_maytapi([{902, "918888888888"}], %{})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)

      assert_kept(data, attrs.phone.id)
    end

    test "keeps groups when the Maytapi product changes during sync", attrs do
      set_product(attrs.phone, @product_id)
      data = group_with_data(attrs, @shared_group)

      {:ok, credential} =
        Partners.get_credential(%{organization_id: attrs.organization_id, shortcode: "maytapi"})

      mock_maytapi([{242, attrs.phone.phone}], %{242 => [@shared_group]}, fn ->
        assert {:ok, _credential} =
                 Partners.update_credential(credential, %{
                   secrets: Map.put(credential.secrets, "product_id", "new-product")
                 })
      end)

      assert :ok = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)
    end

    test "an older group response cannot erase a new product's membership", attrs do
      set_product(attrs.phone, @product_id)
      data = group_with_data(attrs, @shared_group)

      new_phone =
        Fixtures.wa_managed_phone_fixture(%{
          organization_id: attrs.organization_id,
          phone: "918888888888",
          phone_id: 902,
          product_id: "new-product"
        })

      {:ok, credential} =
        Partners.get_credential(%{organization_id: attrs.organization_id, shortcode: "maytapi"})

      mock_maytapi([{242, attrs.phone.phone}], %{242 => [@shared_group]}, fn ->
        assert {:ok, _credential} =
                 Partners.update_credential(credential, %{
                   secrets: Map.put(credential.secrets, "product_id", "new-product")
                 })

        assert :ok =
                 WAGroups.sync_wa_group_phones(
                   [%{bsp_id: @shared_group, participants: ["#{new_phone.phone}@c.us"]}],
                   new_phone
                 )
      end)

      assert :ok = WAWorker.perform(attrs.job)

      assert :ok =
               WAManagedPhones.delete_stale_wa_managed_phones(
                 attrs.organization_id,
                 "new-product"
               )

      refute Repo.get(WAManagedPhone, attrs.phone.id)
      assert_kept(data, new_phone.id)
    end

    test "continues group sync after a participant contact is created during lookup", attrs do
      participant = "919191919191"
      id = make_ref()
      event = Keyword.fetch!(Repo.config(), :telemetry_prefix) ++ [:query]
      owner = self()

      # Insert the competing contact after the sender lookup returned no rows.
      assert :ok =
               :telemetry.attach(
                 id,
                 event,
                 fn _, _, metadata, _ ->
                   if self() == owner and Process.get(id) != true and
                        participant in (metadata.cast_params || metadata.params || []) and
                        String.starts_with?(metadata.query, "SELECT") and
                        String.contains?(metadata.query, "contact_identities") do
                     Process.put(id, true)

                     contact =
                       Fixtures.contact_fixture(%{
                         organization_id: attrs.organization_id,
                         phone: participant
                       })

                     send(owner, {:created_competing_contact, contact.id})
                   end
                 end,
                 nil
               )

      on_exit(fn -> :telemetry.detach(id) end)

      mock_maytapi(
        [{242, attrs.phone.phone}, {902, "918888888888"}],
        %{242 => [@shared_group], 902 => ["second-group@g.us"]},
        fn -> :ok end,
        fn -> :ok end,
        ["#{participant}@c.us", "#{attrs.phone.phone}@c.us", "918888888888@c.us"]
      )

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert_received {:created_competing_contact, contact_id}
      assert %{id: group_id} = WAGroups.fetch_oldest_wa_group(@shared_group)
      assert Repo.get_by!(ContactWAGroup, wa_group_id: group_id, contact_id: contact_id)
      assert WAGroups.fetch_oldest_wa_group("second-group@g.us")
    end

    test "keeps a stale phone whose shared group can't be handed over", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)

      new_phone =
        Fixtures.wa_managed_phone_fixture(%{
          organization_id: attrs.organization_id,
          phone: "918888888888",
          phone_id: 902,
          product_id: @product_id
        })

      # Legacy duplicate: the same WhatsApp group, stored once per phone.
      Fixtures.wa_group_fixture(%{
        organization_id: attrs.organization_id,
        wa_managed_phone_id: new_phone.id,
        bsp_id: @shared_group
      })

      mock_maytapi(
        [{902, new_phone.phone}],
        %{902 => [@shared_group]},
        fn -> :ok end,
        fn -> :ok end,
        ["#{attrs.phone.phone}@c.us", "#{new_phone.phone}@c.us"]
      )

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)

      assert_inbound_stored(attrs.organization_id, new_phone)
    end

    test "keeps history on a newer duplicate owned by a stale phone", attrs do
      set_product(attrs.phone, "old-product")

      current_phone =
        Fixtures.wa_managed_phone_fixture(%{
          organization_id: attrs.organization_id,
          phone: "918888888888",
          phone_id: 902,
          product_id: @product_id
        })

      older =
        Fixtures.wa_group_with_primary_fixture(%{
          organization_id: attrs.organization_id,
          wa_managed_phone_id: current_phone.id,
          bsp_id: @shared_group
        })

      newer = group_with_data(attrs, @shared_group)
      assert WAGroups.fetch_oldest_wa_group(@shared_group).id == older.id
      mock_maytapi([{902, current_phone.phone}], %{902 => [@shared_group]})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert Repo.get(WAManagedPhone, attrs.phone.id)
      assert_kept(newer, attrs.phone.id)
    end

    test "keeps a newer duplicate when the older row is handed over during cleanup", attrs do
      set_product(attrs.phone, "old-product")

      older =
        Fixtures.wa_group_with_primary_fixture(%{
          organization_id: attrs.organization_id,
          wa_managed_phone_id: attrs.phone.id,
          bsp_id: @shared_group
        })

      second_stale =
        Fixtures.wa_managed_phone_fixture(%{
          organization_id: attrs.organization_id,
          phone: "917777777777",
          phone_id: 903,
          product_id: "old-product"
        })

      newer = group_with_data(%{attrs | phone: second_stale}, @shared_group)
      assert WAGroups.fetch_oldest_wa_group(@shared_group).id == older.id
      mock_maytapi([{902, "918888888888"}], %{902 => [@shared_group]})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      current_phone = Repo.get_by!(WAManagedPhone, phone_id: 902)
      assert Repo.get!(WAGroup, older.id).wa_managed_phone_id == current_phone.id
      refute Repo.get(WAManagedPhone, attrs.phone.id)
      assert Repo.get(WAManagedPhone, second_stale.id)
      assert_kept(newer, second_stale.id)
    end

    test "repairs primary routing when an incomplete sync retains the old owner", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)
      receiver = "918888888888"

      mock_maytapi(
        [{902, receiver}, {903, "917777777777"}],
        %{902 => [@shared_group]},
        fn -> :ok end,
        fn -> :ok end,
        ["#{attrs.phone.phone}@c.us", "#{receiver}@c.us"]
      )

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)
      assert_inbound_stored(attrs.organization_id, Repo.get_by!(WAManagedPhone, phone: receiver))
    end

    test "repairs a known active member when all group fetches fail", attrs do
      set_product(attrs.phone, "old-product")
      data = group_with_data(attrs, @shared_group)

      receiver =
        Fixtures.wa_managed_phone_fixture(%{
          organization_id: attrs.organization_id,
          phone: "918888888888",
          phone_id: 902,
          product_id: @product_id
        })

      Fixtures.wa_group_phone_fixture(%{
        organization_id: attrs.organization_id,
        wa_group_id: data.group.id,
        wa_managed_phone_id: receiver.id,
        is_active: true,
        is_primary: false
      })

      mock_maytapi([{902, receiver.phone}], %{})

      assert {:ok, _notification} = WAWorker.perform(attrs.job)
      assert_kept(data, attrs.phone.id)
      assert_inbound_stored(attrs.organization_id, receiver)
    end
  end

  defp assert_inbound_stored(organization_id, phone) do
    assert %WAGroup{id: group_id} = WAGroups.fetch_oldest_wa_group(@shared_group)
    assert %WAManagedPhone{id: primary_id} = WAGroups.primary_phone(group_id)
    assert primary_id == phone.id

    bsp_id = Ecto.UUID.generate()

    assert :ok =
             GroupMessage.receive_message(%{
               organization_id: organization_id,
               receiver: phone.phone,
               sender: %{phone: "919191919191", name: "Participant"},
               wa_group_bsp_id: @shared_group,
               group_name: nil,
               is_dm: false,
               bsp_id: bsp_id,
               body: "New product inbound"
             })

    assert Repo.get_by!(WAMessage, bsp_id: bsp_id).wa_managed_phone_id == phone.id
  end

  defp credential_job(organization_id),
    do: %Oban.Job{args: %{"organization_id" => organization_id, "update_credential" => true}}

  defp set_product(phone, product_id),
    do: phone |> Ecto.Changeset.change(product_id: product_id) |> Repo.update!()

  # A group on the given phone that is in a collection and has a message.
  defp group_with_data(%{organization_id: organization_id, phone: phone}, bsp_id) do
    group =
      Fixtures.wa_group_with_primary_fixture(%{
        organization_id: organization_id,
        wa_managed_phone_id: phone.id,
        bsp_id: bsp_id
      })

    collection =
      Fixtures.group_fixture(%{organization_id: organization_id, label: bsp_id, group_type: "WA"})

    {:ok, link} =
      WaGroupsCollections.create_wa_groups_collection(%{
        group_id: collection.id,
        wa_group_id: group.id,
        organization_id: organization_id
      })

    {:ok, message} =
      WAMessages.create_message(%{
        organization_id: organization_id,
        wa_group_id: group.id,
        wa_managed_phone_id: phone.id,
        contact_id: phone.contact_id,
        body: "Stored group history",
        flow: :inbound,
        type: :text,
        bsp_id: Ecto.UUID.generate(),
        bsp_status: :delivered
      })

    %{group: group, link: link, message: message}
  end

  defp assert_kept(%{group: group, link: link, message: message}, phone_id) do
    assert Repo.get(WAGroup, group.id).wa_managed_phone_id == phone_id
    assert Repo.get(WAGroupsCollection, link.id)
    assert Repo.get(WAMessage, message.id).wa_managed_phone_id == phone_id
  end

  # `phones` is a list of {phone_id, number}. getGroups fails for a phone_id
  # that isn't in `groups`.
  defp mock_maytapi(
         phones,
         groups,
         on_groups \\ fn -> :ok end,
         on_phones \\ fn -> :ok end,
         participants \\ nil
       ) do
    list_phones =
      Enum.map(phones, fn {id, number} ->
        %{
          "id" => id,
          "number" => number,
          "status" => if(is_nil(number), do: "idle", else: "active"),
          "type" => "whatsapp",
          "name" => ""
        }
      end)

    numbers = for {_id, number} <- phones, is_binary(number), do: "#{number}@c.us"

    Tesla.Mock.mock(fn env ->
      case env.url |> String.split("/") |> Enum.take(-2) do
        [_product_id, "listPhones"] ->
          on_phones.()
          %Tesla.Env{status: 200, body: Jason.encode!(list_phones)}

        [phone_id, "getGroups"] ->
          on_groups.()
          get_groups_response(groups[String.to_integer(phone_id)], participants || numbers)

        [_product_id, "setWebhook"] ->
          %Tesla.Env{status: 200, body: ~s({"success": true})}
      end
    end)
  end

  defp get_groups_response(nil, _numbers), do: %Tesla.Env{status: 500, body: "error"}

  defp get_groups_response(bsp_ids, numbers) do
    groups =
      Enum.map(bsp_ids, fn bsp_id ->
        %{"id" => bsp_id, "name" => "some label", "admins" => [], "participants" => numbers}
      end)

    %Tesla.Env{status: 200, body: Jason.encode!(%{"success" => true, "data" => groups})}
  end
end
