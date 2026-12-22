defmodule Glific.Scripts.ReencryptSecretsTest do
  use Glific.DataCase

  import ExUnit.CaptureIO

  alias Cloak.Ciphers.AES.GCM
  alias Glific.Fixtures
  alias Glific.Partners.Credential
  alias Glific.Partners.Saas
  alias Glific.Repo
  alias Glific.Scripts.ReencryptSecrets
  alias Glific.Vault

  test "run/1 moves credential secrets to the default cipher and keeps their value",
       %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, credential.id)

    assert credential.id in ReencryptSecrets.verify().credentials

    assert %{credentials: %{reencrypted: 1, failed: []}} = run_quietly()

    assert "credentials"
           |> stored_value(:secrets, credential.id)
           |> Vault.decrypts_with_default?()

    assert Repo.get!(Credential, credential.id).secrets == credential.secrets
    assert ReencryptSecrets.verify().credentials == []

    assert %{credentials: %{reencrypted: 0, failed: []}} = run_quietly()
  end

  test "run/1 re-encrypts the signature phrase of a soft-deleted organization" do
    organization = Fixtures.organization_fixture()

    "organizations"
    |> where([organization_row], organization_row.id == ^organization.id)
    |> Repo.update_all(
      [
        set: [
          signature_phrase: encrypt_with_old_key("signature phrase"),
          deleted_at: DateTime.utc_now()
        ]
      ],
      skip_organization_id: true
    )

    assert %{organizations: %{reencrypted: 1, failed: []}} = run_quietly()

    ciphertext = stored_value("organizations", :signature_phrase, organization.id)
    assert Vault.decrypts_with_default?(ciphertext)
    assert {:ok, "signature phrase"} == Vault.decrypt(ciphertext)
  end

  test "run/1 re-encrypts the Gupshup universal token and keeps the other ISV credentials" do
    old_token = "universal-token" |> encrypt_with_old_key() |> Base.encode64()

    {:ok, _saas} =
      Saas.update_isv_credentials(%{
        "universal_token" => old_token,
        "universal_token_expires_at" => 1_900_000_000_000
      })

    assert %{saas: %{reencrypted: 1, failed: []}} = run_quietly()

    isv_credentials = Saas.isv_credentials()
    ciphertext = Base.decode64!(isv_credentials["universal_token"])
    assert Vault.decrypts_with_default?(ciphertext)
    assert {:ok, "universal-token"} == Vault.decrypt(ciphertext)
    assert isv_credentials["universal_token_expires_at"] == 1_900_000_000_000
    assert ReencryptSecrets.verify().saas == []
  end

  test "run/1 leaves a value it cannot decrypt untouched and reports it",
       %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    set_stored_value("credentials", :secrets, credential.id, "not ciphertext")

    assert %{credentials: %{failed: [failed_id]}} = run_quietly()
    assert failed_id == credential.id
    assert stored_value("credentials", :secrets, credential.id) == "not ciphertext"
    assert credential.id in ReencryptSecrets.verify().credentials
  end

  test "run/1 reports a value under the default tag that fails to decrypt",
       %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    stored_ciphertext = stored_value("credentials", :secrets, credential.id)
    body_size = byte_size(stored_ciphertext) - 1
    <<body::binary-size(body_size), last_byte>> = stored_ciphertext
    tampered_ciphertext = <<body::binary, Bitwise.bxor(last_byte, 1)>>
    set_stored_value("credentials", :secrets, credential.id, tampered_ciphertext)

    assert %{credentials: %{failed: [failed_id]}} = run_quietly()
    assert failed_id == credential.id
    assert stored_value("credentials", :secrets, credential.id) == tampered_ciphertext
    assert credential.id in ReencryptSecrets.verify().credentials
  end

  test "verify/1 reports a universal token that is not base64" do
    {:ok, saas} = Saas.update_isv_credentials(%{"universal_token" => "not base64!"})

    assert saas.id in ReencryptSecrets.verify().saas
  end

  test "run/1 with dry_run reports what would change and writes nothing",
       %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, credential.id)
    old_ciphertext = stored_value("credentials", :secrets, credential.id)

    assert %{credentials: %{reencrypted: reencrypted, failed: []}} =
             run_quietly(dry_run: true)

    assert reencrypted >= 1
    assert stored_value("credentials", :secrets, credential.id) == old_ciphertext
    assert credential.id in ReencryptSecrets.verify().credentials
  end

  test "run/1 with organization_id re-encrypts only that organization and skips saas",
       %{organization_id: organization_id} do
    other_credential = credential_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, other_credential.id)
    organization = Fixtures.organization_fixture()

    "organizations"
    |> where([organization_row], organization_row.id == ^organization.id)
    |> Repo.update_all(
      [set: [signature_phrase: encrypt_with_old_key("signature phrase")]],
      skip_organization_id: true
    )

    assert %{organizations: [stale_id]} =
             ReencryptSecrets.verify(organization_id: organization.id)

    assert stale_id == organization.id

    result = run_quietly(organization_id: organization.id)

    assert %{organizations: %{reencrypted: 1, failed: []}} = result
    refute Map.has_key?(result, :saas)
    assert ReencryptSecrets.verify(organization_id: organization.id).organizations == []
    assert other_credential.id in ReencryptSecrets.verify().credentials
  end

  test "run/1 accepts a list of organization ids", %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, credential.id)
    organization = Fixtures.organization_fixture()

    "organizations"
    |> where([organization_row], organization_row.id == ^organization.id)
    |> Repo.update_all(
      [set: [signature_phrase: encrypt_with_old_key("signature phrase")]],
      skip_organization_id: true
    )

    organization_ids = [organization_id, organization.id]

    assert %{credentials: %{failed: []}, organizations: %{failed: []}} =
             run_quietly(organization_id: organization_ids)

    assert %{credentials: [], organizations: []} =
             ReencryptSecrets.verify(organization_id: organization_ids)
  end

  test "by_cipher/1 groups values by the cipher that decrypts them",
       %{organization_id: organization_id} do
    [old_key_credential, broken_credential | _rest] = credentials_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, old_key_credential.id)
    set_stored_value("credentials", :secrets, broken_credential.id, "not ciphertext")

    organization = Fixtures.organization_fixture()
    {:ok, signature_phrase} = Vault.encrypt("signature phrase")
    set_stored_value("organizations", :signature_phrase, organization.id, signature_phrase)

    report = ReencryptSecrets.by_cipher()

    assert %{credentials: %{old_key: old_key_ids, undecryptable: broken_ids}} = report
    assert old_key_credential.id in old_key_ids
    assert broken_credential.id in broken_ids

    assert %{organizations: %{default: default_count, old_key: [], undecryptable: []}} =
             ReencryptSecrets.by_cipher(organization_id: organization.id)

    assert default_count == 1
    assert %{saas: %{}} = report
  end

  test "by_cipher/1 with organization_id reports only those organizations and skips saas",
       %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, credential.id)
    organization = Fixtures.organization_fixture()

    report = ReencryptSecrets.by_cipher(organization_id: organization.id)

    refute Map.has_key?(report, :saas)
    assert %{credentials: %{old_key: []}} = report

    assert credential.id in ReencryptSecrets.by_cipher(organization_id: [organization_id]).credentials.old_key
  end

  test "run/1 prints the outcome of each value", %{organization_id: organization_id} do
    credential = credential_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, credential.id)

    dry_run_output = capture_io(fn -> ReencryptSecrets.run(dry_run: true) end)

    assert dry_run_output =~
             "credentials id=#{credential.id} organization_id=#{organization_id}: would reencrypt"

    output = capture_io(fn -> ReencryptSecrets.run() end)

    assert output =~
             "credentials id=#{credential.id} organization_id=#{organization_id}: reencrypted"

    assert output =~ "organizations id=#{organization_id}: "
  end

  test "run/1 sets updated_at on re-encrypted rows only", %{organization_id: organization_id} do
    [old_key_credential, current_credential | _rest] = credentials_with_secrets(organization_id)
    move_to_old_key("credentials", :secrets, old_key_credential.id)
    long_ago = ~N[2020-01-01 00:00:00]

    "credentials"
    |> where([credential], credential.id in ^[old_key_credential.id, current_credential.id])
    |> Repo.update_all([set: [updated_at: long_ago]], skip_organization_id: true)

    run_quietly()

    assert NaiveDateTime.compare(
             stored_value("credentials", :updated_at, old_key_credential.id),
             long_ago
           ) == :gt

    assert stored_value("credentials", :updated_at, current_credential.id) == long_ago
  end

  test "run/1 rejects an unknown option" do
    assert_raise ArgumentError, fn -> ReencryptSecrets.run(org_id: 1) end
  end

  defp run_quietly(opts \\ []) do
    {result, _output} = with_io(fn -> ReencryptSecrets.run(opts) end)
    result
  end

  defp credential_with_secrets(organization_id) do
    Credential
    |> where([credential], credential.organization_id == ^organization_id)
    |> where([credential], not is_nil(credential.secrets))
    |> first(:id)
    |> Repo.one!()
  end

  defp credentials_with_secrets(organization_id) do
    Credential
    |> where([credential], credential.organization_id == ^organization_id)
    |> where([credential], not is_nil(credential.secrets))
    |> order_by([credential], credential.id)
    |> Repo.all()
  end

  defp move_to_old_key(table, column, id) do
    {:ok, plaintext} = table |> stored_value(column, id) |> Vault.decrypt()
    old_ciphertext = encrypt_with_old_key(plaintext)
    set_stored_value(table, column, id, old_ciphertext)
  end

  defp encrypt_with_old_key(plaintext) do
    {_module, old_key_options} = Application.fetch_env!(:glific, Vault)[:ciphers][:old_key]
    {:ok, ciphertext} = GCM.encrypt(plaintext, old_key_options)
    ciphertext
  end

  defp stored_value(table, column, id) do
    table
    |> where([row], row.id == ^id)
    |> select([row], field(row, ^column))
    |> Repo.one!(skip_organization_id: true)
  end

  defp set_stored_value(table, column, id, value) do
    table
    |> where([row], row.id == ^id)
    |> Repo.update_all([set: [{column, value}]], skip_organization_id: true)
  end
end
