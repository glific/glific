defmodule Glific.Scripts.SaasAdminRecoveryTest do
  use Glific.DataCase

  import ExUnit.CaptureIO

  alias Glific.{Fixtures, Repo, Scripts.SaasAdminRecovery, Users.User}

  @current_phone "919111111111"
  @old_phone "919000000001"

  defp saas_admin(attrs) do
    Fixtures.user_fixture(Map.merge(%{name: "SaaS Admin", roles: ["glific_admin"]}, attrs))
  end

  defp password_hash(user_id), do: Repo.get!(User, user_id).password_hash

  describe "identity filtering" do
    test "matches only accounts with both the glific_admin role and the name" do
      admin = saas_admin(%{phone: @current_phone})
      _wrong_name = saas_admin(%{phone: "919000000002", name: "Program Manager"})

      _wrong_role =
        Fixtures.user_fixture(%{phone: "919000000003", name: "SaaS Admin", roles: ["admin"]})

      ids = SaasAdminRecovery.audit(@current_phone) |> Enum.map(& &1.id)

      assert ids == [admin.id]
    end

    test "ids option narrows to the reviewed accounts" do
      keep = saas_admin(%{phone: @current_phone})
      _other = saas_admin(%{phone: "919000000004"})

      ids = SaasAdminRecovery.audit(@current_phone, ids: [keep.id]) |> Enum.map(& &1.id)

      assert ids == [keep.id]
    end

    test "an empty ids list selects nothing rather than everything" do
      saas_admin(%{phone: @current_phone})

      assert SaasAdminRecovery.audit(@current_phone, ids: []) == []
    end
  end

  describe "audit_summary/2" do
    test "lists live organizations that have no matching SaaS admin" do
      admin = saas_admin(%{phone: @current_phone})
      without_admin = Fixtures.organization_fixture(%{name: "No Admin Org"})

      output = capture_io(fn -> SaasAdminRecovery.audit_summary(@current_phone) end)

      unmatched = output |> String.split("no matching SaaS admin") |> List.last()

      assert output =~ "no matching SaaS admin"
      assert unmatched =~ "org #{without_admin.id} ("
      refute unmatched =~ "org #{admin.organization_id} ("
    end
  end

  describe "reset_passwords/2" do
    test "dry run changes nothing and prints no real password" do
      admin = saas_admin(%{phone: @current_phone})
      before = password_hash(admin.id)

      output = capture_io(fn -> SaasAdminRecovery.reset_passwords(@current_phone) end)

      assert password_hash(admin.id) == before
      assert output =~ "DRY RUN"
      assert output =~ "would reset org #{admin.organization_id}"
      refute output =~ "APPLIED"
    end

    test "apply sets a new password for accounts on the current number" do
      admin = saas_admin(%{phone: @current_phone})
      before = password_hash(admin.id)

      capture_io(fn -> SaasAdminRecovery.reset_passwords(@current_phone, dry_run: false) end)

      assert password_hash(admin.id) != before
    end
  end

  describe "migrate_old_numbers/2" do
    test "dry run does not move the account" do
      admin = saas_admin(%{phone: @old_phone})

      output = capture_io(fn -> SaasAdminRecovery.migrate_old_numbers(@current_phone) end)

      assert Repo.get!(User, admin.id).phone == @old_phone
      assert output =~ "DRY RUN"
    end

    test "apply moves the account to the current number and resets its password" do
      admin = saas_admin(%{phone: @old_phone})
      before = password_hash(admin.id)

      capture_io(fn -> SaasAdminRecovery.migrate_old_numbers(@current_phone, dry_run: false) end)

      moved = Repo.get!(User, admin.id)
      assert moved.phone == @current_phone
      assert moved.password_hash != before
    end

    test "skips a second same-org account instead of crashing on the unique phone index" do
      first = saas_admin(%{phone: @old_phone})
      second = saas_admin(%{phone: "919000000009"})

      output =
        capture_io(fn ->
          SaasAdminRecovery.migrate_old_numbers(@current_phone, dry_run: false)
        end)

      phones = [Repo.get!(User, first.id).phone, Repo.get!(User, second.id).phone]

      assert @current_phone in phones
      assert @old_phone in phones or "919000000009" in phones
      assert output =~ "SKIP conflict"
    end
  end
end
