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

  @typedoc """
  The flow an OTP belongs to. A code is only ever verifiable by the scope and organization that
  generated it.

  * `:auth` — codes delivered over WhatsApp to the contact's own phone (registration, password
    reset, password change).
  * `:trial` — codes emailed to the address supplied in a trial signup request.
  * `:web_channel` — codes delivered over WhatsApp to a beneficiary signing in to the browser
    widget.
  """
  @type scope :: :auth | :trial | :web_channel

  @scopes [:auth, :trial, :web_channel]

  # A nil phone would mint the key "<scope>:<org_id>:", shared by every nil caller.
  @doc "Generates and stores an OTP for the given phone under the given scope and organization."
  @spec generate_code(scope(), non_neg_integer(), String.t()) :: String.t()
  def generate_code(scope, org_id, phone)
      when scope in @scopes and is_integer(org_id) and is_binary(phone) and phone != "",
      do: PasswordlessAuth.generate_code(key(scope, org_id, phone))

  @doc "Verifies an OTP against the given scope and organization, consuming the code once it matches."
  @spec verify_code(scope(), non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, :attempt_blocked | :code_expired | :does_not_exist | :incorrect_code}
  def verify_code(scope, org_id, phone, attempt_code) do
    with :ok <- check_code(scope, org_id, phone, attempt_code),
         do: consume_code(scope, org_id, phone, attempt_code)
  end

  @doc "Verifies an OTP without consuming it; call `consume_code/4` once the request it authorizes succeeds."
  @spec check_code(scope(), non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, :attempt_blocked | :code_expired | :does_not_exist | :incorrect_code}
  def check_code(scope, org_id, phone, _attempt_code)
      when scope in @scopes and is_integer(org_id) and phone in [nil, ""],
      do: {:error, :does_not_exist}

  def check_code(scope, org_id, phone, attempt_code)
      when scope in @scopes and is_integer(org_id),
      do: PasswordlessAuth.verify_code(key(scope, org_id, phone), attempt_code)

  @doc "Removes the stored OTP if it still matches; of concurrent callers with the same code, only one gets `:ok`."
  @spec consume_code(scope(), non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, :does_not_exist}
  def consume_code(scope, org_id, phone, attempt_code)
      when scope in @scopes and is_integer(org_id) do
    key = key(scope, org_id, phone)

    # PasswordlessAuth.remove_code/1 reads and deletes in separate calls, so pop inside one Agent update.
    Agent.get_and_update(PasswordlessAuth.Store, fn state ->
      case Map.fetch(state, key) do
        {:ok, %{code: ^attempt_code}} -> {:ok, Map.delete(state, key)}
        _ -> {{:error, :does_not_exist}, state}
      end
    end)
  end

  @spec key(scope(), non_neg_integer(), String.t()) :: String.t()
  defp key(scope, org_id, phone), do: "#{scope}:#{org_id}:#{phone}"
end
