defmodule Glific.Providers.Gupshup.PartnerAPITest do
  use Glific.DataCase

  alias Glific.{Caches, Partners}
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
