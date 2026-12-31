defmodule Glific.Scripts.UpdateKaapiProviderKeysTest do
  use Glific.DataCase

  import Tesla.Mock

  alias Glific.{Caches, Fixtures, Partners}
  alias Glific.Scripts.UpdateKaapiProviderKeys

  @org_key "ApiKey org-kaapi-key"

  setup %{organization_id: organization_id} do
    organization = Partners.get_organization!(organization_id)

    on_exit(fn ->
      Caches.remove(0, [
        {:organization, organization.id},
        {:organization, organization.shortcode},
        "organization_services"
      ])
    end)

    :ok
  end

  describe "run/1" do
    setup :create_kaapi_credential

    test "pushes the env Google and OpenAI keys with the organization's Kaapi key",
         %{organization_id: organization_id} do
      mock_kaapi()

      assert :ok = UpdateKaapiProviderKeys.run(organization_id)

      assert_received {:patched, @org_key,
                       %{"provider" => "google", "credential" => %{"google" => google}}}

      assert google["api_key"] == Glific.get_google_api_key()

      assert_received {:patched, @org_key,
                       %{"provider" => "openai", "credential" => %{"openai" => openai}}}

      assert openai["api_key"] == Glific.get_open_ai_key()
    end

    test "still updates OpenAI and returns the error when the Google update fails",
         %{organization_id: organization_id} do
      mock_kaapi(fail_provider: "google")

      assert {:error, reason} = UpdateKaapiProviderKeys.run(organization_id)
      assert reason =~ "google"
      refute reason =~ "openai"
      assert_received {:patched, _api_key, %{"provider" => "openai"}}
    end
  end

  test "run/1 returns an error for an organization without Kaapi credentials",
       %{organization_id: organization_id} do
    mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

    assert {:error, _reason} = UpdateKaapiProviderKeys.run(organization_id)
  end

  test "organization_ids/0 skips inactive Kaapi credentials",
       %{organization_id: organization_id} do
    credential = Fixtures.kaapi_credential_fixture(%{organization_id: organization_id})
    {:ok, _credential} = Partners.update_credential(credential, %{is_active: false})

    refute organization_id in UpdateKaapiProviderKeys.organization_ids()
  end

  describe "run_all/1" do
    setup :create_kaapi_credential

    test "updates every organization and tallies the result",
         %{organization_id: organization_id} do
      mock_kaapi()
      other_organization_ids = UpdateKaapiProviderKeys.organization_ids() -- [organization_id]

      assert %{updated: 1, failed: []} =
               UpdateKaapiProviderKeys.run_all(except: other_organization_ids, sleep_ms: 0)
    end

    test "lists an organization whose update fails",
         %{organization_id: organization_id} do
      mock_kaapi(fail_provider: "google")
      other_organization_ids = UpdateKaapiProviderKeys.organization_ids() -- [organization_id]

      assert %{updated: 0, failed: [%{organization_id: ^organization_id, reason: reason}]} =
               UpdateKaapiProviderKeys.run_all(except: other_organization_ids, sleep_ms: 0)

      assert reason =~ "google"
    end

    test "lists an organization whose update raises",
         %{organization_id: organization_id} do
      mock(fn _env -> raise "kaapi unreachable" end)
      other_organization_ids = UpdateKaapiProviderKeys.organization_ids() -- [organization_id]

      assert %{
               updated: 0,
               failed: [%{organization_id: ^organization_id, reason: "kaapi unreachable"}]
             } = UpdateKaapiProviderKeys.run_all(except: other_organization_ids, sleep_ms: 0)
    end

    test "skips organizations listed in except" do
      mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

      assert %{updated: 0, failed: []} =
               UpdateKaapiProviderKeys.run_all(
                 except: UpdateKaapiProviderKeys.organization_ids(),
                 sleep_ms: 0
               )
    end

    test "rejects unknown options before updating anything" do
      mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

      assert_raise ArgumentError, fn -> UpdateKaapiProviderKeys.run_all(dry_run: true) end
    end
  end

  defp mock_kaapi(opts \\ []) do
    test_pid = self()

    mock(fn %{method: :patch, url: url, body: body} = env ->
      assert String.ends_with?(url, "/api/v1/credentials")
      params = Jason.decode!(body)
      send(test_pid, {:patched, api_key_header(env), params})

      if params["provider"] == opts[:fail_provider],
        do: %Tesla.Env{status: 422, body: %{error: "rejected"}},
        else: %Tesla.Env{status: 200, body: %{success: true}}
    end)
  end

  defp create_kaapi_credential(%{organization_id: organization_id}) do
    Fixtures.kaapi_credential_fixture(%{organization_id: organization_id, api_key: @org_key})
    :ok
  end

  defp api_key_header(%Tesla.Env{headers: headers}) do
    {_name, value} = List.keyfind(headers, "X-API-KEY", 0)
    value
  end
end
