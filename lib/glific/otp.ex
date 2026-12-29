defmodule Glific.OTP do
  @moduledoc """
  Purpose- and organization-scoped wrapper around `PasswordlessAuth`.

  `PasswordlessAuth` keeps one global map keyed by the recipient string alone, so a bare phone
  number lets a code minted by one flow satisfy an unrelated one — the trial signup flow mails a
  code to a self-declared address, which would otherwise be accepted by the password reset flow
  for the same phone. The same phone can also belong to users in several organizations. Storing
  every code under a `<scope>:<org_id>:<phone>` key confines it to the flow that minted it and the
  organization it was requested from.

  `org_id` is the organization the request was made to, on both sides. That is not always the
  organization of the contact the code is sent to: an organization that cannot send for itself has
  its codes delivered by the SaaS organization.

  All OTP generation and verification goes through this module; do not call `PasswordlessAuth`
  directly.
  """

  alias PasswordlessAuth.VerificationCode

  @typedoc """
  The flow an OTP belongs to. A code is only ever verifiable by the scope and organization that
  generated it.

  * `:auth` — codes delivered over WhatsApp to the contact's own phone (registration, password
    reset, password change).
  * `:trial` — codes emailed to the address supplied in a trial signup request.
  * `:web_channel` — codes delivered over WhatsApp to a beneficiary signing in to the browser
    widget.
  * `:login` — codes delivered over WhatsApp and email to a staff user who has entered their
    password.
  """
  @type scope :: :auth | :trial | :web_channel | :login

  @type verification_error :: :attempt_blocked | :code_expired | :does_not_exist | :incorrect_code

  @scopes [:auth, :trial, :web_channel, :login]
  @default_attempts_before_timeout 5
  @default_rate_limit_timeout 60
  @default_code_ttl 300
  @code_length 6

  # A nil phone would mint the key "<scope>:<org_id>:", shared by every nil caller.
  @doc "Generates and stores an OTP for the given phone under the given scope and organization."
  @spec generate_code(scope(), non_neg_integer(), String.t()) :: String.t()
  def generate_code(scope, org_id, phone)
      when scope in @scopes and is_integer(org_id) and is_binary(phone) and phone != "",
      do: PasswordlessAuth.generate_code(key(scope, org_id, phone))

  @doc "Returns the phone's unexpired OTP with a full new lifetime, or a new one, so a code that already arrived keeps working when it is sent again."
  @spec renew_or_generate_code(scope(), non_neg_integer(), String.t()) :: String.t()
  def renew_or_generate_code(scope, org_id, phone)
      when scope in @scopes and is_integer(org_id) and is_binary(phone) and phone != "" do
    key = key(scope, org_id, phone)
    now = NaiveDateTime.utc_now()
    ttl = Application.get_env(:passwordless_auth, :verification_code_ttl) || @default_code_ttl
    new_code = VerificationCode.generate_code(@code_length)

    Agent.get_and_update(PasswordlessAuth.Store, fn state ->
      code = unexpired_code(state[key], now) || new_code
      renewed = %VerificationCode{code: code, expires: NaiveDateTime.add(now, ttl)}

      {code, Map.put(state, key, renewed)}
    end)
  end

  @spec unexpired_code(VerificationCode.t() | nil, NaiveDateTime.t()) :: String.t() | nil
  defp unexpired_code(nil, _now), do: nil

  defp unexpired_code(code, now),
    do: if(NaiveDateTime.compare(code.expires, now) == :gt, do: code.code)

  @doc "Verifies an OTP against the given scope and organization, consuming the code once it matches; of concurrent callers with the same code, only one gets `:ok`."
  @spec verify_code(scope(), non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, verification_error()}
  def verify_code(scope, org_id, phone, attempt_code),
    do: verify(scope, org_id, phone, attempt_code, true)

  @doc "Verifies an OTP without consuming it; call `verify_code/4` once the request it authorizes succeeds."
  @spec check_code(scope(), non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, verification_error()}
  def check_code(scope, org_id, phone, attempt_code),
    do: verify(scope, org_id, phone, attempt_code, false)

  @spec verify(scope(), non_neg_integer(), String.t() | nil, String.t(), boolean()) ::
          :ok | {:error, verification_error()}
  defp verify(scope, org_id, phone, _attempt_code, _consume?)
       when scope in @scopes and is_integer(org_id) and phone in [nil, ""],
       do: {:error, :does_not_exist}

  # One Agent update instead of PasswordlessAuth.verify_code/2: that reads and writes in separate
  # calls, and its write raises inside the store, wiping every code, if another request removed the
  # key in between.
  defp verify(scope, org_id, phone, attempt_code, consume?)
       when scope in @scopes and is_integer(org_id) do
    key = key(scope, org_id, phone)

    Agent.get_and_update(PasswordlessAuth.Store, fn state ->
      case Map.fetch(state, key) do
        {:ok, code} ->
          {result, code} = check_attempt(code, attempt_code, NaiveDateTime.utc_now())

          if result == :ok and consume?,
            do: {result, Map.delete(state, key)},
            else: {result, Map.put(state, key, code)}

        :error ->
          {{:error, :does_not_exist}, state}
      end
    end)
  end

  @spec check_attempt(VerificationCode.t(), String.t(), NaiveDateTime.t()) ::
          {:ok | {:error, verification_error()}, VerificationCode.t()}
  defp check_attempt(code, attempt_code, now) do
    cond do
      NaiveDateTime.compare(code.expires, now) != :gt -> {{:error, :code_expired}, code}
      blocked?(code, now) -> {{:error, :attempt_blocked}, code}
      code.code == attempt_code -> {:ok, %{code | attempts: 0}}
      true -> {{:error, :incorrect_code}, count_failed_attempt(code, now)}
    end
  end

  @spec blocked?(VerificationCode.t(), NaiveDateTime.t()) :: boolean()
  defp blocked?(%{attempts_blocked_until: nil}, _now), do: false

  defp blocked?(%{attempts_blocked_until: until}, now),
    do: NaiveDateTime.compare(until, now) != :lt

  @spec count_failed_attempt(VerificationCode.t(), NaiveDateTime.t()) :: VerificationCode.t()
  defp count_failed_attempt(code, now) do
    attempts_before_timeout =
      Application.get_env(:passwordless_auth, :num_attempts_before_timeout) ||
        @default_attempts_before_timeout

    if code.attempts < attempts_before_timeout - 1 do
      %{code | attempts: code.attempts + 1}
    else
      timeout =
        Application.get_env(:passwordless_auth, :rate_limit_timeout_length) ||
          @default_rate_limit_timeout

      %{code | attempts: 0, attempts_blocked_until: NaiveDateTime.add(now, timeout)}
    end
  end

  @spec key(scope(), non_neg_integer(), String.t()) :: String.t()
  defp key(scope, org_id, phone), do: "#{scope}:#{org_id}:#{phone}"
end
