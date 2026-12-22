defmodule Glific.VaultTest do
  use ExUnit.Case, async: true

  alias Cloak.Ciphers.AES.GCM
  alias Glific.Vault

  @key :crypto.strong_rand_bytes(32)
  @other_key :crypto.strong_rand_bytes(32)

  defp cipher(tag, key), do: {GCM, tag: tag, key: key}

  defp tamper(ciphertext) do
    body_size = byte_size(ciphertext) - 1
    <<body::binary-size(body_size), last_byte>> = ciphertext
    <<body::binary, Bitwise.bxor(last_byte, 1)>>
  end

  describe "validate_ciphers/1" do
    test "accepts distinct tags" do
      assert :ok ==
               Vault.validate_ciphers(
                 default: cipher("AES.GCM.V4", @key),
                 old_key: cipher("AES.GCM.V3", @other_key)
               )
    end

    test "accepts one key configured under two tags" do
      assert :ok ==
               Vault.validate_ciphers(
                 default: cipher("AES.GCM.V4", @key),
                 old_key: cipher("AES.GCM.V3", @key)
               )
    end

    test "rejects different keys sharing a tag" do
      assert {:error, message} =
               Vault.validate_ciphers(
                 default: cipher("AES.GCM.V4", @key),
                 old_key: cipher("AES.GCM.V4", @other_key)
               )

      assert message =~ "share the tag AES.GCM.V4"
    end

    test "rejects a key that is not 32 bytes" do
      assert {:error, message} =
               Vault.validate_ciphers(
                 default: cipher("AES.GCM.V4", :crypto.strong_rand_bytes(16))
               )

      assert message =~ "default key must be 32 bytes"
    end
  end

  describe "init/1" do
    test "stops the vault on an invalid cipher configuration" do
      config = [
        ciphers: [
          default: cipher("AES.GCM.V4", @key),
          old_key: cipher("AES.GCM.V4", @other_key)
        ]
      ]

      assert {:stop, "Vault ciphers with different keys share the tag AES.GCM.V4"} ==
               Vault.init(config)
    end

    test "keeps a valid configuration unchanged" do
      config = [ciphers: [default: cipher("AES.GCM.V4", @key)]]

      assert {:ok, config} == Vault.init(config)
    end
  end

  describe "decrypts_with_default?/1" do
    test "is true for ciphertext from the vault" do
      {:ok, ciphertext} = Vault.encrypt("secret")

      assert Vault.decrypts_with_default?(ciphertext)
    end

    test "is false for ciphertext under another cipher" do
      {_module, old_key_options} = Application.fetch_env!(:glific, Vault)[:ciphers][:old_key]
      {:ok, ciphertext} = GCM.encrypt("secret", old_key_options)

      refute Vault.decrypts_with_default?(ciphertext)
    end

    test "is false for bytes that are not ciphertext" do
      refute Vault.decrypts_with_default?("not ciphertext")
    end

    test "is false for input shorter than the tag header" do
      refute Vault.decrypts_with_default?("")
      refute Vault.decrypts_with_default?("x")
    end

    test "is false for ciphertext with the default tag that fails authentication" do
      {:ok, ciphertext} = Vault.encrypt("secret")
      tampered_ciphertext = tamper(ciphertext)

      refute Vault.decrypts_with_default?(tampered_ciphertext)
    end
  end

  describe "cipher_names/0" do
    test "lists the default cipher first" do
      assert [:default | _other_ciphers] = Vault.cipher_names()
    end
  end

  describe "decrypting_cipher/1" do
    test "names the default cipher for ciphertext from the vault" do
      {:ok, ciphertext} = Vault.encrypt("secret")

      assert :default == Vault.decrypting_cipher(ciphertext)
    end

    test "names the old key for ciphertext under it" do
      {_module, old_key_options} = Application.fetch_env!(:glific, Vault)[:ciphers][:old_key]
      {:ok, ciphertext} = GCM.encrypt("secret", old_key_options)

      assert :old_key == Vault.decrypting_cipher(ciphertext)
    end

    test "is nil for ciphertext that fails authentication" do
      {:ok, ciphertext} = Vault.encrypt("secret")

      assert nil == ciphertext |> tamper() |> Vault.decrypting_cipher()
    end

    test "is nil for bytes that are not ciphertext" do
      assert nil == Vault.decrypting_cipher("not ciphertext")
      assert nil == Vault.decrypting_cipher("")
    end
  end
end
