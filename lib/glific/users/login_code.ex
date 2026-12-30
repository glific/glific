defmodule Glific.Users.LoginCode do
  @moduledoc """
  The second login step for staff users: a one-time code sent to the user's WhatsApp number and,
  when they have one, their email address.

  It applies to every user unless `LOGIN_MFA_ENABLED` is `false` for the whole environment, or the
  `:login_mfa_exempt` feature flag is on for the user (actor `user:<id>`) or their organization
  (actor `org:<id>`). Only add actors to that flag: turning on the flag itself exempts everyone.
  """

  require Logger

  alias Glific.Caches
  alias Glific.Communications.Mailer
  alias Glific.Contacts
  alias Glific.Contacts.Contact
  alias Glific.Flags
  alias Glific.Mails.LoginCodeMail
  alias Glific.OTP
  alias Glific.OTP.WhatsApp
  alias Glific.Partners.Saas
  alias Glific.RateLimit
  alias Glific.Repo
  alias Glific.SafeLog
  alias Glific.Users.User

  @exempt_flag :login_mfa_exempt
  @delivery_timeout_ms 20_000
  @sent_to_ttl_ms :timer.minutes(5)

  @doc "Whether the user has to enter a code after their password."
  @spec required?(User.t()) :: boolean()
  def required?(user) do
    Application.fetch_env!(:glific, :login_mfa_enabled) and not exempt?(user)
  end

  @spec exempt?(User.t()) :: boolean()
  defp exempt?(user) do
    cond do
      Flags.get_flag_enabled(@exempt_flag, user) ->
        log_exemption(user, "user")

      Flags.get_flag_enabled(@exempt_flag, %{id: user.organization_id}) ->
        log_exemption(user, "organization")

      true ->
        false
    end
  end

  @spec log_exemption(User.t(), String.t()) :: true
  defp log_exemption(user, scope) do
    Logger.info("Login MFA skipped: user_id: '#{user.id}', exempt: '#{scope}'")
    true
  end

  @doc "Sends the user's code over every channel they have, and returns the channels that accepted it. While the send limit applies nothing is sent, and the channels the pending code already went to are returned."
  @spec send(User.t()) :: {:ok, [String.t()]} | {:error, :rate_limited | :not_delivered}
  def send(user) do
    case RateLimit.check(:rate_limit_api_login_code_send, bucket("send", user)) do
      :ok -> send_code(user)
      {:error, :rate_limited} -> pending_channels(user)
    end
  end

  @spec send_code(User.t()) :: {:ok, [String.t()]} | {:error, :not_delivered}
  defp send_code(user) do
    code = OTP.renew_or_generate_code(:login, user.organization_id, user.phone)

    user
    |> channels()
    |> deliver(user, code)
    |> case do
      [] ->
        {:error, :not_delivered}

      sent_to ->
        Caches.set(user.organization_id, sent_to_key(user), sent_to, ttl: @sent_to_ttl_ms)
    end
  end

  @spec pending_channels(User.t()) :: {:ok, [String.t()]} | {:error, :rate_limited}
  defp pending_channels(user) do
    case Caches.get(user.organization_id, sent_to_key(user), refresh_cache: false) do
      {:ok, sent_to} when is_list(sent_to) -> {:ok, sent_to}
      _ -> {:error, :rate_limited}
    end
  end

  @spec sent_to_key(User.t()) :: tuple()
  defp sent_to_key(user), do: {:login_code_sent_to, user.id}

  @doc "Verifies the code the user entered, consuming it once it matches."
  @spec verify(User.t(), String.t()) :: :ok | {:error, :too_many_attempts | :invalid_code}
  def verify(user, code) do
    with :ok <- RateLimit.check(:rate_limit_api_login_code_verify, bucket("verify", user)),
         :ok <- OTP.verify_code(:login, user.organization_id, user.phone, code) do
      Caches.remove(user.organization_id, [sent_to_key(user)])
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

  # Each channel has its own process: they run in parallel, and falling back to the SaaS
  # organization changes the process's organization, which must not reach the login request.
  @spec deliver([String.t()], User.t(), String.t()) :: [String.t()]
  defp deliver(channels, user, code) do
    tasks =
      Enum.map(channels, fn channel ->
        Glific.Task.Supervisor.async_nolink(fn ->
          Repo.put_process_state(user.organization_id)
          deliver_safely(channel, user, code)
        end)
      end)

    results = Task.yield_many(tasks, timeout: @delivery_timeout_ms, on_timeout: :kill_task)

    channels
    |> Enum.zip(results)
    |> Enum.filter(fn {channel, {_task, result}} -> delivered?(channel, user, result) end)
    |> Enum.map(fn {channel, _result} -> channel end)
  end

  @spec delivered?(String.t(), User.t(), any()) :: boolean()
  defp delivered?(_channel, _user, {:ok, {:ok, _response}}), do: true

  defp delivered?(channel, user, result) do
    Glific.log_error(
      "Login code not sent over #{channel} for user_id #{user.id}: #{failure_reason(result)}"
    )

    false
  end

  # An inspected changeset would show the phone, so only its errors are logged.
  @spec failure_reason(any()) :: String.t()
  defp failure_reason(nil), do: "timed out"

  defp failure_reason({:ok, {:error, %Ecto.Changeset{errors: errors}}}),
    do: SafeLog.safe_inspect(errors)

  defp failure_reason({:ok, {:error, reason}}), do: SafeLog.safe_inspect(reason)
  defp failure_reason({:exit, _reason}), do: "the delivery process crashed"

  # A crash report prints the arguments of the failing call, which can hold the code.
  @spec deliver_safely(String.t(), User.t(), String.t()) :: {:ok, any()} | {:error, any()}
  defp deliver_safely(channel, user, code) do
    deliver_over(channel, user, code)
  rescue
    exception -> {:error, exception.__struct__}
  catch
    kind, _reason -> {:error, kind}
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
