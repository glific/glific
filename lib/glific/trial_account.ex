defmodule Glific.TrialAccount do
  @moduledoc """
  Verification of self-serve trial users.

  A trial signup creates its user with no access. A Glific admin then verifies the user, which
  makes them a manager of their trial organization and sends them the welcome email.
  """

  import Ecto.Query

  alias Glific.{
    AccessControl.Role,
    Communications.Mailer,
    Mails.TrialAccountMail,
    Partners.Organization,
    Repo,
    TrialUsers,
    Users,
    Users.User
  }

  @doc """
  Gives the trial user waiting for verification in a trial organization the manager role.
  """
  @spec verify_user(non_neg_integer() | String.t()) :: {:ok, User.t()} | {:error, any()}
  def verify_user(organization_id) do
    with {:ok, organization} <-
           Repo.fetch_by(Organization, %{id: organization_id, is_trial_org: true},
             skip_organization_id: true
           ),
         {:ok, {user, trial_user}} <- fetch_pending_user(organization.id),
         {:ok, user} <- in_organization(organization.id, fn -> make_manager(user) end) do
      organization
      |> TrialAccountMail.welcome_to_trial_account(trial_user)
      |> Mailer.send(%{category: "trial_user_welcome", organization_id: organization.id})

      {:ok, user}
    end
  end

  @spec fetch_pending_user(non_neg_integer()) ::
          {:ok, {User.t(), TrialUsers.t()}} | {:error, String.t()}
  defp fetch_pending_user(organization_id) do
    from(u in User,
      join: t in TrialUsers,
      on: t.phone == u.phone,
      where: u.organization_id == ^organization_id,
      where: "none" in u.roles,
      where: t.otp_entered == true,
      limit: 1,
      select: {u, t}
    )
    |> Repo.one(skip_organization_id: true)
    |> case do
      nil -> {:error, "No trial user is waiting for verification in this organization"}
      pending -> {:ok, pending}
    end
  end

  @spec make_manager(User.t()) :: {:ok, User.t()} | {:error, any()}
  defp make_manager(user) do
    with {:ok, manager} <- Repo.fetch_by(Role, %{label: "Manager"}) do
      no_access_ids =
        Role
        |> where([r], r.label == "No access")
        |> select([r], r.id)
        |> Repo.all()

      Users.update_user(user, %{
        add_role_ids: [manager.id],
        delete_role_ids: no_access_ids,
        organization_id: user.organization_id
      })
    end
  end

  # The caller is a Glific admin in another organization, and role lookups and grants are scoped
  # to the process organization, so they have to run as the trial organization.
  @spec in_organization(non_neg_integer(), (-> result)) :: result when result: any()
  defp in_organization(organization_id, fun) do
    previous = Repo.get_organization_id()
    Repo.put_organization_id(organization_id)

    try do
      fun.()
    after
      Repo.put_organization_id(previous)
    end
  end
end
