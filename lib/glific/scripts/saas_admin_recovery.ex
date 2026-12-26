defmodule Glific.Scripts.SaasAdminRecovery do
  @moduledoc """
  Make sure every organization has a SaaS admin account on the current, reachable number.

  The SaaS admin is the account Tech4Dev administers each organization through. The system creates
  it with the name "SaaS Admin" (see `Glific.Seeds.SeedsMigration.add_saas_user/2`) and identifies
  it by that name, so this script matches on the name too (`name_match`, default "saas admin", case
  insensitive) rather than on a role — `glific_admin` also covers Tech4Dev staff. The target number
  is never typed by hand: it is always `Glific.Partners.Saas.phone()`, the same source the creator
  uses, so creation and migration always agree.

  For each organization the script does one of:
  * **on_current** — a SaaS admin is already on the current number: nothing to do.
  * **migrate** — a SaaS admin exists but on an old number: relink it to the current number.
  * **missing** — no SaaS admin: create one (on the current number) via `add_saas_user/2`.

  Run from an IEx console on the target environment. Audit first (read-only):

      iex> Glific.Scripts.SaasAdminRecovery.audit_summary()

  Then recover. It defaults to a dry run; pass `dry_run: false` to apply:

      iex> Glific.Scripts.SaasAdminRecovery.recover()
      iex> Glific.Scripts.SaasAdminRecovery.recover(dry_run: false)

  Options:
  * `name_match:` — override the default name substring.
  * `org_ids:` — restrict the run to these organization ids. Omit to cover every organization; an
    empty list covers none.

  A failure on one organization is reported and the run continues with the rest.
  """

  import Ecto.Query

  alias Ecto.Changeset

  alias Glific.{
    Contacts,
    Contacts.Contact,
    Partners.Organization,
    Partners.Saas,
    Repo,
    Seeds.SeedsMigration,
    Settings,
    Users.User
  }

  @default_name_match "saas admin"

  @typedoc "One organization's SaaS admin status."
  @type row :: %{
          organization_id: non_neg_integer(),
          organization_name: String.t(),
          status: :on_current | :migrate | :missing,
          phone: String.t() | nil
        }

  @doc "Classifies every organization as on_current, migrate or missing against the current number."
  @spec audit(keyword()) :: [row()]
  def audit(opts \\ []) do
    name_match = Keyword.get(opts, :name_match, @default_name_match)
    current = Saas.phone()

    opts
    |> organizations()
    |> Enum.map(fn org ->
      {status, phone} = org.id |> admin_users_in_org(name_match) |> classify(current)
      %{organization_id: org.id, organization_name: org.name, status: status, phone: phone}
    end)
  end

  @doc "Prints the audit grouped by status, with the current number at the top."
  @spec audit_summary(keyword()) :: :ok
  def audit_summary(opts \\ []) do
    report = audit(opts)

    IO.puts("Current SaaS number: #{Saas.phone()}")
    IO.puts("Matching name: #{Keyword.get(opts, :name_match, @default_name_match)}")
    IO.puts("Organizations: #{length(report)}")

    Enum.each([:on_current, :migrate, :missing], fn status ->
      rows = Enum.filter(report, &(&1.status == status))
      IO.puts("\n-- #{status}: #{length(rows)} --")

      Enum.each(rows, fn row ->
        IO.puts("org #{row.organization_id} (#{row.organization_name}) phone=#{row.phone}")
      end)
    end)

    :ok
  end

  @doc """
  Ensures every organization has a SaaS admin on the current number.

  Defaults to a dry run that changes nothing. Pass `dry_run: false` to apply. Creates where missing,
  migrates where on an old number, and leaves already-current accounts untouched. Each migration
  runs in one transaction, so a failure leaves that account untouched; failures are reported and the
  run continues.
  """
  @spec recover(keyword()) :: :ok
  def recover(opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, true)
    name_match = Keyword.get(opts, :name_match, @default_name_match)
    current = Saas.phone()

    opts
    |> organizations()
    |> Enum.each(fn org -> recover_org(org, current, name_match, dry_run) end)

    IO.puts(if dry_run, do: "\n== DRY RUN (nothing changed) ==", else: "\n== APPLIED ==")
    :ok
  end

  @spec recover_org(Organization.t(), String.t(), String.t(), boolean()) :: :ok
  defp recover_org(org, current, name_match, dry_run) do
    admins = admin_users_in_org(org.id, name_match)

    cond do
      Enum.any?(admins, &(&1.phone == current)) ->
        IO.puts("OK org #{org.id} (#{org.name}): already on current number")

      admins == [] ->
        create(org, dry_run)

      true ->
        admins |> Enum.find(&(&1.phone != current)) |> migrate(current, dry_run)
    end

    :ok
  end

  @spec create(Organization.t(), boolean()) :: :ok
  defp create(org, true), do: IO.puts("would CREATE SaaS admin for org #{org.id} (#{org.name})")

  defp create(org, false) do
    language = Settings.get_language!(org.default_language_id)
    SeedsMigration.add_saas_user(org, language)
    IO.puts("CREATED SaaS admin for org #{org.id} (#{org.name})")
  rescue
    exception ->
      IO.puts("FAILED create org #{org.id} (#{org.name}): #{Exception.message(exception)}")
  end

  @spec migrate(User.t(), String.t(), boolean()) :: :ok
  defp migrate(user, _current, true) do
    IO.puts("would MIGRATE org #{user.organization_id}: #{user.phone} -> current number")
  end

  defp migrate(user, current, false) do
    case safe_migrate(user, current) do
      {:ok, _moved} ->
        IO.puts("MIGRATED org #{user.organization_id}: #{user.phone} -> current number")

      {:error, message} ->
        IO.puts("FAILED migrate org #{user.organization_id} (#{user.phone}): #{message}")
    end
  end

  @spec safe_migrate(User.t(), String.t()) :: {:ok, User.t()} | {:error, String.t()}
  defp safe_migrate(user, current) do
    Repo.put_process_state(user.organization_id)

    Repo.transaction(fn ->
      contact = fetch_or_create_contact(current, user)

      if contact_linked_to_other_user?(contact, user),
        do: Repo.rollback("current-number contact already linked to another user")

      case relink(user, current, contact) do
        {:ok, moved} -> moved
        {:error, changeset} -> Repo.rollback(changeset_message(changeset))
      end
    end)
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  @spec relink(User.t(), String.t(), Contact.t()) :: {:ok, User.t()} | {:error, Changeset.t()}
  defp relink(user, current, contact) do
    user
    |> Changeset.change(%{phone: current, contact_id: contact.id})
    |> Changeset.unique_constraint([:phone, :organization_id])
    |> Repo.update()
  end

  # Reuse an existing contact for the number so its name is not overwritten; only create when none.
  @spec fetch_or_create_contact(String.t(), User.t()) :: Contact.t()
  defp fetch_or_create_contact(phone, user) do
    case Contacts.fetch_by_identity(:whatsapp, phone) do
      {:ok, contact} ->
        contact

      {:error, _not_found} ->
        {:ok, contact} =
          Contacts.upsert(%{phone: phone, name: user.name, organization_id: user.organization_id})

        contact
    end
  end

  @spec contact_linked_to_other_user?(Contact.t(), User.t()) :: boolean()
  defp contact_linked_to_other_user?(contact, user) do
    case Repo.get_by(User, contact_id: contact.id) do
      nil -> false
      %User{id: id} -> id != user.id
    end
  end

  @spec classify([User.t()], String.t()) :: {:on_current | :migrate | :missing, String.t() | nil}
  defp classify(admins, current) do
    cond do
      Enum.any?(admins, &(&1.phone == current)) -> {:on_current, current}
      admins == [] -> {:missing, nil}
      true -> {:migrate, hd(admins).phone}
    end
  end

  @spec admin_users_in_org(non_neg_integer(), String.t()) :: [User.t()]
  defp admin_users_in_org(org_id, name_match) do
    pattern = "%" <> escape_like(name_match) <> "%"

    User
    |> where([u], u.organization_id == ^org_id)
    |> where([u], ilike(u.name, ^pattern))
    |> Repo.all(skip_organization_id: true)
  end

  @spec organizations(keyword()) :: [Organization.t()]
  defp organizations(opts) do
    query = from(o in Organization, order_by: o.id)

    query =
      case Keyword.get(opts, :org_ids) do
        nil -> query
        ids -> where(query, [o], o.id in ^ids)
      end

    Repo.all(query, skip_organization_id: true)
  end

  @spec escape_like(String.t()) :: String.t()
  defp escape_like(string) do
    string
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  @spec changeset_message(Changeset.t()) :: String.t()
  defp changeset_message(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field}: #{Enum.join(msgs, ",")}" end)
  end
end
