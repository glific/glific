defmodule GlificWeb.API.V1.RegistrationController do
  @moduledoc """
  The Pow User Registration Controller
  """
  @dialyzer {:no_return, reset_password: 2}
  @dialyzer {:no_return, reset_user_password: 3}

  use GlificWeb, :controller

  require Logger

  alias Ecto.Changeset
  alias Plug.Conn

  alias GlificWeb.{
    APIAuthPlug,
    ErrorHelpers
  }

  alias Glific.{
    Contacts,
    Contacts.Contact,
    Messages,
    OTP,
    Partners,
    Partners.Saas,
    Providers.Gupshup.PartnerAPI,
    Repo,
    SafeLog,
    Users,
    Users.User
  }

  # Neutral response used by the forgot-password (non-registration) flow so that the API never
  # discloses whether an account exists for a given phone number (prevents account enumeration).
  @otp_neutral_message "If you have an account, you will receive an OTP to confirm"

  @send_otp_captcha_actions ["register", "resend", "reset_password"]

  @doc false
  @spec create(Conn.t(), map()) :: Conn.t()
  def create(conn, %{"user" => user_params}) do
    organization_id = conn.assigns[:organization_id]

    with :ok <-
           check_password(user_params["password"], %{
             name: user_params["name"],
             phone: user_params["phone"]
           }),
         {:ok, _message} <-
           verify_otp(organization_id, user_params["phone"], user_params["otp"]),
         {:ok, response_data} <- create_user(conn, user_params) do
      json(conn, response_data)
    else
      {:error, errors} ->
        conn
        |> put_status(500)
        |> json(%{error: %{status: 500, message: "Couldn't create user", errors: errors}})
    end
  end

  @doc "Verifies an OTP minted by one of the organization's phone-based authentication flows."
  @spec verify_otp(non_neg_integer(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, [String.t()]}
  def verify_otp(organization_id, phone, otp) do
    case OTP.verify_code(:auth, organization_id, phone, otp) do
      :ok ->
        {:ok, "verified"}

      {:error, error} ->
        # Error response options: :attempt_blocked | :code_expired | :does_not_exist | :incorrect_code
        {:error, [Atom.to_string(error)]}
    end
  end

  @spec create_user(Conn.t(), map()) :: {:ok, map()} | {:error, [String.t()] | map()}
  defp create_user(conn, user_params) do
    organization_id = conn.assigns[:organization_id]

    case Contacts.fetch_by_identity(:whatsapp, user_params["phone"]) do
      {:ok, contact} -> register_user(conn, user_params, contact, organization_id)
      {:error, _reason} -> {:error, ["Contact not found"]}
    end
  end

  @spec register_user(Conn.t(), map(), Contact.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, map()}
  defp register_user(conn, user_params, contact, organization_id) do
    updated_user_params =
      user_params
      |> Map.merge(%{
        "password_confirmation" => user_params["password"],
        "contact_id" => contact.id,
        "organization_id" => organization_id,
        "language_id" => contact.language_id
      })

    conn
    |> Pow.Plug.create_user(updated_user_params)
    |> case do
      {:ok, user, conn} ->
        Users.promote_first_user(user)

        response_data = %{
          data: %{
            access_token: conn.private[:api_access_token],
            token_expiry_time: conn.private[:api_token_expiry_time],
            renewal_token: conn.private[:api_renewal_token]
          }
        }

        {:ok, response_data}

      {:error, changeset, _conn} ->
        errors = Changeset.traverse_errors(changeset, &ErrorHelpers.translate_error/1)

        {:error, errors}
    end
  end

  # we need to give user permissions here so we can retrieve and send messages
  # in some cases
  defp build_context(organization_id) do
    organization = Partners.organization(organization_id)
    Repo.put_current_user(organization.root_user)
  end

  @doc """
  Sends a registration or password-reset OTP. Callers who are not signed in must pass a captcha token.
  """
  @spec send_otp(Conn.t(), map()) :: Conn.t()
  def send_otp(
        conn,
        %{"user" => %{"phone" => phone, "registration" => registration} = user_params}
      ) do
    with :ok <- check_otp_rate_limit(conn),
         :ok <- check_captcha(conn, registration, user_params["token"]) do
      organization_id = conn.assigns[:organization_id]
      build_context(organization_id)

      case registration do
        "true" ->
          handle_registration_otp(conn, organization_id, phone)

        "false" ->
          handle_non_registration_otp(conn, organization_id, phone)

        _other ->
          send_otp_error(conn, "Invalid registration value")
      end
    else
      {:error, :rate_limited} ->
        conn
        |> put_status(429)
        |> json(%{
          error: %{status: 429, message: "An OTP was just sent. Please try again in 30 seconds."}
        })

      {:error, message} ->
        send_otp_error(conn, message)
    end
  end

  # Allow at most `count` OTP requests per client IP within `scale_ms` (configurable; production
  # defaults to one request per 30 seconds) to prevent OTP spamming. Checked before the captcha so
  # a flood of requests does not spend the captcha verification quota.
  @spec check_otp_rate_limit(Conn.t()) :: :ok | {:error, :rate_limited}
  defp check_otp_rate_limit(conn) do
    Glific.RateLimit.check(:rate_limit_api_otp, "send_otp:#{GlificWeb.Tenants.remote_ip(conn)}")
  end

  # A signed-in user asks for this OTP to change their own password, from pages that load no captcha.
  @spec check_captcha(Conn.t(), String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  defp check_captcha(conn, "false", token) do
    if Pow.Plug.current_user(conn), do: :ok, else: verify_captcha(token)
  end

  defp check_captcha(_conn, _registration, token), do: verify_captcha(token)

  @spec verify_captcha(String.t() | nil) :: :ok | {:error, String.t()}
  defp verify_captcha(token) do
    with {:ok, _} <- Glific.verify_google_captcha(token, @send_otp_captcha_actions), do: :ok
  end

  defp handle_registration_otp(conn, organization_id, phone) do
    existing_user = Repo.fetch_by(User, %{phone: phone})

    case existing_user do
      {:ok, _user} ->
        send_otp_error(conn, "Account with phone number #{phone} already exists")

      _ ->
        with {:ok, contact} <- optin_contact(organization_id, phone),
             {:ok, otp_contact} <- maybe_switch_to_glific_contact(contact),
             true <- can_send_message_to?(otp_contact),
             {:ok, _otp} <- create_and_send_verification_code(otp_contact, organization_id) do
          json(conn, %{data: %{phone: phone, message: "OTP sent successfully to #{phone}"}})
        else
          error ->
            log_send_failure("registration", phone, error)
            send_otp_error(conn, "Cannot send the otp to #{phone}")
        end
    end
  end

  # Only the background task looks the account up, so neither the response nor the time it takes
  # tells a caller whether an account exists for the phone.
  @spec handle_non_registration_otp(Conn.t(), non_neg_integer(), String.t()) :: Conn.t()
  defp handle_non_registration_otp(conn, organization_id, phone) do
    Glific.Task.Supervisor.start_child(fn ->
      build_context(organization_id)
      send_reset_otp(organization_id, phone)
    end)

    json(conn, %{data: %{phone: phone, message: @otp_neutral_message}})
  end

  @spec send_reset_otp(non_neg_integer(), String.t()) :: :ok
  defp send_reset_otp(organization_id, phone) do
    with {:ok, _user} <- Repo.fetch_by(User, %{phone: phone}),
         do: send_reset_otp_to_user(organization_id, phone)

    :ok
  end

  @spec send_reset_otp_to_user(non_neg_integer(), String.t()) :: :ok
  defp send_reset_otp_to_user(organization_id, phone) do
    with {:ok, contact} <- Contacts.fetch_by_identity(:whatsapp, phone),
         {:ok, otp_contact} <- maybe_switch_to_glific_contact(contact),
         true <- can_send_message_to?(otp_contact),
         {:ok, _otp} <- create_and_send_verification_code(otp_contact, organization_id) do
      :ok
    else
      error ->
        log_send_failure("forgot-password", phone, error)
    end
  end

  # An inspected changeset would show the phone, so only its errors are logged.
  @spec log_send_failure(String.t(), String.t() | nil, any()) :: :ok
  defp log_send_failure(purpose, phone, {:error, %Changeset{errors: errors}}),
    do: log_send_failure(purpose, phone, errors)

  defp log_send_failure(purpose, phone, error) do
    Logger.error(
      "Failed to send #{purpose} OTP to #{Glific.mask_phone_number(phone)}: " <>
        SafeLog.safe_inspect(error)
    )
  end

  @doc false
  @spec send_otp_error(Conn.t(), String.t()) :: Conn.t()
  defp send_otp_error(conn, msg) do
    conn
    |> put_status(400)
    |> json(%{error: %{status: 400, message: msg}})
  end

  @doc """
  Generates a verification code and sends it to the contact.

  `organization_id` is the organization the request was made to. It is not read from the contact,
  which belongs to the SaaS organization when that is the one delivering the code.
  """
  @spec create_and_send_verification_code(Contact.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, any()}
  def create_and_send_verification_code(contact, organization_id) do
    code = OTP.generate_code(:auth, organization_id, contact.phone)

    with {:ok, _response} <- Messages.send_verification_code(contact, code), do: {:ok, code}
  rescue
    # The send raises when the organization has no verify_otp template.
    exception ->
      Glific.log_error("Could not send a verification code: #{SafeLog.safe_inspect(exception)}")
  end

  # see if we can send an hsm or session message to this contact
  @spec can_send_message_to?(Contact.t()) :: boolean
  defp can_send_message_to?(contact) do
    hsm = Contacts.can_send_message_to?(contact, true)
    session = Contacts.can_send_message_to?(contact, false)
    elem(hsm, 0) == :ok || elem(session, 0) == :ok
  end

  @doc """
  Controller function for reset password
  It also verifies OTP to authorize the request
  """
  @spec reset_password(Conn.t(), map()) :: Conn.t()
  def reset_password(conn, %{"user" => user_params}) do
    %{"phone" => phone, "otp" => otp} = user_params
    password = user_params["password"]
    organization_id = conn.assigns[:organization_id]

    # The OTP is removed only after the stored name has been checked, so a rejected password keeps it usable.
    with :ok <- check_password(password, %{phone: phone}),
         :ok <- OTP.check_code(:auth, organization_id, phone, otp),
         {:ok, user} <- Repo.fetch_by(User, %{phone: phone, organization_id: organization_id}),
         :ok <-
           check_password(password, %{
             name: user.name,
             phone: phone,
             password_hash: user.password_hash
           }),
         :ok <- OTP.verify_code(:auth, organization_id, phone, otp),
         {:ok, response_data} <- reset_user_password(conn, user, user_params) do
      json(conn, response_data)
    else
      {:error, %{} = errors} ->
        conn
        |> put_status(500)
        |> json(%{
          error: %{status: 500, message: "Couldn't update user password", errors: errors}
        })

      {:error, _errors} ->
        conn
        |> put_status(500)
        |> json(%{error: %{status: 500, message: "Couldn't update user password"}})
    end
  end

  # Runs before the OTP is consumed, so a rejected password keeps the OTP usable.
  @spec check_password(String.t() | nil, map()) :: :ok | {:error, map()}
  defp check_password(password, identity) do
    with {:error, changeset} <- Users.check_password(password, identity),
         do: {:error, Changeset.traverse_errors(changeset, &ErrorHelpers.translate_error/1)}
  end

  @spec reset_user_password(Conn.t(), User.t(), map()) :: {:ok, map()} | {:error, map()}
  defp reset_user_password(conn, user, user_params) do
    password = user_params["password"]
    update_params = %{"password" => password, "password_confirmation" => password}

    user
    |> Users.reset_user_password(update_params)
    |> case do
      {:ok, user} ->
        APIAuthPlug.delete_user_sessions(user, conn)

        # Create new user session
        {:ok, conn} =
          Pow.Plug.authenticate_user(
            conn,
            Map.put(user_params, "organization_id", conn.assigns[:organization_id])
          )

        {:ok,
         %{
           data: %{
             access_token: conn.private[:api_access_token],
             token_expiry_time: conn.private[:api_token_expiry_time],
             renewal_token: conn.private[:api_renewal_token]
           }
         }}

      {:error, changeset} ->
        {:error, Changeset.traverse_errors(changeset, &ErrorHelpers.translate_error/1)}
    end
  end

  @spec optin_contact(non_neg_integer(), String.t()) :: {:ok, map()} | {:error, []}
  defp optin_contact(organization_id, phone) do
    Contacts.contact_opted_in(:whatsapp, phone, %{organization_id: organization_id},
      method: "registration"
    )
  end

  # If the org's gupshup account has 0 balance or gupshup is inactive
  # we will use Glific's gupshup to send the message, for that
  # the contact should be created under Glific org.
  @spec maybe_switch_to_glific_contact(Contact.t()) :: {:ok, map()}
  defp maybe_switch_to_glific_contact(contact) do
    case PartnerAPI.get_balance(contact.organization_id) do
      {:ok, %{"balance" => balance}} when balance > 0 ->
        {:ok, contact}

      _ ->
        Glific.Metrics.increment("otp_sent_via_glific")
        org_id = Saas.organization_id()
        build_context(org_id)
        optin_contact(org_id, contact.phone)
    end
  end
end
