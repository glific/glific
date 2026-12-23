defmodule Glific.Scripts.ReencryptSecrets do
  @moduledoc """
  Re-encrypts every stored value the vault protects with its default cipher, so an old cipher
  key can be retired.

  Covers `credentials.secrets`, `organizations.signature_phrase` (soft-deleted organizations
  included) and the Gupshup universal token in `saas.isv_credentials`. WhatsApp form flow
  tokens are already with Meta and cannot be re-encrypted: they decrypt only while the key
  that encrypted them is still configured.

  ## Rotating the cipher key

  1. With today's keys still configured, see which values are still under the old key and
     which no configured key decrypts:

         iex> Glific.Scripts.ReencryptSecrets.by_cipher()
         %{
           credentials: %{default: 803, old_key: [14, 87], undecryptable: []},
           organizations: %{default: 95, old_key: [], undecryptable: []},
           saas: %{default: 1, old_key: [], undecryptable: []}
         }

     `run/1` moves every `old_key` id to the default cipher. It cannot recover an
     `undecryptable` id, so look into those before going on. Then run `run/1` and `verify/1`
     (as in step 4). Every list from `verify/1` must be empty: step 3 drops today's
     `OLD_CIPHER_KEY`, after which values still under it can no longer be decrypted.
  2. Generate a key: `32 |> :crypto.strong_rand_bytes() |> Base.encode64()`.
  3. Set `OLD_CIPHER_KEY` / `OLD_CIPHER_KEY_TAG` to the current `CIPHER_KEY` /
     `CIPHER_KEY_TAG`, then `CIPHER_KEY` to the new key and `CIPHER_KEY_TAG` to a tag not
     used before (e.g. `AES.GCM.V3` → `AES.GCM.V4`). Deploy, restarting every node at once
     rather than one at a time: until the last old-config node stops, it cannot read values
     that new nodes have written under the new tag.
  4. Once no node or job still runs the old config, re-encrypt and check from IEx
     (`gigalixir remote_console`). Run it any earlier and an old-config node can still write
     under the retiring key after `verify/1` came back empty. Start with a dry run, then one
     organization, then everything:

         # what a run would change, without writing anything
         iex> Glific.Scripts.ReencryptSecrets.run(dry_run: true)

         # one organization only: its credentials and its signature phrase
         iex> Glific.Scripts.ReencryptSecrets.run(organization_id: 2)
         %{
           credentials: %{reencrypted: 9, current: 0, failed: []},
           organizations: %{reencrypted: 1, current: 0, failed: []}
         }

         iex> Glific.Scripts.ReencryptSecrets.verify(organization_id: 2)
         %{credentials: [], organizations: []}

         # a few organizations at once
         iex> Glific.Scripts.ReencryptSecrets.run(organization_id: [3, 4, 5])

         # everything, including the platform-wide Gupshup universal token in `saas`
         iex> Glific.Scripts.ReencryptSecrets.run()
         %{
           credentials: %{reencrypted: 812, current: 0, failed: []},
           organizations: %{reencrypted: 95, current: 0, failed: []},
           saas: %{reencrypted: 1, current: 0, failed: []}
         }

         # ids whose value the default key cannot decrypt: all lists must be empty
         iex> Glific.Scripts.ReencryptSecrets.verify()
         %{credentials: [], organizations: [], saas: []}

  5. Leave `OLD_CIPHER_KEY` / `OLD_CIPHER_KEY_TAG` as they are until the next rotation, whose
     step 3 retires them: form replies still carry tokens under that tag. Never give a tag a
     different key. Cloak picks the key by tag, so a value under that tag would then fail
     authentication instead of finding no key.

  If the nodes are replaced one at a time instead, expect a few minutes in which old nodes
  cannot read values written under the new tag: credentials edited during the deploy, form
  replies that reach an old node, and the Gupshup universal token, which is minted again
  when it cannot be decrypted.

  After step 3, values written under the new tag are unreadable to any release or config that
  does not know that tag and key. Roll back only to a release that still has both, never by
  restoring the previous env vars or an older release alone.

  Options for `run/1`, `verify/1` and `by_cipher/1`:

    * `organization_id` - an id or a list of ids: only those organizations' rows. `saas`
      belongs to no organization, so the result leaves it out.
    * `dry_run` (`run/1` only) - decrypt and re-encrypt in memory and report the same counts,
      writing nothing.

  Idempotent: values already under the default cipher are skipped. Each value is written only
  if it is still the ciphertext that was read, so a concurrent edit is never overwritten; its
  id lands in `failed` and a rerun picks it up. Writes go straight to the column and set
  `updated_at`, bypassing changesets and the audit log, since the plaintext does not change.
  """

  import Ecto.Query
  require Logger

  alias Glific.Repo
  alias Glific.Vault

  @type table_result :: %{
          reencrypted: non_neg_integer(),
          current: non_neg_integer(),
          failed: [non_neg_integer()]
        }

  @type outcome :: :reencrypted | :current | :failed

  @type cipher_report :: %{atom() => non_neg_integer() | [non_neg_integer()]}

  @doc "Re-encrypts every stored value not yet under the default cipher."
  @spec run(Keyword.t()) :: %{
          required(:credentials) => table_result(),
          required(:organizations) => table_result(),
          optional(:saas) => table_result()
        }
  def run(opts \\ []) do
    opts = Keyword.validate!(opts, organization_id: nil, dry_run: false)
    organization_ids = opts[:organization_id] |> organization_ids()
    dry_run? = opts[:dry_run]

    tables = %{
      credentials: reencrypt_credentials(organization_ids, dry_run?),
      organizations: reencrypt_organizations(organization_ids, dry_run?)
    }

    case organization_ids do
      nil ->
        saas = reencrypt_universal_tokens(dry_run?)
        Map.put(tables, :saas, saas)

      _organization_ids ->
        tables
    end
  end

  @doc "Lists, per table, the ids whose stored value the default cipher cannot decrypt."
  @spec verify(Keyword.t()) :: %{
          required(:credentials) => [non_neg_integer()],
          required(:organizations) => [non_neg_integer()],
          optional(:saas) => [non_neg_integer()]
        }
  def verify(opts \\ []) do
    opts = Keyword.validate!(opts, organization_id: nil)
    organization_ids = opts[:organization_id] |> organization_ids()

    tables = %{
      credentials:
        organization_ids |> credential_secrets() |> drop_organization_ids() |> stale_ids(),
      organizations: organization_ids |> signature_phrases() |> stale_ids()
    }

    case organization_ids do
      nil ->
        saas = universal_tokens() |> decode_tokens() |> stale_ids()
        Map.put(tables, :saas, saas)

      _organization_ids ->
        tables
    end
  end

  @doc """
  Groups each stored value by the configured cipher that decrypts it: a count for the default
  cipher, ids for every other cipher and for values no cipher decrypts.
  """
  @spec by_cipher(Keyword.t()) :: %{
          required(:credentials) => cipher_report(),
          required(:organizations) => cipher_report(),
          optional(:saas) => cipher_report()
        }
  def by_cipher(opts \\ []) do
    opts = Keyword.validate!(opts, organization_id: nil)
    organization_ids = opts[:organization_id] |> organization_ids()

    tables = %{
      credentials:
        organization_ids
        |> credential_secrets()
        |> drop_organization_ids()
        |> group_by_cipher(),
      organizations: organization_ids |> signature_phrases() |> group_by_cipher()
    }

    case organization_ids do
      nil ->
        saas = universal_tokens() |> decode_tokens() |> group_by_cipher()
        Map.put(tables, :saas, saas)

      _organization_ids ->
        tables
    end
  end

  @spec group_by_cipher([{non_neg_integer(), binary()}]) :: cipher_report()
  defp group_by_cipher(values) do
    [default_cipher | other_ciphers] = Vault.cipher_names()

    report =
      other_ciphers
      |> Map.new(&{&1, []})
      |> Map.merge(%{default_cipher => 0, undecryptable: []})

    values
    |> Enum.reduce(report, fn {id, ciphertext}, report ->
      case Vault.decrypting_cipher(ciphertext) do
        ^default_cipher -> Map.update!(report, default_cipher, &(&1 + 1))
        nil -> Map.update!(report, :undecryptable, &[id | &1])
        cipher -> Map.update!(report, cipher, &[id | &1])
      end
    end)
    |> Map.new(fn
      {cipher, ids} when is_list(ids) -> {cipher, Enum.reverse(ids)}
      count -> count
    end)
  end

  @spec reencrypt_credentials([non_neg_integer()] | nil, boolean()) :: table_result()
  defp reencrypt_credentials(organization_ids, dry_run?) do
    organization_ids
    |> credential_secrets()
    |> Enum.map(fn {id, organization_id, ciphertext} ->
      outcome =
        with {:ok, new_ciphertext} <- reencrypt(ciphertext),
             false <- dry_run?,
             {1, _rows} <- update_credential_secrets(id, ciphertext, new_ciphertext) do
          :reencrypted
        else
          true -> :reencrypted
          {0, _rows} -> :failed
          outcome -> outcome
        end

      IO.puts(
        "credentials id=#{id} organization_id=#{organization_id}: " <>
          outcome_label(outcome, dry_run?)
      )

      log_failure("credentials", id, outcome)
    end)
    |> tally()
  end

  @spec reencrypt_organizations([non_neg_integer()] | nil, boolean()) :: table_result()
  defp reencrypt_organizations(organization_ids, dry_run?) do
    organization_ids
    |> signature_phrases()
    |> Enum.map(fn {id, ciphertext} ->
      outcome =
        with {:ok, new_ciphertext} <- reencrypt(ciphertext),
             false <- dry_run?,
             {1, _rows} <- update_signature_phrase(id, ciphertext, new_ciphertext) do
          :reencrypted
        else
          true -> :reencrypted
          {0, _rows} -> :failed
          outcome -> outcome
        end

      IO.puts("organizations id=#{id}: " <> outcome_label(outcome, dry_run?))
      log_failure("organizations", id, outcome)
    end)
    |> tally()
  end

  @spec update_credential_secrets(non_neg_integer(), binary(), binary()) ::
          {non_neg_integer(), nil}
  defp update_credential_secrets(id, ciphertext, new_ciphertext) do
    "credentials"
    |> where([credential], credential.id == ^id)
    |> where([credential], credential.secrets == type(^ciphertext, :binary))
    |> Repo.update_all(
      [set: [secrets: new_ciphertext, updated_at: NaiveDateTime.utc_now(:second)]],
      skip_organization_id: true
    )
  end

  @spec update_signature_phrase(non_neg_integer(), binary(), binary()) ::
          {non_neg_integer(), nil}
  defp update_signature_phrase(id, ciphertext, new_ciphertext) do
    "organizations"
    |> where([organization], organization.id == ^id)
    |> where([organization], organization.signature_phrase == type(^ciphertext, :binary))
    |> Repo.update_all(
      [set: [signature_phrase: new_ciphertext, updated_at: NaiveDateTime.utc_now(:second)]],
      skip_organization_id: true
    )
  end

  @spec reencrypt_universal_tokens(boolean()) :: table_result()
  defp reencrypt_universal_tokens(dry_run?) do
    universal_tokens()
    |> Enum.map(fn {id, encoded_token} ->
      outcome =
        with {:ok, ciphertext} <- Base.decode64(encoded_token),
             {:ok, new_ciphertext} <- reencrypt(ciphertext),
             false <- dry_run?,
             new_encoded_token = Base.encode64(new_ciphertext),
             {1, _rows} <- update_universal_token(id, encoded_token, new_encoded_token) do
          :reencrypted
        else
          true -> :reencrypted
          :current -> :current
          _error -> :failed
        end

      IO.puts("saas id=#{id}: " <> outcome_label(outcome, dry_run?))
      log_failure("saas", id, outcome)
    end)
    |> tally()
  end

  @spec update_universal_token(non_neg_integer(), String.t(), String.t()) ::
          {non_neg_integer(), nil}
  defp update_universal_token(id, encoded_token, new_encoded_token) do
    "saas"
    |> where([saas], saas.id == ^id)
    |> where([saas], fragment("?->>'universal_token' = ?", saas.isv_credentials, ^encoded_token))
    |> update([saas],
      set: [
        isv_credentials:
          fragment(
            "jsonb_set(?, '{universal_token}', to_jsonb(?::text))",
            saas.isv_credentials,
            ^new_encoded_token
          ),
        updated_at: ^NaiveDateTime.utc_now(:second)
      ]
    )
    |> Repo.update_all([], skip_organization_id: true)
  end

  @spec reencrypt(binary()) :: {:ok, binary()} | :current | :failed
  defp reencrypt(ciphertext) do
    if Vault.decrypts_with_default?(ciphertext) do
      :current
    else
      with {:ok, plaintext} when is_binary(plaintext) <- Vault.decrypt(ciphertext),
           {:ok, new_ciphertext} <- Vault.encrypt(plaintext) do
        {:ok, new_ciphertext}
      else
        _error -> :failed
      end
    end
  rescue
    # Cloak raises instead of returning an error on ciphertext too short to carry its tag.
    _error -> :failed
  end

  @spec organization_ids(non_neg_integer() | [non_neg_integer()] | nil) ::
          [non_neg_integer()] | nil
  defp organization_ids(nil), do: nil
  defp organization_ids(organization_ids) when is_list(organization_ids), do: organization_ids
  defp organization_ids(organization_id), do: [organization_id]

  @spec credential_secrets([non_neg_integer()] | nil) ::
          [{non_neg_integer(), non_neg_integer(), binary()}]
  defp credential_secrets(organization_ids) do
    query =
      "credentials"
      |> where([credential], not is_nil(credential.secrets))
      |> order_by([credential], [credential.organization_id, credential.id])
      |> select([credential], {credential.id, credential.organization_id, credential.secrets})

    query =
      case organization_ids do
        nil ->
          query

        organization_ids ->
          where(query, [credential], credential.organization_id in ^organization_ids)
      end

    Repo.all(query, skip_organization_id: true)
  end

  @spec drop_organization_ids([{non_neg_integer(), non_neg_integer(), binary()}]) ::
          [{non_neg_integer(), binary()}]
  defp drop_organization_ids(values) do
    Enum.map(values, fn {id, _organization_id, ciphertext} -> {id, ciphertext} end)
  end

  @spec signature_phrases([non_neg_integer()] | nil) :: [{non_neg_integer(), binary()}]
  defp signature_phrases(organization_ids) do
    query =
      "organizations"
      |> where([organization], not is_nil(organization.signature_phrase))
      |> order_by([organization], organization.id)
      |> select([organization], {organization.id, organization.signature_phrase})

    query =
      case organization_ids do
        nil -> query
        organization_ids -> where(query, [organization], organization.id in ^organization_ids)
      end

    Repo.all(query, skip_organization_id: true)
  end

  @spec universal_tokens() :: [{non_neg_integer(), String.t()}]
  defp universal_tokens do
    "saas"
    |> where([saas], not is_nil(fragment("?->>'universal_token'", saas.isv_credentials)))
    |> order_by([saas], saas.id)
    |> select([saas], {saas.id, fragment("?->>'universal_token'", saas.isv_credentials)})
    |> Repo.all(skip_organization_id: true)
  end

  @spec decode_tokens([{non_neg_integer(), String.t()}]) :: [{non_neg_integer(), binary()}]
  defp decode_tokens(tokens) do
    Enum.map(tokens, fn {id, encoded_token} ->
      case Base.decode64(encoded_token) do
        {:ok, ciphertext} -> {id, ciphertext}
        :error -> {id, ""}
      end
    end)
  end

  @spec stale_ids([{non_neg_integer(), binary()}]) :: [non_neg_integer()]
  defp stale_ids(values) do
    for {id, ciphertext} <- values, not Vault.decrypts_with_default?(ciphertext), do: id
  end

  @spec outcome_label(outcome(), boolean()) :: String.t()
  defp outcome_label(:reencrypted, true = _dry_run?), do: "would reencrypt"
  defp outcome_label(outcome, _dry_run?), do: Atom.to_string(outcome)

  @spec log_failure(String.t(), non_neg_integer(), outcome()) :: {non_neg_integer(), outcome()}
  defp log_failure(table, id, :failed) do
    Logger.warning("ReencryptSecrets: could not re-encrypt #{table} id=#{id}")
    {id, :failed}
  end

  defp log_failure(_table, id, outcome), do: {id, outcome}

  @spec tally([{non_neg_integer(), outcome()}]) :: table_result()
  defp tally(outcomes) do
    Enum.reduce(outcomes, %{reencrypted: 0, current: 0, failed: []}, fn
      {id, :failed}, acc -> Map.update!(acc, :failed, &(&1 ++ [id]))
      {_id, outcome}, acc -> Map.update!(acc, outcome, &(&1 + 1))
    end)
  end
end
