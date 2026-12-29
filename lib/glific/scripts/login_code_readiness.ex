defmodule Glific.Scripts.LoginCodeReadiness do
  @moduledoc """
  Reports the active organizations and users that may not receive a login code. Read-only.

  ## Run from IEx (`gigalixir remote_console`)

      iex> Glific.Scripts.LoginCodeReadiness.report()
      [%{organization_id: 5, has_balance: true, template: :missing, user_ids_at_risk: [12, 40]}]

      # a single organization
      iex> Glific.Scripts.LoginCodeReadiness.check(5)
      %{organization_id: 5, has_balance: true, template: :ok, user_ids_at_risk: []}

  `template` is `:ok`, `:missing` or `:unusable` for the organization's `verify_otp` template. A
  user is at risk when they have no email and either the organization has no Gupshup balance or
  their WhatsApp contact cannot be messaged, which leaves only the fallback through the SaaS
  organization's number.
  """

  import Ecto.Query

  alias Glific.Contacts
  alias Glific.OTP.WhatsApp
  alias Glific.Partners.Organization
  alias Glific.Repo
  alias Glific.Templates.SessionTemplate
  alias Glific.Users.User

  @type result :: %{
          organization_id: non_neg_integer(),
          has_balance: boolean(),
          template: :ok | :missing | :unusable,
          user_ids_at_risk: [non_neg_integer()]
        }

  @doc "Checks every active organization and returns only those with a problem."
  @spec report() :: [result()]
  def report do
    Organization
    |> where([o], o.status == :active)
    |> order_by([o], o.id)
    |> select([o], o.id)
    |> Repo.all(skip_organization_id: true)
    |> Enum.map(&check/1)
    |> Enum.reject(&(&1.template == :ok and &1.user_ids_at_risk == []))
  end

  @doc "Checks one organization."
  @spec check(non_neg_integer()) :: result()
  def check(organization_id) do
    Repo.put_process_state(organization_id)
    has_balance = WhatsApp.has_balance?(organization_id)

    %{
      organization_id: organization_id,
      has_balance: has_balance,
      template: template_status(organization_id),
      user_ids_at_risk: user_ids_at_risk(organization_id, has_balance)
    }
  end

  @spec template_status(non_neg_integer()) :: :ok | :missing | :unusable
  defp template_status(organization_id) do
    clauses = %{shortcode: "verify_otp", is_hsm: true, organization_id: organization_id}

    case Repo.fetch_by(SessionTemplate, clauses) do
      {:ok, %{type: :text, number_parameters: 1, status: "APPROVED"}} -> :ok
      {:ok, _template} -> :unusable
      {:error, _reason} -> :missing
    end
  end

  @spec user_ids_at_risk(non_neg_integer(), boolean()) :: [non_neg_integer()]
  defp user_ids_at_risk(organization_id, has_balance) do
    User
    |> where([u], u.organization_id == ^organization_id)
    |> where([u], is_nil(u.email) or u.email == "")
    |> order_by([u], u.id)
    |> Repo.all()
    |> Enum.reject(&(has_balance and reachable?(&1)))
    |> Enum.map(& &1.id)
  end

  @spec reachable?(User.t()) :: boolean()
  defp reachable?(user) do
    case Contacts.fetch_by_identity(:whatsapp, user.phone) do
      {:ok, contact} -> WhatsApp.can_send?(contact)
      {:error, _reason} -> false
    end
  end
end
