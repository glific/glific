defmodule Glific.Scripts.RotateKaapiApiKeysTest do
  use Glific.DataCase

  import Tesla.Mock

  alias Glific.{Caches, Fixtures, Partners}
  alias Glific.Scripts.RotateKaapiApiKeys

  @old_key "old-org-key"
  @new_key "new-org-key"
  @project_user %{project_id: 12, user_id: 7}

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

    test "creates a key with the superuser key, verifies it and stores it",
         %{organization_id: organization_id} do
      superuser_key = superuser_key()

      mock(fn
        %{method: :get, url: url} = env ->
          assert url =~ "/api/v1/apikeys/verify"
          assert api_key_header(env) in [@old_key, @new_key]
          %Tesla.Env{status: 200, body: %{data: @project_user}}

        %{method: :post, url: url, query: query} = env ->
          assert url =~ "/api/v1/apikeys"
          assert api_key_header(env) == superuser_key
          assert query == [project_id: 12, user_id: 7]
          %Tesla.Env{status: 200, body: %{data: %{key: @new_key}}}
      end)

      assert {:ok, @project_user} = RotateKaapiApiKeys.run(organization_id)
      assert stored_api_key(organization_id) == @new_key
    end

    test "keeps the old key and returns status and body when key creation fails",
         %{organization_id: organization_id} do
      mock(fn
        %{method: :get} -> %Tesla.Env{status: 200, body: %{data: @project_user}}
        %{method: :post} -> %Tesla.Env{status: 422, body: %{error: "boom"}}
      end)

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ "Kaapi HTTP 422"
      assert reason =~ "boom"
      assert stored_api_key(organization_id) == @old_key
    end

    test "keeps the old key when the new key belongs to a different project",
         %{organization_id: organization_id} do
      mock(fn
        %{method: :get} = env ->
          data =
            if api_key_header(env) == @old_key,
              do: @project_user,
              else: %{project_id: 99, user_id: 7}

          %Tesla.Env{status: 200, body: %{data: data}}

        %{method: :post} ->
          %Tesla.Env{status: 200, body: %{data: %{key: @new_key}}}
      end)

      assert {:error, "new key belongs to a different project"} =
               RotateKaapiApiKeys.run(organization_id)

      assert stored_api_key(organization_id) == @old_key
    end

    test "does not create a key when the current key fails verification",
         %{organization_id: organization_id} do
      mock(fn
        %{method: :get} -> %Tesla.Env{status: 401, body: %{error: "invalid key"}}
        %{method: :post} = env -> flunk("unexpected key creation #{env.url}")
      end)

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ "Kaapi HTTP 401"
      assert stored_api_key(organization_id) == @old_key
    end
  end

  test "run/1 returns an error for an organization without Kaapi credentials",
       %{organization_id: organization_id} do
    mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

    assert {:error, _reason} = RotateKaapiApiKeys.run(organization_id)
  end

  test "organization_ids/0 includes inactive Kaapi credentials",
       %{organization_id: organization_id} do
    credential = Fixtures.kaapi_credential_fixture(%{organization_id: organization_id})
    {:ok, _credential} = Partners.update_credential(credential, %{is_active: false})

    assert organization_id in RotateKaapiApiKeys.organization_ids()
  end

  describe "run_all/1" do
    setup :create_kaapi_credential

    test "rotates every organization and tallies the result",
         %{organization_id: organization_id} do
      mock(fn
        %{method: :get} -> %Tesla.Env{status: 200, body: %{data: @project_user}}
        %{method: :post} -> %Tesla.Env{status: 200, body: %{data: %{key: @new_key}}}
      end)

      other_organization_ids = RotateKaapiApiKeys.organization_ids() -- [organization_id]

      assert %{rotated: 1, failed: []} =
               RotateKaapiApiKeys.run_all(except: other_organization_ids, sleep_ms: 0)

      assert stored_api_key(organization_id) == @new_key
    end

    test "skips organizations listed in except", %{organization_id: organization_id} do
      mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

      assert %{rotated: 0, failed: []} =
               RotateKaapiApiKeys.run_all(
                 except: RotateKaapiApiKeys.organization_ids(),
                 sleep_ms: 0
               )

      assert stored_api_key(organization_id) == @old_key
    end

    test "rejects unknown options before rotating anything" do
      mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

      assert_raise ArgumentError, fn -> RotateKaapiApiKeys.run_all(dry_run: true) end
    end
  end

  defp create_kaapi_credential(%{organization_id: organization_id}) do
    Fixtures.kaapi_credential_fixture(%{organization_id: organization_id, api_key: @old_key})
    :ok
  end

  defp stored_api_key(organization_id) do
    {:ok, credential} =
      Partners.get_credential(%{organization_id: organization_id, shortcode: "kaapi"})

    credential.secrets["api_key"]
  end

  defp api_key_header(%Tesla.Env{headers: headers}) do
    {_name, value} = List.keyfind(headers, "X-API-KEY", 0)
    value
  end

  defp superuser_key,
    do: Application.fetch_env!(:glific, Glific.ThirdParty.Kaapi.ApiClient)[:kaapi_api_key]
end
