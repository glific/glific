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

  @stale_error "A secret changed after this page was loaded. Reload the page and save again."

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

    test "restores each list item once when an item is added" do
      stored_secrets = %{"tokens" => ["aaaaaa", "bbbbbb"]}
      secrets = %{"tokens" => ["********", "********", "new-token"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["aaaaaa", "bbbbbb", "new-token"]}}
    end

    test "restores the item at the same position when another item is edited" do
      stored_secrets = %{"tokens" => ["alpha", "bravo"]}
      secrets = %{"tokens" => ["replacement", "********"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["replacement", "bravo"]}}
    end

    test "matches a moved list item to its stored value" do
      stored_secrets = %{"tokens" => ["first-token-value-1", "second-token-value"]}
      secrets = %{"tokens" => ["********alue", "a-brand-new-token"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) ==
               {:ok, %{"tokens" => ["second-token-value", "a-brand-new-token"]}}
    end

    test "refuses a moved item that matches several stored items" do
      stored_secrets = %{"tokens" => ["first-token-value-1", "aaaaaa", "bbbbbb"]}
      secrets = %{"tokens" => ["********", "********"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:error, @stale_error}
    end

    test "refuses a mask that no longer matches the stored secret" do
      stored_secrets = %{"api_key" => "rotated-api-key-value"}
      secrets = %{"api_key" => "********old1"}

      assert Credential.unmask_secrets(secrets, stored_secrets) == {:error, @stale_error}
    end

    test "leaves secrets alone when nothing is stored" do
      assert Credential.unmask_secrets(%{"api_key" => "key"}, nil) ==
               {:ok, %{"api_key" => "key"}}
    end
  end
end
