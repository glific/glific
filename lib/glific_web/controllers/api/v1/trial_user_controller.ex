defmodule GlificWeb.API.V1.TrialUsersController do
  @moduledoc """
  Controller for trial account user creation.
  """
  use GlificWeb, :controller
  require Logger
  alias Glific.Metrics

  alias Plug.Conn

  alias Glific.{
    Communications.Mailer,
    Contacts,
    Mails.TrialAccountMail,
    OTP,
    Partners,
    Partners.Saas,
    Repo,
    TrialUsers
  }

  import Ecto.Query

  @captcha_actions ["trial", "resend"]

  @doc """
  Create trial user and send OTP via email
  """
  @spec create_trial_user(Conn.t(), map()) :: Conn.t()
  def create_trial_user(
        conn,
        %{
          "username" => username,
          "email" => email,
          "phone" => phone,
          "organization_name" => organization_name
        } = params
      ) do
    with {:ok, _} <- Glific.verify_google_captcha(params["token"], @captcha_actions),
         {:ok, parsed_phone} <- Contacts.parse_phone_number(phone),
         {:ok, trial_user} <-
           create_or_handle_existing_trial_user(
             username,
             email,
             parsed_phone,
             organization_name
           ),
         {:ok, _result} <-
           send_otp_to_trial_user(trial_user, username, conn.assigns[:organization_id]) do
      json(conn, %{
        data: %{message: "OTP sent successfully to #{trial_user.email}"}
      })
    else
      {:error, :already_registered} ->
        json(conn, %{
          success: false,
          error: "Email or phone already registered"
        })

      {:error, error_message} when is_binary(error_message) ->
        conn
        |> put_status(400)
        |> json(%{success: false, error: error_message})

      {:error, :email_send_failed, reason} ->
        Logger.error("Failed to send OTP email. Reason: #{Glific.SafeLog.safe_inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{success: false, error: "Failed to send OTP email"})

      {:error, %Ecto.Changeset{} = changeset} ->
        Logger.error(
          "Failed to create trial account. Errors: #{Glific.SafeLog.safe_inspect(changeset.errors)}"
        )

        conn
        |> put_status(400)
        |> json(%{success: false, error: "Failed to create trial account"})
    end
  end

  @spec create_or_handle_existing_trial_user(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, TrialUsers.t()} | {:error, term()}
  defp create_or_handle_existing_trial_user(username, email, phone, organization_name) do
    trial_user_attrs = %{
      username: username,
      email: email,
      phone: phone,
      organization_name: organization_name
    }

    case TrialUsers.create_trial_user(trial_user_attrs) do
      {:ok, trial_user} ->
        Metrics.increment("Trial user created")
        {:ok, trial_user}

      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        if has_unique_constraint_error?(errors) do
          handle_existing_user(email, phone)
        else
          {:error, changeset}
        end
    end
  end

  @spec has_unique_constraint_error?(keyword()) :: boolean()
  defp has_unique_constraint_error?(errors) do
    Enum.any?(errors, fn
      {_field, {_, [constraint: :unique, constraint_name: _]}} -> true
      _ -> false
    end)
  end

  @spec handle_existing_user(String.t(), String.t()) ::
          {:ok, TrialUsers.t()} | {:error, :already_registered}
  defp handle_existing_user(email, phone) do
    existing_user =
      TrialUsers
      |> where([t], t.email == ^email or t.phone == ^phone)
      |> Repo.one(skip_organization_id: true)

    if existing_user.otp_entered do
      {:error, :already_registered}
    else
      {:ok, existing_user}
    end
  end

  @spec send_otp_to_trial_user(TrialUsers.t(), String.t(), non_neg_integer()) ::
          {:ok, term()} | {:error, :email_send_failed, term()}
  defp send_otp_to_trial_user(trial_user, username, organization_id) do
    code = OTP.generate_code(:trial, organization_id, trial_user.phone)
    org = Saas.organization_id() |> Partners.get_organization!()

    case TrialAccountMail.otp_verification_mail(org, trial_user.email, code, username)
         |> Mailer.send(%{
           category: "trial_otp_verification",
           organization_id: org.id,
           omit_body: true
         }) do
      {:ok, result} ->
        Metrics.increment("Trial OTP sent")
        {:ok, result}

      {:error, reason} ->
        {:error, :email_send_failed, reason}
    end
  end
end
