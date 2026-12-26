defmodule Glific.Scripts.SaasAdminRecovery do
  @moduledoc """
  Audit the SaaS admin accounts across every organization and move the ones still on an old,
  unreachable number onto the current reachable number.

  The SaaS admin is the user that carries the `glific_admin` role *and* whose name matches
  `name_match` (default "saas admin", case insensitive) — the account Tech4Dev administers each
  organization through. Both conditions must hold, so an NGO's own user cannot be caught by a
  display name alone. Some organizations still carry an older number nobody can receive OTPs on;
  the current reachable number is passed in at call time and never stored in the repo.

  Passwords are out of scope — this script only changes the phone number.

  Run from an IEx console on the target environment. Start with `audit_summary/2`, which only
  reads and prints the id, name, roles and phone of every matched account so you can confirm the
  match caught the right users before changing anything:

      iex> Glific.Scripts.SaasAdminRecovery.audit_summary("<current admin phone>")

  Then migrate the old-number accounts onto the current number. The mutating function defaults to
  a dry run; pass `dry_run: false` to apply:

      iex> Glific.Scripts.SaasAdminRecovery.migrate_old_numbers("<current admin phone>")
      iex> Glific.Scripts.SaasAdminRecovery.migrate_old_numbers("<current admin phone>", dry_run: false)

  Options for the mutating function:
  * `name_match:` — override the default name substring.
  * `ids:` — restrict the run to this list of user ids (copy them from the audit). Binding the
    apply to the exact ids you reviewed is the safest way to run it. Omitting `ids:` runs every
    matched account; an empty list selects nothing.

  Each account's result is printed as soon as it is applied. A failure on one account is reported
  and the run continues with the rest.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Glific.{Contacts, Contacts.Contact, Partners.Organization, Repo, Users.User}

  @default_name_match "saas admin"

  @typedoc "One matched SaaS admin account."
  @type admin :: %{
          id: non_neg_integer(),
          organization_id: non_neg_integer(),
          phone: String.t(),
          name: String.t(),
          roles: list()
        }

  @doc "Reads every matched SaaS admin account and returns it with its org and current-number flag."
  @spec audit(String.t(), keyword()) :: [map()]
  def audit(current_phone, opts \\ []) do
    name_match = Keyword.get(opts, :name_match, @default_name_match)
    ids = Keyword.get(opts, :ids)
    org_names = organization_names()

    name_match
    |> admin_users(ids)
    |> Enum.map(fn user ->
      %{
        id: user.id,
        organization_id: user.organization_id,
        organization_name: Map.get(org_names, user.organization_id),
        name: user.name,
        roles: user.roles,
        phone: user.phone,
        on_current_number: user.phone == current_phone
      }
    end)
  end

  @doc "Prints every matched account with id/name/roles/phone, split into current vs old number."
  @spec audit_summary(String.t(), keyword()) :: :ok
  def audit_summary(current_phone, opts \\ []) do
    report = audit(current_phone, opts)
    {on_current, on_old} = Enum.split_with(report, & &1.on_current_number)
    unmatched = organizations_without_match(report)

    IO.puts("Matching name: #{Keyword.get(opts, :name_match, @default_name_match)}")
    IO.puts("Matched accounts: #{length(report)}")
    IO.puts("\n-- already on current number (no change needed) --")
    Enum.each(on_current, &IO.puts(describe(&1)))
    IO.puts("\n-- on an old number (migrate_old_numbers) --")
    Enum.each(on_old, &IO.puts(describe(&1)))
    IO.puts("\n-- no matching SaaS admin (needs manual recovery): #{length(unmatched)} --")
    Enum.each(unmatched, fn {id, name} -> IO.puts("org #{id} (#{name})") end)
    :ok
  end

  @doc """
  Moves every matched old-number account onto the current number.

  Defaults to a dry run. Pass `dry_run: false` to apply. Each account is moved in a single
  transaction: a contact for the current number is fetched or created and the account is relinked
  to it with the new number — so a failure leaves the account untouched. If the org already has a
  user on the current number (including one moved earlier in this run), the account is a conflict
  and is skipped.
  """
  @spec migrate_old_numbers(String.t(), keyword()) :: :ok
  def migrate_old_numbers(current_phone, opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, true)
    taken = current_phone |> phone_users_by_org() |> Map.keys() |> MapSet.new()

    {rows, _taken} =
      current_phone
      |> candidates(opts)
      |> Enum.reject(&(&1.phone == current_phone))
      |> Enum.reduce({[], taken}, fn user, {rows, taken} ->
        migrate_one(user, current_phone, dry_run, taken, rows)
      end)

    summarize(Enum.reverse(rows), dry_run)
  end

  @spec migrate_one(User.t(), String.t(), boolean(), MapSet.t(), [map()]) ::
          {[map()], MapSet.t()}
  defp migrate_one(user, current_phone, dry_run, taken, rows) do
    cond do
      MapSet.member?(taken, user.organization_id) ->
        IO.puts(
          "SKIP conflict org #{user.organization_id}: a user is already on the current number"
        )

        {[row(user, "(conflict skipped)") | rows], taken}

      dry_run ->
        IO.puts("would migrate org #{user.organization_id}: #{user.phone} -> current number")
        {[row(user, "(dry run)") | rows], MapSet.put(taken, user.organization_id)}

      true ->
        case safe_migrate(user, current_phone) do
          {:ok, _moved} ->
            IO.puts("#{user.organization_id} | #{user.phone} -> current number")
            {[row(user, "(migrated)") | rows], MapSet.put(taken, user.organization_id)}

          {:error, message} ->
            IO.puts("FAILED org #{user.organization_id} (#{user.phone}): #{message}")
            {[row(user, "(failed: #{message})") | rows], taken}
        end
    end
  end

  @spec safe_migrate(User.t(), String.t()) :: {:ok, User.t()} | {:error, String.t()}
  defp safe_migrate(user, current_phone) do
    Repo.put_process_state(user.organization_id)

    Repo.transaction(fn ->
      contact = fetch_or_create_contact(current_phone, user)

      if contact_linked_to_other_user?(contact, user),
        do: Repo.rollback("current-number contact already linked to another user")

      case relink(user, current_phone, contact) do
        {:ok, moved} -> moved
        {:error, changeset} -> Repo.rollback(changeset_message(changeset))
      end
    end)
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  @spec relink(User.t(), String.t(), Contact.t()) :: {:ok, User.t()} | {:error, Changeset.t()}
  defp relink(user, current_phone, contact) do
    user
    |> Changeset.change(%{phone: current_phone, contact_id: contact.id})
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

  @spec candidates(String.t(), keyword()) :: [User.t()]
  defp candidates(_current_phone, opts) do
    name_match = Keyword.get(opts, :name_match, @default_name_match)
    ids = Keyword.get(opts, :ids)
    admin_users(name_match, ids)
  end

  # Both conditions: glific_admin role AND a name match, so a display name alone cannot select an
  # account. A non-nil `ids` narrows further to a reviewed list; an empty list selects nothing.
  @spec admin_users(String.t(), [non_neg_integer()] | nil) :: [User.t()]
  defp admin_users(name_match, ids) do
    pattern = "%" <> escape_like(name_match) <> "%"

    User
    |> where([u], ilike(u.name, ^pattern))
    |> where([u], fragment("? && ?", u.roles, ^["glific_admin"]))
    |> restrict_ids(ids)
    |> Repo.all(skip_organization_id: true)
  end

  @spec restrict_ids(Ecto.Query.t(), [non_neg_integer()] | nil) :: Ecto.Query.t()
  defp restrict_ids(query, nil), do: query
  defp restrict_ids(query, ids), do: where(query, [u], u.id in ^ids)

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

  @spec describe(map()) :: String.t()
  defp describe(account) do
    "id=#{account.id} org=#{account.organization_id} (#{account.organization_name}) " <>
      "name=#{account.name} roles=#{Enum.join(account.roles, ",")} phone=#{account.phone}"
  end

  @spec row(User.t(), String.t()) :: map()
  defp row(user, status) do
    %{organization_id: user.organization_id, phone: user.phone, status: status}
  end

  @spec summarize([map()], boolean()) :: :ok
  defp summarize(rows, dry_run) do
    IO.puts(if dry_run, do: "\n== DRY RUN (nothing changed) ==", else: "\n== APPLIED ==")
    IO.puts("accounts: #{length(rows)}")
    :ok
  end

  # Live organizations that no matched account covers — these need manual recovery.
  @spec organizations_without_match([map()]) :: [{non_neg_integer(), String.t()}]
  defp organizations_without_match(report) do
    matched = MapSet.new(report, & &1.organization_id)

    organization_names()
    |> Enum.reject(fn {id, _name} -> MapSet.member?(matched, id) end)
    |> Enum.sort()
  end

  @spec organization_names() :: %{optional(non_neg_integer()) => String.t()}
  defp organization_names do
    Repo.all(from(o in Organization, select: {o.id, o.name}), skip_organization_id: true)
    |> Map.new()
  end

  @spec phone_users_by_org(String.t()) :: %{optional(non_neg_integer()) => non_neg_integer()}
  defp phone_users_by_org(phone) do
    Repo.all(
      from(u in User, where: u.phone == ^phone, select: {u.organization_id, u.id}),
      skip_organization_id: true
    )
    |> Map.new()
  end
end
