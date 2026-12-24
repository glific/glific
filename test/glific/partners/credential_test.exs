defmodule Glific.Partners.CredentialTest do
  use ExUnit.Case, async: true

  alias Glific.Partners.Credential

  @signing_secret "0123456789abcdef0123456789abcdef"

  @stored_secrets %{
    "api_key" => "abcd1234efgh5678",
    "enabled" => true,
    "port" => 5432,
    "jwt_signature_secrets" => [%{"name" => "Signing secret", "secret" => @signing_secret}]
  }

  @stale_error "A secret still has the ******** mask in it. To change it, clear the field and type the whole new value. If you didn't edit it, reload the page and save again."

  describe "mask_secrets/2" do
    test "masks strings, numbers and nested values, keeping booleans" do
      assert Credential.mask_secrets(@stored_secrets) == %{
               "api_key" => "********",
               "enabled" => true,
               "port" => "********",
               "jwt_signature_secrets" => [%{"name" => "********", "secret" => "********cdef"}]
             }
    end

    test "leaves the provider's identifying fields unmasked" do
      secrets = %{"api_key" => "abcd1234efgh5678", "app_name" => "SampleNgoApp", "app_id" => "1"}

      assert Credential.mask_secrets(secrets, "gupshup") == %{
               "api_key" => "********",
               "app_name" => "SampleNgoApp",
               "app_id" => "1"
             }
    end

    test "masks a JSON key file fully" do
      service_account =
        ~s({"type": "service_account", "client_email": "bot@project.iam.gserviceaccount.com"})

      assert Credential.mask_secrets(%{"service_account" => service_account}) ==
               %{"service_account" => "********"}
    end

    test "returns an empty map for nil secrets" do
      assert Credential.mask_secrets(nil) == %{}
    end
  end

  describe "unmask_secrets/2" do
    test "restores every value sent back masked" do
      masked_secrets = Credential.mask_secrets(@stored_secrets)

      assert Credential.unmask_secrets(masked_secrets, @stored_secrets) == {:ok, @stored_secrets}
    end

    test "keeps new values and restores the masked ones beside them" do
      secrets = %{
        "api_key" => "new-api-key-value",
        "jwt_signature_secrets" => [%{"name" => "Renamed", "secret" => "********cdef"}]
      }

      assert Credential.unmask_secrets(secrets, @stored_secrets) ==
               {:ok,
                %{
                  "api_key" => "new-api-key-value",
                  "jwt_signature_secrets" => [%{"name" => "Renamed", "secret" => @signing_secret}]
                }}
    end

    test "restores each list item once when an item is added at the end" do
      stored_secrets = %{"tokens" => ["aaaaaa", "bbbbbb"]}
      secrets = %{"tokens" => ["********", "********", "new-token"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["aaaaaa", "bbbbbb", "new-token"]}}
    end

    test "restores each list item once when an item is added at the top" do
      stored_secrets = %{"tokens" => ["first-token-value-1", "second-token-value"]}
      secrets = %{"tokens" => ["new-token", "********ue-1", "********alue"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["new-token", "first-token-value-1", "second-token-value"]}}
    end

    test "does not use up a stored item for an edited item" do
      stored_secrets = %{"tokens" => ["first-token-value-1", "second-token-value"]}
      secrets = %{"tokens" => ["new-token", "********ue-1"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["new-token", "first-token-value-1"]}}
    end

    test "matches a moved list item to its stored value" do
      stored_secrets = %{"tokens" => ["first-token-value-1", "second-token-value"]}
      secrets = %{"tokens" => ["********alue", "a-brand-new-token"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["second-token-value", "a-brand-new-token"]}}
    end

    test "refuses to guess which of several identical masks was kept" do
      stored_secrets = %{"tokens" => ["alpha", "bravo"]}

      for tokens <- [["********"], ["replacement", "********"]] do
        assert Credential.unmask_secrets(%{"tokens" => tokens}, stored_secrets) ==
                 {:error, @stale_error}
      end
    end

    test "accepts repeated plain list items without masks" do
      stored_secrets = %{"flags" => [true, true], "names" => [nil, nil]}
      secrets = %{"flags" => [true], "names" => [nil]}

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:ok, secrets}
    end

    test "restores a JSON key file sent back masked" do
      stored_secrets = %{"service_account" => ~s({"type": "service_account"})}
      secrets = Credential.mask_secrets(stored_secrets)

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:ok, stored_secrets}
    end

    test "refuses to restore a renamed item when its mask fits several stored items" do
      stored_secrets = %{
        "keys" => [%{"name" => "A", "key" => "K1"}, %{"name" => "B", "key" => "K2"}]
      }

      secrets = %{"keys" => [%{"name" => "B2", "key" => "********"}]}

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:error, @stale_error}
    end

    test "restores a renamed item from the one stored item its mask fits" do
      stored_secrets = %{
        "keys" => [
          %{"name" => "A", "key" => "first-signing-key-1111"},
          %{"name" => "B", "key" => "second-signing-key-2222"}
        ]
      }

      secrets = %{"keys" => [%{"name" => "B2", "key" => "********2222"}]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"keys" => [%{"name" => "B2", "key" => "second-signing-key-2222"}]}}
    end

    test "saves a long new secret that starts with asterisks" do
      secret = "********replacement-signing-secret-0123456789"

      assert Credential.unmask_secrets(%{"secret" => secret}, %{"secret" => "old"}) ==
               {:ok, %{"secret" => secret}}
    end

    test "refuses a mask that no longer matches the stored secret" do
      stored_secrets = %{"api_key" => "rotated-api-key-value"}
      secrets = %{"api_key" => "********old1"}

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:error, @stale_error}
    end

    test "refuses a mask with text typed after it" do
      stored_secrets = %{"token" => "df"}

      assert Credential.unmask_secrets(%{"token" => "********aaa"}, stored_secrets) ==
               {:error, @stale_error}
    end

    test "refuses a mask when no secrets are stored" do
      assert Credential.unmask_secrets(%{"api_key" => "********abcd"}, nil) ==
               {:error, @stale_error}
    end

    test "accepts a restored secret that starts with asterisks" do
      stored_secrets = %{"password" => "********real-password-value"}
      secrets = Credential.mask_secrets(stored_secrets)

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:ok, stored_secrets}
    end

    test "leaves secrets alone when nothing is stored" do
      assert Credential.unmask_secrets(%{"api_key" => "key"}, nil) ==
               {:ok, %{"api_key" => "key"}}
    end
  end
end
