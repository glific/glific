defmodule Glific.Vault do
  @moduledoc """
  Cloak Vault.

  Refuses to start when two ciphers share a tag but hold different keys, or when a key is not
  32 bytes, so a misconfigured key rotation stops the boot instead of failing every decrypt.
  """
  use Cloak.Vault, otp_app: :glific

  @key_bytes 32

  @impl GenServer
  def init(config) do
    case config |> Keyword.get(:ciphers, []) |> validate_ciphers() do
      :ok -> {:ok, config}
      {:error, reason} -> {:stop, reason}
    end
  end

  @doc "Whether the cipher the vault encrypts with can decrypt `ciphertext`."
  @spec decrypts_with_default?(binary()) :: boolean()
  def decrypts_with_default?(ciphertext) do
    # Cloak encrypts with the first configured cipher, whatever its name.
    {:ok, config} = Cloak.Vault.read_config(@table_name)
    [{_name, {module, opts}} | _ciphers] = config[:ciphers]

    # A failed GCM authentication comes back as {:ok, :error}, not as an error.
    case module.decrypt(ciphertext, opts) do
      {:ok, plaintext} when is_binary(plaintext) -> true
      _error -> false
    end
  rescue
    # Cloak raises on input shorter than its two-byte tag header.
    MatchError -> false
  end

  @doc "The configured cipher names, the one the vault encrypts with first."
  @spec cipher_names() :: [atom()]
  def cipher_names do
    {:ok, config} = Cloak.Vault.read_config(@table_name)
    Keyword.keys(config[:ciphers])
  end

  @doc "The name of the first configured cipher that decrypts `ciphertext`, or nil if none does."
  @spec decrypting_cipher(binary()) :: atom() | nil
  def decrypting_cipher(ciphertext) do
    {:ok, config} = Cloak.Vault.read_config(@table_name)

    Enum.find_value(config[:ciphers], fn {name, {module, opts}} ->
      case module.decrypt(ciphertext, opts) do
        {:ok, plaintext} when is_binary(plaintext) -> name
        _error -> nil
      end
    end)
  rescue
    MatchError -> nil
  end

  @doc "Checks that every cipher key is #{@key_bytes} bytes and that no tag is shared by two keys."
  @spec validate_ciphers(Keyword.t()) :: :ok | {:error, String.t()}
  def validate_ciphers(ciphers) do
    specs = Enum.map(ciphers, fn {name, {_module, opts}} -> {name, opts[:tag], opts[:key]} end)

    with :ok <- validate_key_sizes(specs) do
      validate_unique_tags(specs)
    end
  end

  @spec validate_key_sizes([{atom(), String.t(), binary()}]) :: :ok | {:error, String.t()}
  defp validate_key_sizes(specs) do
    case Enum.find(specs, fn {_name, _tag, key} -> byte_size(key) != @key_bytes end) do
      nil -> :ok
      {name, _tag, _key} -> {:error, "Vault cipher #{name} key must be #{@key_bytes} bytes"}
    end
  end

  @spec validate_unique_tags([{atom(), String.t(), binary()}]) :: :ok | {:error, String.t()}
  defp validate_unique_tags(specs) do
    specs
    |> Enum.group_by(fn {_name, tag, _key} -> tag end, fn {_name, _tag, key} -> key end)
    |> Enum.find(fn {_tag, keys} -> keys |> Enum.uniq() |> length() > 1 end)
    |> case do
      nil -> :ok
      {tag, _keys} -> {:error, "Vault ciphers with different keys share the tag #{tag}"}
    end
  end
end
