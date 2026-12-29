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

  @mfa_token_salt "login mfa"
  # Matches how long PasswordlessAuth keeps a code.
  @mfa_token_max_age 300

  @doc false
  @spec create(Conn.t(), map()) :: Conn.t()
  def create(conn, %{"user" => user_params}) do
    organization_id = conn.assigns[:organization_id]
    user_params = Map.put(user_params, "organization_id", organization_id)

    with {:ok, organization} <- active_organization(organization_id),
         %User{} = user <- Users.authenticate(user_params) do
      if LoginCode.required?(user),
        do: render_login_code(conn, user, LoginCode.send_unless_pending(user)),
        else: complete_login(conn, user, organization)
    else
      nil ->
        Logger.error("Logged in user failure: user_phone: '#{user_params["phone"]}'")

        create_error(conn, "Invalid phone or password")

      {:error, message} ->
        create_error(conn, message, 403)
    end
  end

  @doc """
  Catch the case when the caller does not send in a user array with phone / password
  """
  def create(conn, _params),
    do: create_error(conn, "Invalid phone or password")

  @doc """
  Completes a login that needs a one-time code, given the `mfa_token` from `create/2`
  """
  @spec verify_otp(Conn.t(), map()) :: Conn.t()
  def verify_otp(conn, %{"mfa_token" => mfa_token, "otp" => otp}) when is_binary(otp) do
    with {:ok, organization} <- active_organization(conn.assigns[:organization_id]),
         {:ok, user} <- fetch_mfa_user(conn, mfa_token),
         :ok <- LoginCode.verify(user, otp) do
      complete_login(conn, user, organization)
    else
      error -> mfa_error(conn, error)
    end
  end

  def verify_otp(conn, _params), do: create_error(conn, "mfa_token and otp are required", 400)

  @doc """
  Sends a new one-time code, given the `mfa_token` from `create/2`
  """
  @spec resend_otp(Conn.t(), map()) :: Conn.t()
  def resend_otp(conn, %{"mfa_token" => mfa_token}) do
    with {:ok, _organization} <- active_organization(conn.assigns[:organization_id]),
         {:ok, user} <- fetch_mfa_user(conn, mfa_token) do
      render_login_code(conn, user, LoginCode.send(user))
    else
      error -> mfa_error(conn, error)
    end
  end

  def resend_otp(conn, _params), do: create_error(conn, "mfa_token is required", 400)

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

  @spec render_login_code(Conn.t(), User.t(), {:ok, [String.t()]} | {:error, atom()}) :: Conn.t()
  defp render_login_code(conn, user, result) do
    case result do
      {:ok, sent_to} ->
        json(conn, %{
          data: %{mfa_required: true, mfa_token: sign_mfa_token(conn, user), sent_to: sent_to}
        })

      {:error, :rate_limited} ->
        create_error(conn, "Please wait 30 seconds before asking for another code.", 429)

      {:error, :not_delivered} ->
        create_error(
          conn,
          "We could not send your login code. Please try again, or contact support@glific.org.",
          503
        )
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

  @spec sign_mfa_token(Conn.t(), User.t()) :: String.t()
  defp sign_mfa_token(conn, user) do
    Phoenix.Token.sign(conn, @mfa_token_salt, %{
      user_id: user.id,
      organization_id: user.organization_id,
      password_fingerprint: password_fingerprint(user)
    })
  end

  # Ends a pending login when the password changes. Token payloads are readable, so the stored hash
  # itself stays out of them.
  @spec password_fingerprint(User.t()) :: binary()
  defp password_fingerprint(user), do: :crypto.hash(:sha256, user.password_hash)

  @spec fetch_mfa_user(Conn.t(), any()) :: {:ok, User.t()} | {:error, :invalid_token}
  defp fetch_mfa_user(conn, mfa_token) when is_binary(mfa_token) do
    organization_id = conn.assigns[:organization_id]

    with {:ok, %{organization_id: ^organization_id} = claims} <-
           Phoenix.Token.verify(conn, @mfa_token_salt, mfa_token, max_age: @mfa_token_max_age),
         {:ok, user} <-
           Repo.fetch_by(User, %{id: claims.user_id, organization_id: organization_id}),
         true <- claims.password_fingerprint == password_fingerprint(user) do
      {:ok, user}
    else
      _ -> {:error, :invalid_token}
    end
  end

  defp fetch_mfa_user(_conn, _mfa_token), do: {:error, :invalid_token}

  @spec mfa_error(Conn.t(), {:error, atom() | String.t()}) :: Conn.t()
  defp mfa_error(conn, {:error, :invalid_token}),
    do: create_error(conn, "Your login has expired. Please log in again.")

  defp mfa_error(conn, {:error, :invalid_code}),
    do: create_error(conn, "The code is wrong or has expired.", 400)

  defp mfa_error(conn, {:error, :rate_limited}),
    do: create_error(conn, "Too many attempts. Please try again in 10 minutes.", 429)

  defp mfa_error(conn, {:error, message}), do: create_error(conn, message, 403)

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
