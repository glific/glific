defmodule Glific.Scripts.BackfillGupshupAppTokenTest do
  use Glific.DataCase

  import ExUnit.CaptureLog
  require Logger

  alias Glific.{Caches, Partners, Partners.Credential, Repo}
  alias Glific.Scripts.BackfillGupshupAppToken

  setup %{organization_id: organization_id} do
    organization = Partners.get_organization!(organization_id)
    {:ok, cached_partner_token} = Caches.get(0, "partner_token")
    Caches.set(0, "partner_token", "cached-partner-token")

    on_exit(fn ->
      if is_binary(cached_partner_token),
        do: Caches.set(0, "partner_token", cached_partner_token),
        else: Caches.remove(0, ["partner_token"])

      Caches.remove(0, [
        {:organization, organization.id},
        {:organization, organization.shortcode},
        "organization_services"
      ])
    end)

    :ok
  end

  test "run/2 fetches and stores the app token", %{organization_id: organization_id} do
    mock_token_response("fetched-app-token")

    assert :stored = BackfillGupshupAppToken.run(organization_id)
    assert stored_app_token(organization_id) == "fetched-app-token"
  end

  test "run/2 skips an organization that already has a token unless forced",
       %{organization_id: organization_id} do
    {:ok, _} = Partners.put_gupshup_app_token(organization_id, "existing-app-token")
    mock_token_response("fetched-app-token")

    assert :skipped = BackfillGupshupAppToken.run(organization_id)
    assert stored_app_token(organization_id) == "existing-app-token"

    assert :stored = BackfillGupshupAppToken.run(organization_id, force: true)
    assert stored_app_token(organization_id) == "fetched-app-token"
  end

  test "run/2 returns the error and stores nothing when Gupshup fails",
       %{organization_id: organization_id} do
    Tesla.Mock.mock(fn %{method: :get} ->
      %Tesla.Env{status: 403, body: Jason.encode!(%{"message" => "Forbidden"})}
    end)

    assert {:error, _reason} = BackfillGupshupAppToken.run(organization_id)
    assert stored_app_token(organization_id) == nil
  end

  test "run/2 does not call Gupshup when the app id is not set",
       %{organization_id: organization_id} do
    {:ok, credential} =
      Partners.get_credential(%{organization_id: organization_id, shortcode: "gupshup"})

    {:ok, _} =
      credential
      |> Credential.changeset(%{secrets: Map.put(credential.secrets, "app_id", "NA")})
      |> Repo.update()

    Tesla.Mock.mock(fn env -> flunk("unexpected Gupshup request #{env.url}") end)

    assert {:error, _reason} = BackfillGupshupAppToken.run(organization_id)
  end

  test "run_all/1 stores tokens and missing/0 no longer lists the organization",
       %{organization_id: organization_id} do
    mock_token_response("fetched-app-token")

    assert organization_id in BackfillGupshupAppToken.missing()

    result = BackfillGupshupAppToken.run_all(sleep_ms: 0)

    assert result.stored >= 1
    refute Enum.any?(result.failed, &(&1.organization_id == organization_id))
    refute organization_id in BackfillGupshupAppToken.missing()

    assert %{stored: 0} = BackfillGupshupAppToken.run_all(sleep_ms: 0)
  end

  test "run_all/1 logs each organization's result", %{organization_id: organization_id} do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    Tesla.Mock.mock(fn %{method: :get} ->
      %Tesla.Env{status: 403, body: Jason.encode!(%{"message" => "Forbidden"})}
    end)

    log = capture_log(fn -> BackfillGupshupAppToken.run_all(sleep_ms: 0) end)
    assert log =~ "BackfillGupshupAppToken org=#{organization_id} failed:"

    mock_token_response("fetched-app-token")

    log = capture_log(fn -> BackfillGupshupAppToken.run_all(sleep_ms: 0) end)
    assert log =~ "BackfillGupshupAppToken org=#{organization_id} stored"
  end

  test "run_all/1 stops before any organization when partner login fails" do
    Caches.remove(0, ["partner_token"])

    Tesla.Mock.mock(fn
      %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
        %Tesla.Env{status: 401, body: Jason.encode!(%{"message" => "Invalid credentials"})}

      env ->
        flunk("unexpected Gupshup request #{env.url}")
    end)

    assert {:error, "Gupshup partner login failed"} =
             BackfillGupshupAppToken.run_all(sleep_ms: 0)
  end

  test "run_all/1 records a raised error and continues", %{organization_id: organization_id} do
    level = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: level) end)

    Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 200, body: "<html>down</html>"} end)

    log =
      capture_log(fn -> send(self(), {:result, BackfillGupshupAppToken.run_all(sleep_ms: 0)}) end)

    assert_received {:result, result}
    assert log =~ "BackfillGupshupAppToken org=#{organization_id} raised: ** (Jason.DecodeError)"

    assert Enum.any?(result.failed, &(&1.organization_id == organization_id))
    assert stored_app_token(organization_id) == nil
  end

  defp mock_token_response(app_token) do
    Tesla.Mock.mock(fn
      %{method: :get, url: "https://partner.gupshup.io/partner/app/" <> path} ->
        assert String.ends_with?(path, "/token")
        %Tesla.Env{status: 200, body: Jason.encode!(%{"token" => %{"token" => app_token}})}
    end)
  end

  defp stored_app_token(organization_id) do
    {:ok, credential} =
      Partners.get_credential(%{organization_id: organization_id, shortcode: "gupshup"})

    credential.secrets["app_token"]
  end
end
