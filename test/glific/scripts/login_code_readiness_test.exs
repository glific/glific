defmodule Glific.Scripts.LoginCodeReadinessTest do
  use Glific.DataCase

  import Ecto.Query

  alias Glific.Fixtures
  alias Glific.Repo
  alias Glific.Scripts.LoginCodeReadiness
  alias Glific.Templates.SessionTemplate

  setup do
    Fixtures.set_bsp_partner_tokens()
    mock_balance(1.7)
  end

  defp mock_balance(balance) do
    Tesla.Mock.mock(fn %{method: :get} ->
      %Tesla.Env{
        status: 200,
        body: Jason.encode!(%{"walletResponse" => %{"currentBalance" => balance}})
      }
    end)
  end

  test "check/1 reports users that neither channel can reach", %{organization_id: organization_id} do
    blocked_contact = Fixtures.contact_fixture(%{status: :blocked})
    reachable_contact = Fixtures.contact_fixture(%{bsp_status: :session_and_hsm})

    at_risk =
      Fixtures.user_fixture(%{phone: blocked_contact.phone, contact_id: blocked_contact.id})

    reachable =
      Fixtures.user_fixture(%{phone: reachable_contact.phone, contact_id: reachable_contact.id})

    user_ids = LoginCodeReadiness.check(organization_id).user_ids_at_risk
    assert at_risk.id in user_ids
    refute reachable.id in user_ids

    at_risk |> Ecto.Changeset.change(email: "someone@example.com") |> Repo.update!()
    refute at_risk.id in LoginCodeReadiness.check(organization_id).user_ids_at_risk
  end

  test "check/1 reports a user whose phone has no contact", %{organization_id: organization_id} do
    user = Fixtures.user_fixture(%{phone: "919800000321"})

    assert user.id in LoginCodeReadiness.check(organization_id).user_ids_at_risk
  end

  test "check/1 reports reachable users when the organization has no balance", %{
    organization_id: organization_id
  } do
    contact = Fixtures.contact_fixture(%{bsp_status: :session_and_hsm})
    user = Fixtures.user_fixture(%{phone: contact.phone, contact_id: contact.id})
    refute user.id in LoginCodeReadiness.check(organization_id).user_ids_at_risk

    mock_balance(0)
    result = LoginCodeReadiness.check(organization_id)

    refute result.has_balance
    assert user.id in result.user_ids_at_risk
  end

  test "check/1 reports the state of the template", %{organization_id: organization_id} do
    template = where(SessionTemplate, [t], t.shortcode == "verify_otp")
    Repo.delete_all(template)
    assert LoginCodeReadiness.check(organization_id).template == :missing

    Fixtures.otp_hsm_fixture()
    mock_balance(1.7)
    Repo.update_all(template, set: [status: "REJECTED"])
    assert LoginCodeReadiness.check(organization_id).template == :unusable

    Repo.update_all(template, set: [status: "APPROVED", number_parameters: 1])
    assert LoginCodeReadiness.check(organization_id).template == :ok
  end

  test "report/0 lists only organizations with a problem", %{organization_id: organization_id} do
    Repo.delete_all(where(SessionTemplate, [t], t.shortcode == "verify_otp"))

    assert Enum.any?(LoginCodeReadiness.report(), &(&1.organization_id == organization_id))

    refute Enum.any?(
             LoginCodeReadiness.report(),
             &(&1.template == :ok and &1.user_ids_at_risk == [])
           )
  end
end
