defmodule Glific.Providers.Gupshup.PartnerAPITest do
  use Glific.DataCase

  alias Glific.{Caches, Partners, Partners.Saas}
  alias Glific.Providers.Gupshup.PartnerAPI

  describe "get_library_templates/1" do
    test "returns the template library on a successful response", attrs do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
          }

        %{
          method: :get,
          url: "https://partner.gupshup.io/partner/app/Glific42/template/metalibrary"
        } ->
          %Tesla.Env{
            status: 200,
            body:
              Jason.encode!(%{
                "templates" => [
                  %{
                    "elementName" => "welcome_offer",
                    "category" => "MARKETING",
                    "data" => "Hello {{1}}, welcome to our store!",
                    "industry" => "retail",
                    "languageCode" => "en",
                    "topic" => "welcome",
                    "usecase" => "onboarding",
                    "containerMeta" => %{"buttons" => []}
                  }
                ]
              })
          }
      end)

      assert {:ok, %{"templates" => [template]}} =
               PartnerAPI.get_library_templates(attrs.organization_id)

      assert template["elementName"] == "welcome_offer"
      assert template["languageCode"] == "en"
    end

    test "requests the catalog with no query filters", attrs do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
          }

        %{method: :get, query: query} ->
          assert query == []

          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"templates" => []})
          }
      end)

      assert {:ok, %{"templates" => []}} = PartnerAPI.get_library_templates(attrs.organization_id)
    end

    test "returns a safe-inspected error on a 4xx response", attrs do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
          }

        %{
          method: :get,
          url: "https://partner.gupshup.io/partner/app/Glific42/template/metalibrary"
        } ->
          %Tesla.Env{
            status: 400,
            body: Jason.encode!(%{"message" => "Invalid request"})
          }
      end)

      assert {:error, message} = PartnerAPI.get_library_templates(attrs.organization_id)
      assert message =~ "400"
      assert message =~ "Invalid request"
    end

    test "falls back to a safe-inspected error when the response body isn't decodable JSON",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
          }

        %{
          method: :get,
          url: "https://partner.gupshup.io/partner/app/Glific42/template/metalibrary"
        } ->
          %Tesla.Env{status: 500, body: "internal server error"}
      end)

      assert {:error, message} = PartnerAPI.get_library_templates(attrs.organization_id)
      assert message =~ "500"
      assert message =~ "internal server error"
    end

    test "returns a friendly error instead of the raw tuple when the request times out",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
          }

        %{
          method: :get,
          url: "https://partner.gupshup.io/partner/app/Glific42/template/metalibrary"
        } ->
          {:error, :timeout}
      end)

      assert {:error, message} = PartnerAPI.get_library_templates(attrs.organization_id)
      assert message == "Gupshup partner API request timed out, please try again"
    end

    test "sets a 30s receive timeout on the metalibrary request instead of Hackney's 5s default",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
          }

        %{
          method: :get,
          url: "https://partner.gupshup.io/partner/app/Glific42/template/metalibrary",
          opts: opts
        } ->
          assert opts[:adapter] == [recv_timeout: 30_000]

          %Tesla.Env{status: 200, body: Jason.encode!(%{"templates" => []})}
      end)

      assert {:ok, %{"templates" => []}} = PartnerAPI.get_library_templates(attrs.organization_id)
    end
  end

  describe "get_partner_app_token/1" do
    setup %{organization_id: organization_id} do
      organization = Partners.get_organization!(organization_id)
      {:ok, cached_app_token} = Caches.get(organization_id, "partner_app_token")
      Caches.remove(organization_id, ["partner_app_token"])

      on_exit(fn ->
        restore_cache(organization_id, "partner_app_token", cached_app_token)
        clear_organization_cache(organization)
      end)

      Tesla.Mock.mock(fn env -> flunk("unexpected Gupshup request #{env.url}") end)
      :ok
    end

    test "returns the cached token", %{organization_id: organization_id} do
      Caches.set(organization_id, "partner_app_token", "cached-app-token")

      assert {:ok, %{partner_app_token: "cached-app-token"}} =
               PartnerAPI.get_partner_app_token(organization_id)
    end

    test "reads the token from the Gupshup credential and caches it",
         %{organization_id: organization_id} do
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      assert {:ok, "stored-app-token"} = Caches.get(organization_id, "partner_app_token")
    end

    test "returns an error when no token is stored", %{organization_id: organization_id} do
      assert {:error, "Gupshup app token not found"} =
               PartnerAPI.get_partner_app_token(organization_id)
    end
  end

  describe "get_partner_app_token/1 with universal tokens configured" do
    setup %{organization_id: organization_id} do
      organization = Partners.get_organization!(organization_id)
      {:ok, cached_app_token} = Caches.get(organization_id, "partner_app_token")
      {:ok, cached_universal_token} = Caches.get(0, "universal_token")
      Caches.remove(organization_id, ["partner_app_token"])
      Caches.remove(0, ["universal_token"])

      Application.put_env(:glific, :gupshup_partner_id, "8814")

      on_exit(fn ->
        Application.delete_env(:glific, :gupshup_partner_id)
        restore_cache(organization_id, "partner_app_token", cached_app_token)
        restore_cache(0, "universal_token", cached_universal_token)
        clear_organization_cache(organization)
      end)
    end

    test "mints a universal token, then a universal app token, and caches both",
         %{organization_id: organization_id} do
      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/8814/auth/token", body: body} ->
          params = URI.decode_query(body)

          assert params["clientSecret"] ==
                   Application.get_env(:glific, :gupshup_partner_client_secret)

          assert params["name"] =~ "glific-"

          assert_in_delta String.to_integer(params["expiry"]),
                          System.system_time(:millisecond) + :timer.hours(24 * 59),
                          :timer.minutes(1)

          %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "success", "token" => "ut"})}

        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} = env ->
          assert Tesla.get_header(env, "Authorization") == "Bearer ut"
          assert URI.decode_query(env.body)["name"] =~ "glific-"

          %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "success", "token" => "uat"})}
      end)

      assert {:ok, %{partner_app_token: "Bearer uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      assert {:ok, "Bearer uat"} = Caches.get(organization_id, "partner_app_token")
      assert {:ok, "ut"} = Caches.get(0, "universal_token")

      assert %{"universal_token" => encrypted_token, "universal_token_expires_at" => _} =
               Saas.isv_credentials()

      refute encrypted_token == "ut"
      assert decrypt(encrypted_token) == "ut"

      {:ok, app_token_ttl} = Cachex.ttl(:glific_cache, {organization_id, "partner_app_token"})
      assert app_token_ttl > :timer.hours(20) - :timer.minutes(1)
      assert app_token_ttl <= :timer.hours(23)

      assert %{
               "universal_app_token" => "Bearer uat",
               "universal_app_token_refresh_at" => refresh_at
             } = gupshup_secrets(organization_id)

      assert_in_delta refresh_at,
                      System.system_time(:millisecond) + app_token_ttl,
                      :timer.minutes(1)
    end

    test "reuses the stored universal app token when the cache is empty",
         %{organization_id: organization_id} do
      {:ok, _} =
        Partners.put_gupshup_universal_app_token(
          organization_id,
          "Bearer stored-uat",
          System.system_time(:millisecond) + :timer.hours(10)
        )

      Tesla.Mock.mock_global(fn env -> flunk("unexpected Gupshup request #{env.url}") end)

      assert {:ok, %{partner_app_token: "Bearer stored-uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      {:ok, app_token_ttl} = Cachex.ttl(:glific_cache, {organization_id, "partner_app_token"})
      assert app_token_ttl <= :timer.hours(10)
      assert app_token_ttl > :timer.hours(10) - :timer.minutes(1)
    end

    test "mints a new universal app token once the stored one is due for renewal",
         %{organization_id: organization_id} do
      store_universal_token("ut", :timer.hours(24 * 30))

      {:ok, _} =
        Partners.put_gupshup_universal_app_token(
          organization_id,
          "Bearer old-uat",
          System.system_time(:millisecond) - 1
        )

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "new-uat"})}
      end)

      assert {:ok, %{partner_app_token: "Bearer new-uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      assert %{"universal_app_token" => "Bearer new-uat"} = gupshup_secrets(organization_id)
    end

    test "mints a new universal token when the stored one cannot be decrypted",
         %{organization_id: organization_id} do
      {:ok, _} =
        Saas.update_isv_credentials(
          &Map.merge(&1, %{
            "universal_token" => "not-a-ciphertext",
            "universal_token_expires_at" => System.system_time(:millisecond) + :timer.hours(720)
          })
        )

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/8814/auth/token"} ->
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "fresh-ut"})}

        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} = env ->
          assert Tesla.get_header(env, "Authorization") == "Bearer fresh-ut"
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "uat"})}
      end)

      assert {:ok, %{partner_app_token: "Bearer uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)
    end

    test "reuses the stored universal token when the cache is empty",
         %{organization_id: organization_id} do
      store_universal_token("stored-ut", :timer.hours(24 * 30))

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} = env ->
          assert Tesla.get_header(env, "Authorization") == "Bearer stored-ut"
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "uat"})}
      end)

      assert {:ok, %{partner_app_token: "Bearer uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      assert {:ok, "stored-ut"} = Caches.get(0, "universal_token")
    end

    test "mints a new universal token when the stored one is close to expiry",
         %{organization_id: organization_id} do
      store_universal_token("expiring-ut", :timer.hours(24))

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/8814/auth/token"} ->
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "fresh-ut"})}

        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} = env ->
          assert Tesla.get_header(env, "Authorization") == "Bearer fresh-ut"
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "uat"})}
      end)

      assert {:ok, %{partner_app_token: "Bearer uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      assert decrypt(Saas.isv_credentials()["universal_token"]) == "fresh-ut"
    end

    test "reuses a cached universal token", %{organization_id: organization_id} do
      Caches.set(0, "universal_token", "cached-ut")

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} = env ->
          assert Tesla.get_header(env, "Authorization") == "Bearer cached-ut"
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => "uat"})}
      end)

      assert {:ok, %{partner_app_token: "Bearer uat"}} =
               PartnerAPI.get_partner_app_token(organization_id)
    end

    test "falls back to the stored app token when the mint fails, caching it only briefly",
         %{organization_id: organization_id} do
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/8814/auth/token"} ->
          %Tesla.Env{status: 403, body: Jason.encode!(%{"status" => "error"})}
      end)

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      {:ok, ttl} = Cachex.ttl(:glific_cache, {organization_id, "partner_app_token"})
      assert ttl <= :timer.minutes(5)
    end

    test "drops the cached and stored universal token when the app token mint is unauthorised",
         %{organization_id: organization_id} do
      store_universal_token("revoked-ut", :timer.hours(24 * 30))
      Caches.set(0, "universal_token", "revoked-ut")
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{status: 401, body: "{}"}
      end)

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_partner_app_token(organization_id)

      assert {:ok, false} = Caches.get(0, "universal_token")
      refute Map.has_key?(Saas.isv_credentials(), "universal_token")
    end

    test "falls back to the stored app token when the mint response has no token",
         %{organization_id: organization_id} do
      Caches.set(0, "universal_token", "cached-ut")
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      Tesla.Mock.mock_global(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/app/Glific42/token"} ->
          %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "success"})}
      end)

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_partner_app_token(organization_id)
    end
  end

  describe "request_partner_app_token/1" do
    setup do
      {:ok, cached_partner_token} = Caches.get(0, "partner_token")
      Caches.set(0, "partner_token", "cached-partner-token")
      on_exit(fn -> restore_cache(0, "partner_token", cached_partner_token) end)
    end

    test "returns the app token from Gupshup", %{organization_id: organization_id} do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/token"} = env ->
          assert Tesla.get_header(env, "Authorization") == "cached-partner-token"
          %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => %{"token" => "app-token"}})}
      end)

      assert {:ok, "app-token"} = PartnerAPI.request_partner_app_token(organization_id)
    end

    test "returns an error when the response has no token", %{organization_id: organization_id} do
      Tesla.Mock.mock(fn %{method: :get} ->
        %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "success"})}
      end)

      assert {:error, "Partner app token missing in Gupshup response"} =
               PartnerAPI.request_partner_app_token(organization_id)
    end

    test "returns an error when Gupshup rejects the request", %{organization_id: organization_id} do
      Tesla.Mock.mock(fn %{method: :get} ->
        %Tesla.Env{status: 403, body: Jason.encode!(%{"message" => "Forbidden"})}
      end)

      assert {:error, "Could not fetch the partner app token" <> _} =
               PartnerAPI.request_partner_app_token(organization_id)
    end
  end

  defp decrypt(encrypted_token) do
    {:ok, token} = encrypted_token |> Base.decode64!() |> Glific.Vault.decrypt()
    token
  end

  defp store_universal_token(token, expires_in) do
    {:ok, ciphertext} = Glific.Vault.encrypt(token)

    {:ok, _} =
      Saas.update_isv_credentials(
        &Map.merge(&1, %{
          "universal_token" => Base.encode64(ciphertext),
          "universal_token_expires_at" => System.system_time(:millisecond) + expires_in
        })
      )
  end

  defp gupshup_secrets(organization_id) do
    {:ok, credential} =
      Partners.get_credential(%{organization_id: organization_id, shortcode: "gupshup"})

    credential.secrets
  end

  defp restore_cache(organization_id, key, value) when is_binary(value),
    do: Caches.set(organization_id, key, value)

  defp restore_cache(organization_id, key, _value), do: Caches.remove(organization_id, [key])

  # on_exit runs outside the sandbox, so clear the cached organization without touching the DB.
  defp clear_organization_cache(organization) do
    Caches.remove(0, [
      {:organization, organization.id},
      {:organization, organization.shortcode},
      "organization_services"
    ])
  end
end
