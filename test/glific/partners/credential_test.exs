defmodule Glific.Partners.CredentialTest do
  use ExUnit.Case, async: true

  alias Glific.Partners.Credential

  @stored_secrets %{
    "api_key" => "abcd1234efgh5678",
    "app_name" => "short",
    "enabled" => true,
    "port" => 5432,
    "jwt_signature_secrets" => [
      %{"name" => "Signing secret", "secret" => "0123456789abcdef0123456789abcdef"}
    ]
  }

  describe "mask_secrets/1" do
    test "masks strings, numbers and nested values, keeping booleans" do
      assert Credential.mask_secrets(@stored_secrets) == %{
               "api_key" => "abcd********5678",
               "app_name" => "*****",
               "enabled" => true,
               "port" => "********",
               "jwt_signature_secrets" => [
                 %{
                   "name" => "Sign******cret",
                   "secret" => "0123************************cdef"
                 }
               ]
             }
    end

    test "returns an empty map for nil secrets" do
      assert Credential.mask_secrets(nil) == %{}
    end
  end

  describe "unmask_secrets/2" do
    test "restores every value sent back masked" do
      masked_secrets = Credential.mask_secrets(@stored_secrets)

      assert Credential.unmask_secrets(masked_secrets, @stored_secrets) == @stored_secrets
    end

    test "keeps new values and restores the masked ones beside them" do
      secrets = %{
        "api_key" => "new-api-key-value",
        "app_name" => "*****",
        "jwt_signature_secrets" => [
          %{"name" => "Renamed", "secret" => "0123************************cdef"}
        ]
      }

      assert Credential.unmask_secrets(secrets, @stored_secrets) == %{
               "api_key" => "new-api-key-value",
               "app_name" => "short",
               "jwt_signature_secrets" => [
                 %{"name" => "Renamed", "secret" => "0123456789abcdef0123456789abcdef"}
               ]
             }
    end

    test "matches a moved list item to its stored value" do
      stored_secrets = %{"tokens" => ["first-token-value", "second-token-value"]}
      secrets = %{"tokens" => ["a-brand-new-token", "seco**********alue"]}

      assert Credential.unmask_secrets(secrets, stored_secrets) == %{
               "tokens" => ["a-brand-new-token", "second-token-value"]
             }
    end

    test "leaves secrets alone when nothing is stored" do
      assert Credential.unmask_secrets(%{"api_key" => "****"}, nil) == %{"api_key" => "****"}
    end
  end
end
