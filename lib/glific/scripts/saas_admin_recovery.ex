defmodule Glific.Scripts.SaasAdminRecovery do
  @moduledoc """
  Audit and recover the SaaS admin accounts across every organization.

  The SaaS admin is the user that carries the `glific_admin` role *and* whose name matches
  `name_match` (default "saas admin", case insensitive) — the account Tech4Dev administers each
  organization through. Both conditions must hold, so an NGO's own user cannot be caught by a
  display name alone. Some organizations still carry an older number nobody can receive OTPs on;
  the current reachable number is passed in at call time and never stored in the repo.

  Run from an IEx console on the target environment. Start with `audit_summary/2`, which only
  reads and prints the id, name, roles and phone of every matched account so you can confirm the
  match caught the right users before changing anything:

      iex> Glific.Scripts.SaasAdminRecovery.audit_summary("<current admin phone>")

  Then reset passwords for accounts already on the current number, and migrate the old-number
  accounts onto it. Both mutating functions default to a dry run; pass `dry_run: false` to apply:

      iex> Glific.Scripts.SaasAdminRecovery.reset_passwords("<current admin phone>")
      iex> Glific.Scripts.SaasAdminRecovery.reset_passwords("<current admin phone>", dry_run: false)
      iex> Glific.Scripts.SaasAdminRecovery.migrate_old_numbers("<current admin phone>")
      iex> Glific.Scripts.SaasAdminRecovery.migrate_old_numbers("<current admin phone>", dry_run: false)

  Options for the mutating functions:
  * `name_match:` — override the default name substring.
  * `ids:` — restrict the run to this list of user ids (copy them from the audit). Binding the
    apply to the exact ids you reviewed is the safest way to run it. Omitting `ids:` runs every
    matched account; an empty list selects nothing.

  Each account's result (including the new password) is printed as soon as it is applied, so an
  interruption never loses a password that was already set. A failure on one account is reported
  and the run continues with the rest.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Glific.{Contacts, Contacts.Contact, Partners.Organization, Repo, Users, Users.User}

  @pow_config [otp_app: :glific]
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

  @doc "Prints every matched account with id/name/roles/phone, split into reset vs migrate buckets."
  @spec audit_summary(String.t(), keyword()) :: :ok
  def audit_summary(current_phone, opts \\ []) do
    report = audit(current_phone, opts)
    {reset, migrate} = Enum.split_with(report, & &1.on_current_number)
    unmatched = organizations_without_match(report)

    IO.puts("Matching name: #{Keyword.get(opts, :name_match, @default_name_match)}")
    IO.puts("Matched accounts: #{length(report)}")
    IO.puts("\n-- already on current number (reset_passwords) --")
    Enum.each(reset, &IO.puts(describe(&1)))
    IO.puts("\n-- on an old number (migrate_old_numbers) --")
    Enum.each(migrate, &IO.puts(describe(&1)))
    IO.puts("\n-- no matching SaaS admin (needs manual recovery): #{length(unmatched)} --")
    Enum.each(unmatched, fn {id, name} -> IO.puts("org #{id} (#{name})") end)
    :ok
  end

  @doc """
  Resets the password of every matched account already on the current number.

  Defaults to a dry run that changes nothing. Pass `dry_run: false` to apply. Each account gets a
  fresh, cryptographically random password, printed once as it is applied — store them in a vault,
  they are not persisted anywhere. Existing sessions for each account are invalidated.
  """
  @spec reset_passwords(String.t(), keyword()) :: :ok
  def reset_passwords(current_phone, opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, true)

    current_phone
    |> candidates(opts)
    |> Enum.filter(&(&1.phone == current_phone))
    |> run_each(dry_run, fn user -> safe_reset(user) end)
  end

  @doc """
  Moves every matched old-number account onto the current number and resets its password.

  Defaults to a dry run. Pass `dry_run: false` to apply. Each account is moved in a single
  transaction: a contact for the current number is fetched or created, the account is relinked to
  it, its number is set and its password reset — so a failure leaves the account untouched. If the
  org already has a user on the current number (including one moved earlier in this run), the
  account is a conflict and is skipped.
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
          {:ok, password} ->
            IO.puts("#{user.organization_id} | #{user.phone} -> current | #{password}")
            {[row(user, password) | rows], MapSet.put(taken, user.organization_id)}

          {:error, message} ->
            IO.puts("FAILED org #{user.organization_id} (#{user.phone}): #{message}")
            {[row(user, "(failed: #{message})") | rows], taken}
        end
    end
  end

  @spec run_each([User.t()], boolean(), (User.t() -> {:ok, String.t()} | {:error, String.t()})) ::
          :ok
  defp run_each(users, dry_run, apply_fun) do
    users
    |> Enum.map(fn user -> reset_row(user, dry_run, apply_fun) end)
    |> summarize(dry_run)
  end

  @spec reset_row(User.t(), boolean(), (User.t() -> {:ok, String.t()} | {:error, String.t()})) ::
          map()
  defp reset_row(user, true, _apply_fun) do
    IO.puts("would reset org #{user.organization_id}: #{user.phone}")
    row(user, "(dry run)")
  end

  defp reset_row(user, false, apply_fun) do
    case apply_fun.(user) do
      {:ok, password} ->
        IO.puts("#{user.organization_id} | #{user.phone} | #{password}")
        row(user, password)

      {:error, message} ->
        IO.puts("FAILED org #{user.organization_id} (#{user.phone}): #{message}")
        row(user, "(failed: #{message})")
    end
  end

  @spec safe_reset(User.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp safe_reset(user) do
    Repo.put_process_state(user.organization_id)
    password = generate_password()

    case reset_password(user, password) do
      {:ok, _user} ->
        clear_sessions(user)
        {:ok, password}

      {:error, changeset} ->
        {:error, changeset_message(changeset)}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  @spec safe_migrate(User.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp safe_migrate(user, current_phone) do
    Repo.put_process_state(user.organization_id)
    password = generate_password()

    result =
      Repo.transaction(fn ->
        contact = fetch_or_create_contact(current_phone, user)

        if contact_linked_to_other_user?(contact, user),
          do: Repo.rollback("current-number contact already linked to another user")

        with {:ok, moved} <- relink(user, current_phone, contact),
             {:ok, _} <- reset_password(moved, password) do
          moved
        else
          {:error, changeset} -> Repo.rollback(changeset_message(changeset))
        end
      end)

    case result do
      {:ok, moved} ->
        clear_sessions(moved)
        {:ok, password}

      {:error, message} ->
        {:error, message}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  # The password is already saved by this point, so a failure clearing sessions must not lose it:
  # keep the password and warn that old sessions may still be active.
  @spec clear_sessions(User.t()) :: :ok
  defp clear_sessions(user) do
    GlificWeb.APIAuthPlug.delete_all_user_sessions(@pow_config, user)
    :ok
  rescue
    exception ->
      IO.puts(
        "WARNING org #{user.organization_id} (#{user.phone}): password was reset but clearing " <>
          "old sessions failed (#{Exception.message(exception)}); old sessions may still be active"
      )

      :ok
  end

  @spec relink(User.t(), String.t(), Contact.t()) :: {:ok, User.t()} | {:error, Changeset.t()}
  defp relink(user, current_phone, contact) do
    user
    |> Changeset.change(%{phone: current_phone, contact_id: contact.id})
    |> Changeset.unique_constraint([:phone, :organization_id])
    |> Repo.update()
  end

  @spec reset_password(User.t(), String.t()) :: {:ok, User.t()} | {:error, Changeset.t()}
  defp reset_password(user, password) do
    Users.reset_user_password(user, %{
      "password" => password,
      "password_confirmation" => password
    })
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

  # 16 chars, at least one lower, upper, digit and special, all drawn from the CSPRNG.
  @spec generate_password() :: String.t()
  defp generate_password do
    all = ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*"

    guaranteed = [
      random_char(~c"abcdefghijklmnopqrstuvwxyz"),
      random_char(~c"ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
      random_char(~c"0123456789"),
      random_char(~c"!@#$%^&*")
    ]

    (guaranteed ++ Enum.map(1..12, fn _ -> random_char(all) end))
    |> Enum.sort_by(fn _ -> :crypto.strong_rand_bytes(8) end)
    |> List.to_string()
  end

  # Rejection sampling: discard bytes in the final partial block of 256 so every char is equally
  # likely, instead of `rem(byte, length)` favouring the first `rem(256, length)` characters.
  @spec random_char(charlist()) :: char()
  defp random_char(charset) do
    length = length(charset)
    Enum.at(charset, rem(unbiased_byte(256 - rem(256, length)), length))
  end

  @spec unbiased_byte(pos_integer()) :: non_neg_integer()
  defp unbiased_byte(ceiling) do
    <<byte>> = :crypto.strong_rand_bytes(1)
    if byte < ceiling, do: byte, else: unbiased_byte(ceiling)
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
  defp row(user, password) do
    %{organization_id: user.organization_id, phone: user.phone, password: password}
  end

  @spec summarize([map()], boolean()) :: :ok
  defp summarize(rows, dry_run) do
    IO.puts(if dry_run, do: "\n== DRY RUN (nothing changed) ==", else: "\n== APPLIED ==")
    IO.puts("accounts: #{length(rows)}")

    IO.puts(
      "Store the passwords printed above in your vault now; they are not saved anywhere else."
    )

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
