defmodule Glific.Groups.WAGroupMemberImportTest do
  @moduledoc """
  Covers the background WhatsApp group member import from a CSV string, url or file.
  """
  use Glific.DataCase, async: false

  alias Glific.{
    Contacts.Contact,
    Fixtures,
    Groups.ContactWAGroup,
    Groups.ContactWAGroups,
    Groups.WAGroupMemberImport,
    Jobs.UserJob,
    Partners,
    Repo,
    Seeds.SeedsDev
  }

  import Ecto.Query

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

    # the acting phone's contact must be a group admin for Maytapi add to be allowed
    {:ok, _} =
      ContactWAGroups.create_contact_wa_group(%{
        contact_id: wa_managed_phone.contact_id,
        wa_group_id: wa_group.id,
        organization_id: organization.id,
        is_admin: true
      })

    %{organization_id: organization.id, wa_group: wa_group}
  end

  defp member_ids(wa_group_id) do
    ContactWAGroup
    |> where([c], c.wa_group_id == ^wa_group_id)
    |> select([c], c.contact_id)
    |> Repo.all()
  end

  defp group_add_success_response(body) do
    participants =
      body
      |> Jason.decode!()
      |> Map.get("number", [])
      |> Enum.map(&"#{&1}@c.us")

    %Tesla.Env{
      status: 200,
      body: Jason.encode!(%{"success" => true, "data" => %{"participants" => participants}})
    }
  end

  test "imports members (phone + name) — creates contacts and links them", %{
    organization_id: org_id,
    wa_group: wa_group
  } do
    Tesla.Mock.mock(fn %{method: :post, body: body} ->
      {:ok, group_add_success_response(body)}
    end)

    csv = "phone,name\n919900112233,Alice\n919900112244,Bob\n"

    assert {:ok, %{status: _}} =
             WAGroupMemberImport.import_members(org_id, wa_group.id, data: csv)

    # one chunk job is enqueued; run it
    assert %{success: 1} = Oban.drain_queue(queue: :wa_group, with_scheduled: true)

    for {phone, name} <- [{"919900112233", "Alice"}, {"919900112244", "Bob"}] do
      assert {:ok, contact} = Repo.fetch_by(Contact, %{phone: phone, organization_id: org_id})
      # name from the CSV is applied
      assert contact.name == name
      assert contact.id in member_ids(wa_group.id)
    end

    assert %UserJob{type: "wa_group_member_import", total_tasks: 1, tasks_done: 1, errors: errors} =
             Repo.get_by(UserJob, type: "wa_group_member_import")

    assert errors["errors"] == %{}
  end

  test "records phones in the UserJob errors when the Maytapi add fails", %{
    organization_id: org_id,
    wa_group: wa_group
  } do
    Tesla.Mock.mock(fn %{method: :post} ->
      {:ok,
       %Tesla.Env{
         status: 200,
         body: Jason.encode!(%{"success" => false, "message" => "NOT_ON_WHATSAPP"})
       }}
    end)

    csv = "phone\n919900112233\n"

    assert {:ok, _} = WAGroupMemberImport.import_members(org_id, wa_group.id, data: csv)
    assert %{success: 1} = Oban.drain_queue(queue: :wa_group, with_scheduled: true)

    # the contact is created (row processing runs first), but the WA add failed
    # so it isn't linked, and the phone is recorded against the job.
    assert {:ok, contact} =
             Repo.fetch_by(Contact, %{phone: "919900112233", organization_id: org_id})

    refute contact.id in member_ids(wa_group.id)

    # each failed number is recorded against the job with a user-facing message
    # mapped from the Maytapi error
    user_job = Repo.get_by(UserJob, type: "wa_group_member_import")
    assert user_job.errors["errors"]["919900112233"] == "This number isn't on WhatsApp."
  end

  test "records partial data.cannotAdd failures in UserJob errors without linking rejected numbers",
       %{
         organization_id: organization_id,
         wa_group: wa_group
       } do
    cannot_add_message =
      "These people could not be added to your group. The numbers may be invalid or they may not allow being added to groups."

    Tesla.Mock.mock(fn %{method: :post, body: body} ->
      response =
        if String.contains?(body, "919900112244") do
          %{
            "success" => true,
            "data" => %{
              "cannotAdd" => %{
                "cannotAdded" => ["919900112244@c.us"],
                "message" => cannot_add_message
              },
              "participants" => ["919900112233@c.us"]
            }
          }
        else
          %{"success" => true, "data" => %{"participants" => ["919900112233@c.us"]}}
        end

      {:ok, %Tesla.Env{status: 200, body: Jason.encode!(response)}}
    end)

    csv = "phone\n919900112233\n919900112244\n"

    assert {:ok, _} = WAGroupMemberImport.import_members(organization_id, wa_group.id, data: csv)
    assert %{success: 1} = Oban.drain_queue(queue: :wa_group, with_scheduled: true)

    assert {:ok, added_contact} =
             Repo.fetch_by(Contact, %{phone: "919900112233", organization_id: organization_id})

    assert {:ok, rejected_contact} =
             Repo.fetch_by(Contact, %{phone: "919900112244", organization_id: organization_id})

    assert added_contact.id in member_ids(wa_group.id)
    refute rejected_contact.id in member_ids(wa_group.id)

    user_job = Repo.get_by(UserJob, type: "wa_group_member_import")
    assert user_job.errors["errors"] == %{"919900112244" => cannot_add_message}
  end

  test "rejects a member csv that is not valid utf-8, without creating a user job", %{
    organization_id: organization_id,
    wa_group: wa_group
  } do
    windows_codepage = <<"phone,name\n919900112233,Ren", 0xE9, "e\n">>

    assert {:error, message} =
             WAGroupMemberImport.import_members(organization_id, wa_group.id,
               data: windows_codepage
             )

    assert message =~ "Line 2 is not valid UTF-8"
    refute Repo.get_by(UserJob, type: "wa_group_member_import")
  end

  test "imports members from a url", %{organization_id: organization_id, wa_group: wa_group} do
    Req.Test.stub(Glific.CSV.Encoding, fn conn ->
      Plug.Conn.send_resp(conn, 200, "phone,name\n919900112255,Carol\n")
    end)

    Tesla.Mock.mock(fn %{method: :post, body: body} ->
      group_add_success_response(body)
    end)

    assert {:ok, _} =
             WAGroupMemberImport.import_members(organization_id, wa_group.id,
               url: "http://www.bar.com/members.csv"
             )

    assert %{success: 1} = Oban.drain_queue(queue: :wa_group, with_scheduled: true)
    assert {:ok, contact} = Repo.fetch_by(Contact, %{phone: "919900112255"})
    assert contact.id in member_ids(wa_group.id)
  end

  test "reports a failed download without creating a user job", %{
    organization_id: organization_id,
    wa_group: wa_group
  } do
    Req.Test.stub(Glific.CSV.Encoding, fn conn -> Plug.Conn.send_resp(conn, 404, "Not Found") end)

    assert {:error, "Could not download the CSV from the given URL."} =
             WAGroupMemberImport.import_members(organization_id, wa_group.id,
               url: "http://www.bar.com/missing.csv"
             )

    refute Repo.get_by(UserJob, type: "wa_group_member_import")
  end

  test "ignores options other than the source", %{
    organization_id: organization_id,
    wa_group: wa_group
  } do
    assert {:ok, _} =
             WAGroupMemberImport.import_members(organization_id, wa_group.id,
               data: "phone,name\n919900112277,Extra\n",
               unrelated: true
             )
  end
end
