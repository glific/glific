defmodule Glific.Providers.Gupshup.PartnerAPITest do
  use Glific.DataCase

  alias Glific.{Caches, Partners, Partners.Saas}
  alias Glific.Providers.Gupshup.PartnerAPI

  @token_url "https://partner.gupshup.io/partner/app/Glific42/token"
  @app_preference_url "https://partner.gupshup.io/partner/app/Glific42/appPreference"
  @subscription_url "https://partner.gupshup.io/partner/app/Glific42/subscription"
  @templates_url "https://partner.gupshup.io/partner/app/Glific42/templates"

  @token_response %Tesla.Env{
    status: 200,
    body: Jason.encode!(%{"token" => %{"token" => "xyz456"}})
  }

  describe "Error.message/1" do
    test "formats an exception reason via Exception.message without crashing" do
      error = %PartnerAPI.Error{
        message: "Settings step failed",
        reason: %MatchError{term: {:error, "bad response"}}
      }

      result = Exception.message(error)
      assert result =~ "Settings step failed"
      assert result =~ "no match"
    end

    test "formats a non-exception struct reason via safe_inspect without crashing" do
      error = %PartnerAPI.Error{
        message: "Partner token fetch failed",
        reason: %{unexpected: :struct}
      }

      result = Exception.message(error)
      assert result =~ "Partner token fetch failed"
      assert result =~ "unexpected"
    end

    test "formats a string reason as-is" do
      error = %PartnerAPI.Error{message: "fetch failed", reason: "secret missing"}
      assert Exception.message(error) == "fetch failed reason: \"secret missing\""
    end
  end

  describe "apply_gupshup_settings/1" do
    test "calls enable_template_messaging and set_subscription even when the OTP template already exists",
         attrs do
      test_pid = self()

      Tesla.Mock.mock(fn
        %{method: :get, url: @token_url} ->
          @token_response

        %{method: :post, url: @templates_url} ->
          %Tesla.Env{
            status: 400,
            body:
              Jason.encode!(%{
                "message" =>
                  "Template Already exists with same namespace and elementName and languageCode"
              })
          }

        %{method: :put, url: @app_preference_url} ->
          send(test_pid, :enable_template_messaging_called)
          %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "success"})}

        %{method: :post, url: @subscription_url} ->
          send(test_pid, :set_subscription_called)
          %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "success"})}
      end)

      assert :ok = PartnerAPI.apply_gupshup_settings(attrs.organization_id)
      assert_received :enable_template_messaging_called
      assert_received :set_subscription_called
    end
  end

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

  describe "get_app_token/1" do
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
               PartnerAPI.get_app_token(organization_id)
    end

    test "sends the stored app token in both the token and Authorization headers",
         %{organization_id: organization_id} do
      Caches.set(organization_id, "partner_app_token", "cached-app-token")

      assert [{"token", "cached-app-token"}, {"Authorization", "cached-app-token"}] =
               PartnerAPI.headers(:app_token, org_id: organization_id)
    end

    test "app_authorization/1 returns the stored app token as is",
         %{organization_id: organization_id} do
      Caches.set(organization_id, "partner_app_token", "cached-app-token")

      assert {:ok, "cached-app-token"} = PartnerAPI.app_authorization(organization_id)
    end

    test "app_authorization/1 returns the error when no token is stored",
         %{organization_id: organization_id} do
      assert {:error, "Gupshup app token not found"} =
               PartnerAPI.app_authorization(organization_id)
    end

    test "reads the token from the Gupshup credential and caches it",
         %{organization_id: organization_id} do
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_app_token(organization_id)

      assert {:ok, "stored-app-token"} = Caches.get(organization_id, "partner_app_token")
    end

    test "returns an error when no token is stored", %{organization_id: organization_id} do
      assert {:error, "Gupshup app token not found"} =
               PartnerAPI.get_app_token(organization_id)
    end
  end

  describe "get_app_token/1 with universal tokens configured" do
    @mint_path "/partner/8814/auth/token"
    @revoke_path "/partner/8814/auth/revoke"

    setup %{organization_id: organization_id} do
      organization = Partners.get_organization!(organization_id)
      {:ok, cached_app_token} = Caches.get(organization_id, "partner_app_token")
      {:ok, cached_universal_token} = Caches.get(0, "universal_token")
      Caches.remove(organization_id, ["partner_app_token"])
      Caches.remove(0, ["universal_token"])

      Application.put_env(:glific, :gupshup_partner_id, "8814")
      Application.put_env(:glific, :gupshup_partner_req_plug, {Req.Test, PartnerAPI})
      # The token is minted inside the Cachex loader process, not the test process.
      Req.Test.set_req_test_to_shared()

      on_exit(fn ->
        Application.delete_env(:glific, :gupshup_partner_id)
        Application.delete_env(:glific, :gupshup_partner_req_plug)
        restore_cache(organization_id, "partner_app_token", cached_app_token)
        restore_cache(0, "universal_token", cached_universal_token)
        clear_organization_cache(organization)
      end)
    end

    test "mints a universal token, stores it encrypted and uses it as the app token",
         %{organization_id: organization_id} do
      Req.Test.stub(PartnerAPI, fn %{method: "POST", request_path: @mint_path} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = URI.decode_query(body)

        assert params["clientSecret"] ==
                 Application.get_env(:glific, :gupshup_partner_client_secret)

        assert params["name"] =~ "glific-"

        assert_in_delta String.to_integer(params["expiry"]),
                        System.system_time(:millisecond) + :timer.hours(25),
                        :timer.minutes(1)

        Req.Test.json(conn, %{"status" => "success", "token" => "ut"})
      end)

      assert {:ok, %{universal_token: "ut"}} =
               PartnerAPI.get_app_token(organization_id)

      assert {:ok, "ut"} = Caches.get(0, "universal_token")
      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert_in_delta ttl, :timer.hours(18), :timer.minutes(1)

      assert %{"universal_token" => encrypted_token, "universal_token_expires_at" => _} =
               Saas.isv_credentials()

      refute encrypted_token == "ut"
      assert decrypt(encrypted_token) == "ut"
    end

    test "reuses the stored universal token when the cache is empty",
         %{organization_id: organization_id} do
      store_universal_token("stored-ut", :timer.hours(20))
      Req.Test.stub(PartnerAPI, &flunk("unexpected Gupshup request #{&1.request_path}"))

      assert {:ok, %{universal_token: "stored-ut"}} =
               PartnerAPI.get_app_token(organization_id)

      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert_in_delta ttl, :timer.hours(13), :timer.minutes(1)
    end

    test "reuses a cached universal token", %{organization_id: organization_id} do
      Caches.set(0, "universal_token", "cached-ut")
      Req.Test.stub(PartnerAPI, &flunk("unexpected Gupshup request #{&1.request_path}"))

      assert {:ok, %{universal_token: "cached-ut"}} =
               PartnerAPI.get_app_token(organization_id)
    end

    test "app_authorization/1 returns the universal token as a Bearer value",
         %{organization_id: organization_id} do
      Caches.set(0, "universal_token", "cached-ut")

      assert {:ok, "Bearer cached-ut"} = PartnerAPI.app_authorization(organization_id)
    end

    test "sends the universal token only in the Authorization header",
         %{organization_id: organization_id} do
      Caches.set(0, "universal_token", "cached-ut")

      assert [{"Authorization", "Bearer cached-ut"}] =
               PartnerAPI.headers(:app_token, org_id: organization_id)
    end

    test "mints a new universal token when the stored one cannot be decrypted",
         %{organization_id: organization_id} do
      {:ok, _} =
        Saas.update_isv_credentials(%{
          "universal_token" => "not-a-ciphertext",
          "universal_token_expires_at" => System.system_time(:millisecond) + :timer.hours(240)
        })

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        Req.Test.json(conn, %{"token" => "fresh-ut"})
      end)

      assert {:ok, %{universal_token: "fresh-ut"}} =
               PartnerAPI.get_app_token(organization_id)
    end

    test "renews a universal token close to expiry and revokes the replaced one",
         %{organization_id: organization_id} do
      store_universal_token("old-ut", :timer.hours(3))
      test_pid = self()

      Req.Test.stub(PartnerAPI, fn
        %{request_path: @mint_path} = conn ->
          Req.Test.json(conn, %{"token" => "new-ut"})

        %{request_path: @revoke_path} = conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:revoked, URI.decode_query(body)["token"]})
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer new-ut"]
          Req.Test.json(conn, %{"status" => "success"})
      end)

      assert {:ok, %{universal_token: "new-ut"}} =
               PartnerAPI.get_app_token(organization_id)

      assert_received {:revoked, "old-ut"}
      assert decrypt(Saas.isv_credentials()["universal_token"]) == "new-ut"
    end

    test "keeps the new universal token when revoking the replaced one fails",
         %{organization_id: organization_id} do
      store_universal_token("old-ut", :timer.hours(3))

      Req.Test.stub(PartnerAPI, fn
        %{request_path: @mint_path} = conn ->
          Req.Test.json(conn, %{"token" => "new-ut"})

        %{request_path: @revoke_path} = conn ->
          Plug.Conn.send_resp(conn, 500, "error")
      end)

      assert {:ok, %{universal_token: "new-ut"}} =
               PartnerAPI.get_app_token(organization_id)
    end

    test "keeps using the current universal token when its renewal fails, retrying later",
         %{organization_id: organization_id} do
      store_universal_token("old-ut", :timer.hours(3))

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        Plug.Conn.send_resp(conn, 409, "limit reached")
      end)

      assert {:ok, %{universal_token: "old-ut"}} =
               PartnerAPI.get_app_token(organization_id)

      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert ttl <= :timer.minutes(15)
    end

    test "falls back to the stored app token when no universal token can be minted",
         %{organization_id: organization_id} do
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")
      test_pid = self()

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        send(test_pid, :minted)
        Plug.Conn.send_resp(conn, 500, "error")
      end)

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_app_token(organization_id)

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_app_token(organization_id)

      assert_received :minted
      refute_received :minted

      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert ttl <= :timer.minutes(15)
    end

    test "falls back to the stored app token when the mint response has no token",
         %{organization_id: organization_id} do
      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        Req.Test.json(conn, %{"status" => "success"})
      end)

      assert {:ok, %{partner_app_token: "stored-app-token"}} =
               PartnerAPI.get_app_token(organization_id)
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
      Saas.update_isv_credentials(%{
        "universal_token" => Base.encode64(ciphertext),
        "universal_token_expires_at" => System.system_time(:millisecond) + expires_in
      })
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
