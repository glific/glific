defmodule Glific.Users.LoginCode do
  @moduledoc """
  The second login step for staff users: a one-time code sent to the user's WhatsApp number and,
  when they have one, their email address.

  It applies to every user unless `LOGIN_MFA_ENABLED` is `false` for the whole environment, or the
  user's id is in the comma-separated `LOGIN_MFA_EXEMPT_USER_IDS`.
  """

  require Logger

  alias Glific.Communications.Mailer
  alias Glific.Contacts
  alias Glific.Contacts.Contact
  alias Glific.Mails.LoginCodeMail
  alias Glific.OTP
  alias Glific.OTP.WhatsApp
  alias Glific.Partners.Saas
  alias Glific.RateLimit
  alias Glific.Repo
  alias Glific.SafeLog
  alias Glific.Users.User

  @doc "Whether the user has to enter a code after their password."
  @spec required?(User.t()) :: boolean()
  def required?(user) do
    Application.fetch_env!(:glific, :login_mfa_enabled) and not exempt?(user)
  end

  @spec exempt?(User.t()) :: boolean()
  defp exempt?(user) do
    exempt? = user.id in Application.fetch_env!(:glific, :login_mfa_exempt_user_ids)
    if exempt?, do: Logger.info("Login MFA skipped for exempt user_id: '#{user.id}'")
    exempt?
  end

  @doc "Sends a new code in the background over every channel the user has, and returns those channels."
  @spec send(User.t()) :: {:ok, [String.t()]} | {:error, :rate_limited}
  def send(user) do
    with :ok <- RateLimit.check(:rate_limit_api_login_code_send, bucket("send", user)) do
      code = OTP.generate_code(:login, user.organization_id, user.phone)
      channels = channels(user)
      Enum.each(channels, &deliver(&1, user, code))

      {:ok, channels}
    end
  end

  @doc "Verifies the code the user entered, consuming it once it matches."
  @spec verify(User.t(), String.t()) :: :ok | {:error, :too_many_attempts | :invalid_code}
  def verify(user, code) do
    with :ok <- RateLimit.check(:rate_limit_api_login_code_verify, bucket("verify", user)),
         :ok <- OTP.verify_code(:login, user.organization_id, user.phone, code) do
      :ok
    else
      {:error, :rate_limited} -> {:error, :too_many_attempts}
      {:error, _reason} -> {:error, :invalid_code}
    end
  end

  @spec bucket(String.t(), User.t()) :: String.t()
  defp bucket(action, user), do: "login_code_#{action}:#{user.organization_id}:#{user.phone}"

  @spec channels(User.t()) :: [String.t()]
  defp channels(%User{email: email}) when email in [nil, ""], do: ["whatsapp"]
  defp channels(_user), do: ["whatsapp", "email"]

  @spec deliver(String.t(), User.t(), String.t()) :: DynamicSupervisor.on_start_child()
  defp deliver(channel, user, code) do
    Glific.Task.Supervisor.start_child(fn ->
      Repo.put_process_state(user.organization_id)

      with {:error, reason} <- deliver_safely(channel, user, code),
           do: log_failure(channel, user, reason)
    end)
  end

  # An inspected changeset would show the phone, so only its errors are logged.
  @spec log_failure(String.t(), User.t(), any()) :: any()
  defp log_failure(channel, user, %Ecto.Changeset{errors: errors}),
    do: log_failure(channel, user, errors)

  defp log_failure(channel, user, reason) do
    Glific.log_error(
      "Login code not sent over #{channel} for user_id #{user.id}: #{SafeLog.safe_inspect(reason)}"
    )
  end

  # A crash report prints the arguments of the failing call, which can hold the code.
  @spec deliver_safely(String.t(), User.t(), String.t()) :: {:ok, any()} | {:error, any()}
  defp deliver_safely(channel, user, code) do
    deliver_over(channel, user, code)
  rescue
    exception -> {:error, exception.__struct__}
  end

  @spec deliver_over(String.t(), User.t(), String.t()) :: {:ok, any()} | {:error, any()}
  defp deliver_over("email", user, code) do
    user
    |> LoginCodeMail.new_mail(code)
    |> Mailer.send(%{
      category: "login_code",
      organization_id: user.organization_id,
      omit_body: true
    })
  end

  defp deliver_over("whatsapp", user, code) do
    with {:error, reason} <- send_from_organization(user, code) do
      saas_organization_id = Saas.organization_id()

      if user.organization_id == saas_organization_id,
        do: {:error, reason},
        else: send_from_saas(user, code, saas_organization_id)
    end
  end

  @spec send_from_organization(User.t(), String.t()) :: {:ok, any()} | {:error, any()}
  defp send_from_organization(user, code) do
    with {:ok, contact} <- Contacts.fetch_by_identity(:whatsapp, user.phone),
         {:ok, contact} <- WhatsApp.delivery_contact(contact),
         do: send_to_contact(contact, code)
  end

  @spec send_from_saas(User.t(), String.t(), non_neg_integer()) :: {:ok, any()} | {:error, any()}
  defp send_from_saas(user, code, saas_organization_id) do
    Repo.put_process_state(saas_organization_id)

    with {:ok, contact} <- WhatsApp.saas_contact(user.phone),
         do: send_to_contact(contact, code)
  end

  @spec send_to_contact(Contact.t(), String.t()) :: {:ok, any()} | {:error, any()}
  defp send_to_contact(contact, code) do
    if WhatsApp.can_send?(contact),
      do: WhatsApp.send_code(contact, code),
      else: {:error, "The contact cannot receive WhatsApp messages"}
  end
end
