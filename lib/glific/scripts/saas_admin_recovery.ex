defmodule Glific.Scripts.SaasAdminRecovery do
  @moduledoc """
  Audit and recover the SaaS admin accounts across every organization.

  The SaaS admin is the user whose name matches `name_match` (default "saas admin", case
  insensitive) — the account Tech4Dev administers each organization through. Some organizations
  still carry an older number nobody can receive OTPs on; the current reachable number is passed in
  at call time (never stored in the repo).

  Run from an IEx console on the target environment. Start with `audit_summary/2`, which only
  reads and also prints each matched account's roles so you can confirm the name match caught the
  right users:

      iex> Glific.Scripts.SaasAdminRecovery.audit_summary("<current admin phone>")

  Then reset passwords for accounts already on the current number, and migrate the old-number
  accounts onto it. Both mutating functions default to a dry run; pass `dry_run: false` to apply:

      iex> Glific.Scripts.SaasAdminRecovery.reset_passwords("<current admin phone>")
      iex> Glific.Scripts.SaasAdminRecovery.reset_passwords("<current admin phone>", dry_run: false)
      iex> Glific.Scripts.SaasAdminRecovery.migrate_old_numbers("<current admin phone>")
      iex> Glific.Scripts.SaasAdminRecovery.migrate_old_numbers("<current admin phone>", dry_run: false)

  Pass a different name with the `name_match` option if the accounts are named otherwise, e.g.
  `reset_passwords(phone, name_match: "glific admin", dry_run: false)`.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Glific.{Contacts, Partners.Organization, Repo, Users, Users.User}

  @pow_config [otp_app: :glific]
  @default_name_match "saas admin"

  @typedoc "One organization's SaaS-admin situation."
  @type org_report :: %{
          organization_id: non_neg_integer(),
          organization_name: String.t(),
          admins: [%{id: non_neg_integer(), phone: String.t(), name: String.t(), roles: list()}],
          on_current_number: boolean(),
          current_number_contact_exists: boolean(),
          current_number_user_exists: boolean()
        }

  @doc "Reads every organization's SaaS admin accounts (matched by name) and reports recovery each needs."
  @spec audit(String.t(), String.t()) :: [org_report()]
  def audit(current_phone, name_match \\ @default_name_match) do
    admins_by_org = admins_by_org(name_match)
    contacts = phone_contacts_by_org(current_phone)
    users = phone_users_by_org(current_phone)

    organizations()
    |> Enum.map(fn org ->
      admins = Map.get(admins_by_org, org.id, [])

      %{
        organization_id: org.id,
        organization_name: org.name,
        admins: admins,
        on_current_number: Enum.any?(admins, &(&1.phone == current_phone)),
        current_number_contact_exists: Map.has_key?(contacts, org.id),
        current_number_user_exists: Map.has_key?(users, org.id)
      }
    end)
  end

  @doc "Prints a summary bucketing organizations by the action they need, with roles for verification."
  @spec audit_summary(String.t(), String.t()) :: :ok
  def audit_summary(current_phone, name_match \\ @default_name_match) do
    report = audit(current_phone, name_match)

    reset = Enum.filter(report, & &1.on_current_number)
    with_old = Enum.filter(report, &(&1.admins != [] and not &1.on_current_number))
    missing = Enum.filter(report, &(&1.admins == []))

    IO.puts("Matching name: #{name_match}")
    IO.puts("Organizations total: #{length(report)}")
    IO.puts("On current number (password reset only): #{length(reset)}")
    IO.puts("On an old number (needs migration): #{length(with_old)}")
    IO.puts("No matching admin at all: #{length(missing)}")

    IO.puts("\n-- old-number orgs (verify name/roles look right) --")

    Enum.each(with_old, fn r ->
      accounts =
        Enum.map_join(r.admins, "; ", fn a ->
          "#{a.name} / #{a.phone} / roles=#{Enum.join(a.roles, ",")}"
        end)

      IO.puts(
        "org #{r.organization_id} (#{r.organization_name}): #{accounts} | " <>
          "current-number contact exists: #{r.current_number_contact_exists}"
      )
    end)

    :ok
  end

  @doc """
  Resets the password of every SaaS admin account already on the current number.

  Defaults to a dry run that changes nothing. Pass `dry_run: false` to apply, and `name_match:` to
  override the default name. Each account gets a fresh, unique password, printed once to the
  console — store them in a vault, they are not persisted anywhere. Existing sessions are
  invalidated.
  """
  @spec reset_passwords(String.t(), keyword()) :: :ok
  def reset_passwords(current_phone, opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, true)
    name_match = Keyword.get(opts, :name_match, @default_name_match)

    name_match
    |> admin_users()
    |> Enum.filter(&(&1.phone == current_phone))
    |> Enum.map(fn user ->
      password = generate_password()
      unless dry_run, do: do_reset_password(user, password)
      %{organization_id: user.organization_id, phone: user.phone, password: password}
    end)
    |> print_credentials(dry_run)
  end

  @doc """
  Moves every old-number SaaS admin account onto the current number and resets its password.

  Defaults to a dry run. Pass `dry_run: false` to apply, and `name_match:` to override the default
  name. For each old-number account it upserts a contact for the current number in that org,
  relinks the account to it, sets the new number, and resets the password. If the org already has a
  user on the current number, that account is a conflict and is skipped (handle it by hand).
  """
  @spec migrate_old_numbers(String.t(), keyword()) :: :ok
  def migrate_old_numbers(current_phone, opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, true)
    name_match = Keyword.get(opts, :name_match, @default_name_match)
    taken = phone_users_by_org(current_phone)

    name_match
    |> admin_users()
    |> Enum.reject(&(&1.phone == current_phone))
    |> Enum.map(fn user ->
      if Map.has_key?(taken, user.organization_id) do
        IO.puts(
          "SKIP conflict: org #{user.organization_id} already has a user on the current number; " <>
            "old account #{user.phone} left untouched"
        )

        %{organization_id: user.organization_id, phone: user.phone, password: "(skipped)"}
      else
        password = generate_password()
        unless dry_run, do: do_migrate(user, current_phone, password)
        %{organization_id: user.organization_id, phone: user.phone, password: password}
      end
    end)
    |> print_credentials(dry_run)
  end

  @spec do_reset_password(User.t(), String.t()) :: :ok
  defp do_reset_password(user, password) do
    Repo.put_process_state(user.organization_id)

    {:ok, _user} =
      Users.reset_user_password(user, %{
        "password" => password,
        "password_confirmation" => password
      })

    GlificWeb.APIAuthPlug.delete_all_user_sessions(@pow_config, user)
    :ok
  end

  @spec do_migrate(User.t(), String.t(), String.t()) :: :ok
  defp do_migrate(user, current_phone, password) do
    Repo.put_process_state(user.organization_id)

    {:ok, contact} =
      Contacts.upsert(%{
        phone: current_phone,
        name: user.name,
        organization_id: user.organization_id
      })

    {:ok, moved} =
      user
      |> Changeset.change(%{phone: current_phone, contact_id: contact.id})
      |> Changeset.unique_constraint([:phone, :organization_id])
      |> Changeset.unique_constraint(:contact_id)
      |> Repo.update()

    do_reset_password(moved, password)
  end

  @spec admin_users(String.t()) :: [User.t()]
  defp admin_users(name_match) do
    Repo.all(
      from(u in User, where: ilike(u.name, ^"%#{name_match}%")),
      skip_organization_id: true
    )
  end

  # 16 chars with at least one lower, upper, digit and special, to satisfy the password policy.
  @spec generate_password() :: String.t()
  defp generate_password do
    all = ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*"

    guaranteed = [
      Enum.random(?a..?z),
      Enum.random(?A..?Z),
      Enum.random(?0..?9),
      Enum.random(~c"!@#$%^&*")
    ]

    (guaranteed ++ Enum.map(1..12, fn _ -> Enum.random(all) end))
    |> Enum.shuffle()
    |> List.to_string()
  end

  @spec print_credentials([map()], boolean()) :: :ok
  defp print_credentials(results, dry_run) do
    IO.puts(if dry_run, do: "\n== DRY RUN (nothing changed) ==", else: "\n== APPLIED ==")
    IO.puts("accounts: #{length(results)}")
    IO.puts("org_id | phone | password")

    Enum.each(results, fn r ->
      IO.puts("#{r.organization_id} | #{r.phone} | #{r.password}")
    end)

    IO.puts("\nStore these in your password vault now; they are not saved anywhere else.")
    :ok
  end

  @spec organizations() :: [Organization.t()]
  defp organizations do
    Repo.all(from(o in Organization, select: %{id: o.id, name: o.name}),
      skip_organization_id: true
    )
  end

  @spec admins_by_org(String.t()) :: %{optional(non_neg_integer()) => [map()]}
  defp admins_by_org(name_match) do
    Repo.all(
      from(u in User,
        where: ilike(u.name, ^"%#{name_match}%"),
        select: %{
          id: u.id,
          organization_id: u.organization_id,
          phone: u.phone,
          name: u.name,
          roles: u.roles
        }
      ),
      skip_organization_id: true
    )
    |> Enum.group_by(& &1.organization_id, &Map.take(&1, [:id, :phone, :name, :roles]))
  end

  @spec phone_users_by_org(String.t()) :: %{optional(non_neg_integer()) => non_neg_integer()}
  defp phone_users_by_org(phone) do
    Repo.all(
      from(u in User, where: u.phone == ^phone, select: {u.organization_id, u.id}),
      skip_organization_id: true
    )
    |> Map.new()
  end

  @spec phone_contacts_by_org(String.t()) :: %{optional(non_neg_integer()) => non_neg_integer()}
  defp phone_contacts_by_org(phone) do
    Repo.all(
      from(c in "contacts", where: c.phone == ^phone, select: {c.organization_id, c.id}),
      skip_organization_id: true
    )
    |> Map.new()
  end
end
