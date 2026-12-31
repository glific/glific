defmodule Glific.Groups.ContactWAGroupsTest do
  use Glific.DataCase

  alias Glific.{
    Fixtures,
    Groups.ContactWAGroup,
    Groups.ContactWAGroups,
    Partners,
    Repo,
    Seeds.SeedsDev
  }

  @generic_error "WhatsApp couldn't complete this action right now. Please try again in a moment."
  @cannot_add_message "These people could not be added to your group. The numbers may be invalid or they may not allow being added to groups."

  setup do
    organization = SeedsDev.seed_organizations()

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

    wa_managed_phone = Fixtures.wa_managed_phone_fixture(%{organization_id: organization.id})

    wa_group =
      Fixtures.wa_group_fixture(%{
        organization_id: organization.id,
        wa_managed_phone_id: wa_managed_phone.id
      })

    %{organization_id: organization.id, wa_managed_phone: wa_managed_phone, wa_group: wa_group}
  end

  defp mock_success do
    Tesla.Mock.mock(fn %{method: :post, url: url, body: body} ->
      response =
        if String.contains?(url, "group/add") do
          participants =
            body
            |> Jason.decode!()
            |> Map.get("number", [])
            |> Enum.map(&"#{&1}@c.us")

          %{"success" => true, "data" => %{"participants" => participants}}
        else
          %{"success" => true}
        end

      {:ok, %Tesla.Env{status: 200, body: Jason.encode!(response)}}
    end)
  end

  describe "add_members/3" do
    test "adds members by phone (creating the contact)", %{
      wa_group: wa_group,
      wa_managed_phone: phone,
      organization_id: org_id
    } do
      mock_success()
      add_phone = "919900112233"

      assert {:ok, %{added: 1, failed: %{}}} =
               ContactWAGroups.add_members(wa_group, phone.id, [add_phone])

      assert {:ok, contact} =
               Glific.Repo.fetch_by(Glific.Contacts.Contact, %{
                 phone: add_phone,
                 organization_id: org_id
               })

      assert Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id, contact_id: contact.id})
    end

    test "is a no-op when no phones are given", %{wa_group: wa_group, wa_managed_phone: phone} do
      assert {:ok, %{added: 0, failed: %{}}} =
               ContactWAGroups.add_members(wa_group, phone.id, [])
    end

    test "returns an error when the acting phone is not found", %{wa_group: wa_group} do
      assert {:error, "Acting phone not found in this organization" <> _} =
               ContactWAGroups.add_members(wa_group, 0, ["919900112233"])
    end

    test "records the failed number (not a hard error) when an add fails on Maytapi", %{
      wa_group: wa_group,
      wa_managed_phone: phone
    } do
      Tesla.Mock.mock(fn %{method: :post} ->
        {:ok,
         %Tesla.Env{
           status: 200,
           body: Jason.encode!(%{"success" => false, "message" => "ADD_FAILED"})
         }}
      end)

      # a bad number fails only itself: it lands in `failed` (with a user-facing
      # message), the call still succeeds
      assert {:ok, %{added: 0, failed: %{"919900112233" => @generic_error}}} =
               ContactWAGroups.add_members(wa_group, phone.id, ["919900112233"])

      refute Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id})
    end

    test "adds the good numbers and records only the bad one when a batch is mixed", %{
      wa_group: wa_group,
      wa_managed_phone: phone,
      organization_id: org_id
    } do
      # one number is rejected by Maytapi, the other succeeds — each is its own call
      Tesla.Mock.mock(fn %{method: :post, body: body} ->
        rejected? = String.contains?(body, "919900110000")

        response =
          if rejected?,
            do: %{"success" => false, "message" => "NOT_ON_WHATSAPP"},
            else: %{"success" => true, "data" => %{"participants" => ["919900112233@c.us"]}}

        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(response)}}
      end)

      assert {:ok, %{added: 1, failed: %{"919900110000" => "This number isn't on WhatsApp."}}} =
               ContactWAGroups.add_members(wa_group, phone.id, ["919900112233", "919900110000"])

      # the good number got a contact + membership; the bad one did not
      assert {:ok, good} =
               Glific.Repo.fetch_by(Glific.Contacts.Contact, %{
                 phone: "919900112233",
                 organization_id: org_id
               })

      assert Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id, contact_id: good.id})
      assert {:error, _} = Glific.Repo.fetch_by(Glific.Contacts.Contact, %{phone: "919900110000"})
    end

    test "adds member when Maytapi responds with data: true", %{
      wa_group: wa_group,
      wa_managed_phone: phone,
      organization_id: organization_id
    } do
      Tesla.Mock.mock(fn %{method: :post} ->
        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{"success" => true, "data" => true})}}
      end)

      add_phone = "919900112233"

      assert {:ok, %{added: 1, failed: %{}}} =
               ContactWAGroups.add_members(wa_group, phone.id, [add_phone])

      assert {:ok, contact} =
               Glific.Repo.fetch_by(Glific.Contacts.Contact, %{
                 phone: add_phone,
                 organization_id: organization_id
               })

      assert Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id, contact_id: contact.id})
    end

    test "records failure from data.cannotAdd without creating a contacts_wa_groups row", %{
      wa_group: wa_group,
      wa_managed_phone: phone
    } do
      Tesla.Mock.mock(fn %{method: :post} ->
        {:ok,
         %Tesla.Env{
           status: 200,
           body:
             Jason.encode!(%{
               "success" => true,
               "data" => %{
                 "cannotAdd" => %{
                   "cannotAdded" => ["919900112233@c.us"],
                   "message" => @cannot_add_message
                 },
                 "participants" => ["918888888888@c.us"]
               }
             })
         }}
      end)

      assert {:ok, %{added: 0, failed: %{"919900112233" => @cannot_add_message}}} =
               ContactWAGroups.add_members(wa_group, phone.id, ["919900112233"])

      refute Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id})
      assert {:error, _} = Glific.Repo.fetch_by(Glific.Contacts.Contact, %{phone: "919900112233"})
    end

    test "adds good numbers and records only data.cannotAdd numbers in a mixed batch", %{
      wa_group: wa_group,
      wa_managed_phone: phone,
      organization_id: organization_id
    } do
      Tesla.Mock.mock(fn %{method: :post, body: body} ->
        rejected? = String.contains?(body, "919900110000")

        response =
          if rejected? do
            %{
              "success" => true,
              "data" => %{
                "cannotAdd" => %{
                  "cannotAdded" => ["919900110000@c.us"],
                  "message" => @cannot_add_message
                },
                "participants" => ["919900112233@c.us"]
              }
            }
          else
            %{"success" => true, "data" => %{"participants" => ["919900112233@c.us"]}}
          end

        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(response)}}
      end)

      assert {:ok, %{added: 1, failed: %{"919900110000" => @cannot_add_message}}} =
               ContactWAGroups.add_members(wa_group, phone.id, ["919900112233", "919900110000"])

      assert {:ok, good} =
               Glific.Repo.fetch_by(Glific.Contacts.Contact, %{
                 phone: "919900112233",
                 organization_id: organization_id
               })

      assert Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id, contact_id: good.id})
      assert {:error, _} = Glific.Repo.fetch_by(Glific.Contacts.Contact, %{phone: "919900110000"})
    end

    test "records failure without linking when number is missing from participants or data is missing",
         %{
           wa_group: wa_group,
           wa_managed_phone: phone
         } do
      Tesla.Mock.mock(fn %{method: :post} ->
        {:ok,
         %Tesla.Env{
           status: 200,
           body: Jason.encode!(%{"success" => true, "data" => %{"participants" => []}})
         }}
      end)

      assert {:ok, %{added: 0, failed: %{"919900112233" => @generic_error}}} =
               ContactWAGroups.add_members(wa_group, phone.id, ["919900112233"])

      refute Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id})

      Tesla.Mock.mock(fn %{method: :post} ->
        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{"success" => true})}}
      end)

      assert {:ok, %{added: 0, failed: %{"919900112244" => @generic_error}}} =
               ContactWAGroups.add_members(wa_group, phone.id, ["919900112244"])

      refute Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id})
    end
  end

  describe "remove_member/3" do
    test "removes a member", %{
      wa_group: wa_group,
      wa_managed_phone: phone,
      organization_id: org_id
    } do
      mock_success()
      contact = Fixtures.contact_fixture(%{organization_id: org_id})

      {:ok, _} =
        ContactWAGroups.create_contact_wa_group(%{
          contact_id: contact.id,
          wa_group_id: wa_group.id,
          organization_id: org_id
        })

      assert {:ok, 1} = ContactWAGroups.remove_member(wa_group, phone.id, contact.id)

      refute Repo.get_by(ContactWAGroup, %{wa_group_id: wa_group.id, contact_id: contact.id})
    end

    test "is a no-op when no contact id is given", %{
      wa_group: wa_group,
      wa_managed_phone: phone
    } do
      assert {:ok, 0} = ContactWAGroups.remove_member(wa_group, phone.id, nil)
    end

    test "propagates the error when removing a member fails on Maytapi", %{
      wa_group: wa_group,
      wa_managed_phone: phone,
      organization_id: org_id
    } do
      Tesla.Mock.mock(fn %{method: :post, url: url} ->
        body =
          if String.contains?(url, "group/remove"),
            do: %{"success" => false, "message" => "REMOVE_FAILED"},
            else: %{"success" => true}

        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(body)}}
      end)

      to_remove = Fixtures.contact_fixture(%{organization_id: org_id})

      {:ok, _} =
        ContactWAGroups.create_contact_wa_group(%{
          contact_id: to_remove.id,
          wa_group_id: wa_group.id,
          organization_id: org_id
        })

      assert {:error, @generic_error} =
               ContactWAGroups.remove_member(wa_group, phone.id, to_remove.id)
    end
  end
end
