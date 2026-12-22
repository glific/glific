defmodule Glific.Scripts.RotateKaapiApiKeysTest do
  use Glific.DataCase

  import Tesla.Mock

  alias Glific.{Caches, Fixtures, Partners}
  alias Glific.Scripts.RotateKaapiApiKeys

  @old_key "ApiKey oldprefix0000000000000oldsecret"
  @new_key "ApiKey newprefix0000000000000newsecret"
  @old_key_id "11111111-1111-1111-1111-111111111111"
  @new_key_id "22222222-2222-2222-2222-222222222222"
  @other_key_id "33333333-3333-3333-3333-333333333333"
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

    test "creates a key with the superuser key, stores it and revokes the old key",
         %{organization_id: organization_id} do
      superuser_key = superuser_key()
      mock_kaapi(create_key: superuser_key)

      assert {:ok, @project_user} = RotateKaapiApiKeys.run(organization_id)
      assert stored_api_key(organization_id) == @new_key
      assert_received {:deleted, @old_key_id, @new_key}
      refute_received {:deleted, @other_key_id, _api_key}
    end

    test "keeps the old key and returns status and body when key creation fails",
         %{organization_id: organization_id} do
      mock_kaapi(create: %Tesla.Env{status: 422, body: %{error: "boom"}})

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ "Kaapi HTTP 422"
      assert reason =~ "boom"
      assert stored_api_key(organization_id) == @old_key
      refute_received {:deleted, _key_id, _api_key}
    end

    test "keeps the old key when the new key belongs to a different project",
         %{organization_id: organization_id} do
      mock_kaapi(new_key_project_user: %{project_id: 99, user_id: 7})

      assert {:error, "new key belongs to a different project"} =
               RotateKaapiApiKeys.run(organization_id)

      assert stored_api_key(organization_id) == @old_key
      refute_received {:deleted, _key_id, _api_key}
    end

    test "does not create a key when the current key fails verification",
         %{organization_id: organization_id} do
      mock_kaapi(verify: %Tesla.Env{status: 401, body: %{error: "invalid key"}})

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ "Kaapi HTTP 401"
      assert stored_api_key(organization_id) == @old_key
      refute_received {:created, _api_key}
    end

    test "keeps the new key and reports when the old key cannot be revoked",
         %{organization_id: organization_id} do
      mock_kaapi(delete: %Tesla.Env{status: 403, body: %{error: "forbidden"}})

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ "new key saved, old key not revoked"
      assert reason =~ "Kaapi HTTP 403"
      assert stored_api_key(organization_id) == @new_key
    end

    test "keeps the new key and reports when the old key is not in the project",
         %{organization_id: organization_id} do
      mock_kaapi(api_keys: [api_key_entry(@new_key_id, "newprefix0000000000000")])

      assert {:error, "new key saved, old key not found in project keys"} =
               RotateKaapiApiKeys.run(organization_id)

      assert stored_api_key(organization_id) == @new_key
      refute_received {:deleted, _key_id, _api_key}
    end

    test "keeps the new key and reports an unexpected list response",
         %{organization_id: organization_id} do
      mock_kaapi(list: %Tesla.Env{status: 200, body: %{data: nil}})

      assert {:error, "new key saved, unexpected list response: [:data]"} =
               RotateKaapiApiKeys.run(organization_id)

      assert stored_api_key(organization_id) == @new_key
    end

    test "keeps the old key when the verify response is unexpected",
         %{organization_id: organization_id} do
      mock_kaapi(verify: %Tesla.Env{status: 200, body: %{data: %{}}})

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ "unexpected verify response"
      refute_received {:created, _api_key}
      assert stored_api_key(organization_id) == @old_key
    end

    test "keeps the old key and lists only field names when the create response is unexpected",
         %{organization_id: organization_id} do
      mock_kaapi(create: %Tesla.Env{status: 201, body: %{data: %{id: @new_key_id}}})

      assert {:error, "unexpected create response, fields: %{data: [:id]}"} =
               RotateKaapiApiKeys.run(organization_id)

      assert stored_api_key(organization_id) == @old_key
    end

    test "returns the transport error when Kaapi is unreachable",
         %{organization_id: organization_id} do
      mock_kaapi(verify: {:error, :closed})

      assert {:error, reason} = RotateKaapiApiKeys.run(organization_id)
      assert reason =~ ":closed"
      assert stored_api_key(organization_id) == @old_key
    end
  end

  test "run/1 returns an error when the stored Kaapi key is empty",
       %{organization_id: organization_id} do
    Fixtures.kaapi_credential_fixture(%{organization_id: organization_id, api_key: ""})
    mock(fn env -> flunk("unexpected Kaapi request #{env.url}") end)

    assert {:error, "no Kaapi api_key stored"} = RotateKaapiApiKeys.run(organization_id)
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
      mock_kaapi()
      other_organization_ids = RotateKaapiApiKeys.organization_ids() -- [organization_id]

      assert %{rotated: 1, failed: []} =
               RotateKaapiApiKeys.run_all(except: other_organization_ids, sleep_ms: 0)

      assert stored_api_key(organization_id) == @new_key
    end

    test "lists an organization whose rotation fails",
         %{organization_id: organization_id} do
      mock_kaapi(verify: %Tesla.Env{status: 401, body: %{error: "invalid key"}})
      other_organization_ids = RotateKaapiApiKeys.organization_ids() -- [organization_id]

      assert %{rotated: 0, failed: [%{organization_id: ^organization_id, reason: reason}]} =
               RotateKaapiApiKeys.run_all(except: other_organization_ids, sleep_ms: 0)

      assert reason =~ "Kaapi HTTP 401"
    end

    test "lists an organization whose rotation raises",
         %{organization_id: organization_id} do
      mock(fn _env -> raise "kaapi unreachable" end)
      other_organization_ids = RotateKaapiApiKeys.organization_ids() -- [organization_id]

      assert %{
               rotated: 0,
               failed: [%{organization_id: ^organization_id, reason: "kaapi unreachable"}]
             } = RotateKaapiApiKeys.run_all(except: other_organization_ids, sleep_ms: 0)

      assert stored_api_key(organization_id) == @old_key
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

  defp mock_kaapi(opts \\ []) do
    test_pid = self()

    api_keys =
      Keyword.get(opts, :api_keys, [
        api_key_entry(@other_key_id, "otherprefix00000000000"),
        api_key_entry(@old_key_id, "oldprefix0000000000000"),
        api_key_entry(@new_key_id, "newprefix0000000000000")
      ])

    mock(fn
      %{method: :get, url: url} = env ->
        cond do
          String.ends_with?(url, "/api/v1/apikeys/verify") ->
            verify_response(env, opts)

          String.ends_with?(url, "/api/v1/apikeys") ->
            assert api_key_header(env) == @new_key
            Keyword.get(opts, :list, %Tesla.Env{status: 200, body: %{data: api_keys}})
        end

      %{method: :post, url: url, query: query} = env ->
        assert String.ends_with?(url, "/api/v1/apikeys")
        assert query == [project_id: 12, user_id: 7]

        if superuser_key = opts[:create_key],
          do: assert(api_key_header(env) == superuser_key)

        send(test_pid, {:created, api_key_header(env)})

        Keyword.get(opts, :create, %Tesla.Env{
          status: 201,
          body: %{data: %{id: @new_key_id, key: @new_key}}
        })

      %{method: :delete, url: url} = env ->
        key_id = url |> String.split("/") |> List.last()
        send(test_pid, {:deleted, key_id, api_key_header(env)})
        Keyword.get(opts, :delete, %Tesla.Env{status: 200, body: %{data: %{message: "ok"}}})
    end)
  end

  defp verify_response(env, opts) do
    case {api_key_header(env), opts[:verify]} do
      {@old_key, nil} ->
        %Tesla.Env{status: 200, body: %{data: @project_user}}

      {@old_key, response} ->
        response

      {@new_key, _response} ->
        %Tesla.Env{
          status: 200,
          body: %{data: Keyword.get(opts, :new_key_project_user, @project_user)}
        }
    end
  end

  defp api_key_entry(key_id, key_prefix),
    do: %{id: key_id, key_prefix: key_prefix, project_id: 12, user_id: 7}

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
