defmodule GlificWeb.API.V1.SessionController do
  @moduledoc """
  The Pow User Session Controller
  """

  alias Glific.Partners.Organization
  use GlificWeb, :controller
  require Logger

  alias Glific.{Partners, Repo, Users, Users.LoginCode, Users.User}
  alias GlificWeb.APIAuthPlug
  alias Plug.Conn

  @doc """
  Logs a user in with their phone and password. Unless the user is exempt, a request without an
  `otp` only sends a one-time code, and the same request with that code as `otp` completes the login
  """
  @spec create(Conn.t(), map()) :: Conn.t()
  def create(conn, %{"user" => user_params}) do
    organization_id = conn.assigns[:organization_id]
    user_params = Map.put(user_params, "organization_id", organization_id)

    with {:ok, organization} <- active_organization(organization_id),
         %User{} = user <- Users.authenticate(user_params),
         :ok <- check_login_code(user, user_params["otp"]) do
      complete_login(conn, user, organization)
    else
      nil ->
        Logger.error("Logged in user failure: user_phone: '#{user_params["phone"]}'")

        create_error(conn, "Invalid phone or password")

      {:code_sent, sent_to} ->
        json(conn, %{data: %{mfa_required: true, sent_to: sent_to}})

      {:error, reason} ->
        login_error(conn, reason)
    end
  end

  def create(conn, _params),
    do: create_error(conn, "Invalid phone or password")

  @spec check_login_code(User.t(), any()) ::
          :ok | {:code_sent, [String.t()]} | {:error, atom()}
  defp check_login_code(user, otp) do
    cond do
      not LoginCode.required?(user) -> :ok
      otp in [nil, ""] -> send_login_code(user)
      true -> LoginCode.verify(user, otp)
    end
  end

  @spec send_login_code(User.t()) :: {:code_sent, [String.t()]} | {:error, atom()}
  defp send_login_code(user) do
    with {:ok, sent_to} <- LoginCode.send(user), do: {:code_sent, sent_to}
  end

  @spec active_organization(non_neg_integer()) :: {:ok, Organization.t()} | {:error, String.t()}
  defp active_organization(organization_id) do
    case Partners.get_organization!(organization_id) do
      %Organization{status: :active} = organization ->
        {:ok, organization}

      %Organization{status: :suspended} ->
        {:error,
         "Your account is suspended or paused by your team. In case of any concerns, please reach out to us on support@glific.org."}

      %Organization{status: :forced_suspension} ->
        {:error,
         "Your account has been suspended or paused due to a pending payment from your team. Kindly make the payment at your earliest convenience to resume your account. In case of any concerns, please reach out to us on support@glific.org."}
    end
  end

  @spec complete_login(Conn.t(), User.t(), Organization.t()) :: Conn.t()
  defp complete_login(conn, user, organization) do
    conn = Pow.Plug.create(conn, user)
    Logger.info("Logged in user: user_id: '#{user.id}'")

    update_last_login(user, conn)

    Glific.Metrics.increment("Login", organization.id)

    json(conn, %{
      data: %{
        access_token: conn.private[:api_access_token],
        token_expiry_time: conn.private[:api_token_expiry_time],
        renewal_token: conn.private[:api_renewal_token],
        last_login_time: user.last_login_at,
        is_trial: organization.is_trial_org,
        trial_expiration_date: organization.trial_expiration_date
      }
    })
  end

  @spec login_error(Conn.t(), atom() | String.t()) :: Conn.t()
  defp login_error(conn, :rate_limited),
    do: create_error(conn, "Please wait 30 seconds before asking for another code.", 429)

  defp login_error(conn, :not_delivered) do
    create_error(
      conn,
      "We could not send your login code. Please try again, or contact support@glific.org.",
      503
    )
  end

  defp login_error(conn, :invalid_code),
    do: create_error(conn, "The code is wrong or has expired.", 400)

  defp login_error(conn, :too_many_attempts),
    do: create_error(conn, "Too many attempts. Please try again in 10 minutes.", 429)

  defp login_error(conn, message), do: create_error(conn, message, 403)

  # one function to return errors from invalid auth
  defp create_error(conn, message, status_code \\ 401) do
    conn
    |> put_status(status_code)
    |> json(%{error: %{status: status_code, message: message}})
  end

  defp update_last_login(user, conn) do
    remote_ip = GlificWeb.Tenants.remote_ip(conn)

    Logger.info("Updating user login timestamp, user_id: #{user.id}, ip: #{remote_ip}")

    user
    # we are not using update_user call here, since it destroys all tokens
    |> User.update_fields_changeset(%{
      last_login_at: DateTime.utc_now(),
      last_login_from: remote_ip
    })
    |> Repo.update()
  end

  @doc false
  @spec renew(Conn.t(), map()) :: Conn.t()
  def renew(conn, _params) do
    config = Pow.Plug.fetch_config(conn)

    conn
    |> APIAuthPlug.renew(config)
    |> case do
      {conn, nil} ->
        conn
        |> put_status(401)
        |> json(%{error: %{status: 401, message: "Invalid token"}})

      {conn, _user} ->
        json(conn, %{
          data: %{
            access_token: conn.private[:api_access_token],
            token_expiry_time: conn.private[:api_token_expiry_time],
            renewal_token: conn.private[:api_renewal_token]
          }
        })
    end
  end

  @doc false
  @spec delete(Conn.t(), map()) :: Conn.t()
  def delete(conn, _params) do
    conn
    |> Pow.Plug.delete()
    |> json(%{data: %{}})
  end

  @doc """
  Given the organization ID, lets send back the organization Name
  so the user is aware that they are logging into the right account

  This is an internal API, so we will not document it (for now)
  """
  @spec name(Conn.t(), map()) :: Conn.t()
  def name(conn, _params) do
    organization =
      conn.assigns[:organization_id]
      |> Partners.get_organization!()

    conn
    |> json(%{data: %{name: organization.name, status: organization.status}})
  end

  @doc """
  Given the organization ID, lets register an event for it.
  This is used for tracking purposes

  This is an internal API, so we will not document it (for now)
  """
  @spec tracker(Conn.t(), map()) :: Conn.t()
  def tracker(conn, %{"event" => event}) do
    Glific.Metrics.increment(event, conn.assigns[:organization_id])

    conn
    |> json(%{data: %{status: :ok}})
  end
end
