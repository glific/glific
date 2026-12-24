defmodule Glific.Providers.Gupshup.PartnerAPITest do
  use Glific.DataCase

  alias Glific.{Caches, Fixtures, Partners, Partners.Saas}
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

  describe "get_universal_token/0" do
    @mint_path "/partner/8814/auth/token"
    @revoke_path "/partner/8814/auth/revoke"

    setup %{organization_id: organization_id} do
      organization = Partners.get_organization!(organization_id)
      {:ok, cached_universal_token} = Caches.get(0, "universal_token")
      Caches.remove(0, ["universal_token"])

      Application.put_env(:glific, :gupshup_partner_id, "8814")
      Application.put_env(:glific, :gupshup_partner_req_plug, {Req.Test, PartnerAPI})
      # The token is minted inside the Cachex loader process, not the test process.
      Req.Test.set_req_test_to_shared()

      on_exit(fn ->
        Application.delete_env(:glific, :gupshup_partner_id)
        Application.delete_env(:glific, :gupshup_partner_req_plug)
        restore_cache(0, "universal_token", cached_universal_token)
        clear_organization_cache(organization)
      end)
    end

    test "mints a universal token, stores it encrypted and uses it as the app token" do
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

      assert {:ok, "ut"} = PartnerAPI.get_universal_token()

      assert {:ok, "ut"} = Caches.get(0, "universal_token")
      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert_in_delta ttl, :timer.hours(18), :timer.minutes(1)

      assert %{"universal_token" => encrypted_token, "universal_token_expires_at" => _} =
               Saas.isv_credentials()

      refute encrypted_token == "ut"
      assert decrypt(encrypted_token) == "ut"
    end

    test "reuses the stored universal token when the cache is empty" do
      store_universal_token("stored-ut", :timer.hours(20))
      Req.Test.stub(PartnerAPI, &flunk("unexpected Gupshup request #{&1.request_path}"))

      assert {:ok, "stored-ut"} = PartnerAPI.get_universal_token()

      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert_in_delta ttl, :timer.hours(13), :timer.minutes(1)
    end

    test "reuses a cached universal token" do
      Caches.set(0, "universal_token", "cached-ut")
      Req.Test.stub(PartnerAPI, &flunk("unexpected Gupshup request #{&1.request_path}"))

      assert {:ok, "cached-ut"} = PartnerAPI.get_universal_token()
    end

    test "mints a new universal token when the stored one cannot be decrypted" do
      {:ok, _} =
        Saas.update_isv_credentials(%{
          "universal_token" => "not-a-ciphertext",
          "universal_token_expires_at" => System.system_time(:millisecond) + :timer.hours(240)
        })

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        Req.Test.json(conn, %{"token" => "fresh-ut"})
      end)

      assert {:ok, "fresh-ut"} = PartnerAPI.get_universal_token()
    end

    test "renews a universal token close to expiry and revokes the replaced one" do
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

      assert {:ok, "new-ut"} = PartnerAPI.get_universal_token()

      assert_received {:revoked, "old-ut"}
      assert decrypt(Saas.isv_credentials()["universal_token"]) == "new-ut"
    end

    test "keeps the new universal token when revoking the replaced one fails" do
      store_universal_token("old-ut", :timer.hours(3))

      Req.Test.stub(PartnerAPI, fn
        %{request_path: @mint_path} = conn ->
          Req.Test.json(conn, %{"token" => "new-ut"})

        %{request_path: @revoke_path} = conn ->
          Plug.Conn.send_resp(conn, 500, "error")
      end)

      assert {:ok, "new-ut"} = PartnerAPI.get_universal_token()
    end

    test "keeps using the current universal token when its renewal fails, retrying later" do
      store_universal_token("old-ut", :timer.hours(3))

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        Plug.Conn.send_resp(conn, 409, "limit reached")
      end)

      assert {:ok, "old-ut"} = PartnerAPI.get_universal_token()

      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert ttl <= :timer.minutes(15)
    end

    test "returns an error and waits before minting again when no universal token can be minted" do
      test_pid = self()

      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        send(test_pid, :minted)
        Plug.Conn.send_resp(conn, 500, "error")
      end)

      assert {:error, :universal_token_unavailable} = PartnerAPI.get_universal_token()
      assert {:error, :universal_token_unavailable} = PartnerAPI.get_universal_token()

      assert_received :minted
      refute_received :minted

      {:ok, ttl} = Cachex.ttl(:glific_cache, {0, "universal_token"})
      assert ttl <= :timer.minutes(15)
    end

    test "returns an error when the mint response has no token" do
      Req.Test.stub(PartnerAPI, fn %{request_path: @mint_path} = conn ->
        Req.Test.json(conn, %{"status" => "success"})
      end)

      assert {:error, :universal_token_unavailable} = PartnerAPI.get_universal_token()
    end
  end

  describe "authorization/0 and headers/0" do
    setup do
      {:ok, cached_universal_token} = Caches.get(0, "universal_token")
      on_exit(fn -> restore_cache(0, "universal_token", cached_universal_token) end)
    end

    test "authorization/0 returns the universal token as a Bearer value" do
      Fixtures.set_universal_token("partner-ut")

      assert {:ok, "Bearer partner-ut"} = PartnerAPI.authorization()
    end

    test "headers/0 sends the universal token only in the Authorization header" do
      Fixtures.set_universal_token("partner-ut")

      assert [{"Authorization", "Bearer partner-ut"}] == PartnerAPI.headers()
    end

    test "returns an error and no headers when the universal token is not configured" do
      Fixtures.clear_universal_token()

      assert {:error, :universal_token_not_configured} = PartnerAPI.authorization()
      assert [] == PartnerAPI.headers()
    end

    test "sends the universal token on partner account calls" do
      Fixtures.set_universal_token("partner-ut")

      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/app-id-1/details"} = env ->
          assert Tesla.get_header(env, "Authorization") == "Bearer partner-ut"
          assert Tesla.get_header(env, "token") == nil
          %Tesla.Env{status: 200, body: Jason.encode!(%{"appDetails" => %{"id" => "app-id-1"}})}
      end)

      assert %{"id" => "app-id-1"} = PartnerAPI.fetch_gupshup_app_details(app_id: "app-id-1")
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
