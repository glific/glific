defmodule Glific.Scripts.SaasAdminRecoveryTest do
  use Glific.DataCase

  import ExUnit.CaptureIO

  alias Glific.{Fixtures, Partners.Saas, Repo, Scripts.SaasAdminRecovery, Users.User}

  # A fresh org avoids colliding with the SaaS admin that DataCase seeds into org 1.
  defp new_org,
    do:
      Fixtures.organization_fixture(%{name: "Recovery Org #{System.unique_integer([:positive])}"})

  defp user_in(org, name, phone) do
    contact = Fixtures.contact_fixture(%{organization_id: org.id, name: name, phone: phone})

    Fixtures.user_fixture(%{
      organization_id: org.id,
      name: name,
      phone: phone,
      contact_id: contact.id
    })
  end

  defp saas_admin_in(org, phone), do: user_in(org, "SaaS Admin", phone)

  defp status_for(report, organization_id) do
    Enum.find(report, &(&1.organization_id == organization_id)).status
  end

  describe "audit/1" do
    test "classifies an org with a SaaS admin already on the current number as on_current" do
      org = new_org()
      saas_admin_in(org, Saas.phone())

      assert status_for(SaasAdminRecovery.audit(org_ids: [org.id]), org.id) == :on_current
    end

    test "classifies an org whose SaaS admin is on an old number as migrate" do
      org = new_org()
      saas_admin_in(org, "919000000001")

      assert status_for(SaasAdminRecovery.audit(org_ids: [org.id]), org.id) == :migrate
    end

    test "classifies an org with no SaaS admin as missing" do
      org = new_org()

      assert status_for(SaasAdminRecovery.audit(org_ids: [org.id]), org.id) == :missing
    end

    test "does not match an NGO user by role alone" do
      org = new_org()
      user_in(org, "Program Manager", "919000000002")

      assert status_for(SaasAdminRecovery.audit(org_ids: [org.id]), org.id) == :missing
    end
  end

  describe "recover/1 migrate" do
    test "dry run does not move the account" do
      org = new_org()
      admin = saas_admin_in(org, "919000000001")

      output = capture_io(fn -> SaasAdminRecovery.recover(org_ids: [org.id]) end)

      assert Repo.get!(User, admin.id).phone == "919000000001"
      assert output =~ "would MIGRATE"
      assert output =~ "DRY RUN"
    end

    test "apply moves the account onto the current number without touching the password" do
      org = new_org()
      admin = saas_admin_in(org, "919000000001")
      before_hash = Repo.get!(User, admin.id).password_hash

      capture_io(fn -> SaasAdminRecovery.recover(org_ids: [org.id], dry_run: false) end)

      moved = Repo.get!(User, admin.id)
      assert moved.phone == Saas.phone()
      assert moved.password_hash == before_hash
    end
  end

  describe "recover/1 already current" do
    test "leaves an account already on the current number untouched" do
      org = new_org()
      admin = saas_admin_in(org, Saas.phone())
      before_hash = Repo.get!(User, admin.id).password_hash

      output = capture_io(fn -> SaasAdminRecovery.recover(org_ids: [org.id], dry_run: false) end)

      assert Repo.get!(User, admin.id).phone == Saas.phone()
      assert Repo.get!(User, admin.id).password_hash == before_hash
      assert output =~ "already on current number"
    end
  end

  describe "recover/1 missing" do
    test "dry run reports a create without inserting a user" do
      org = new_org()

      output = capture_io(fn -> SaasAdminRecovery.recover(org_ids: [org.id]) end)

      assert output =~ "would CREATE"
      assert status_for(SaasAdminRecovery.audit(org_ids: [org.id]), org.id) == :missing
    end
  end
end
