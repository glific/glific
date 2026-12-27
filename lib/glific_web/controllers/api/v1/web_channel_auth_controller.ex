defmodule GlificWeb.API.V1.WebChannelAuthController do
  @moduledoc """
  Public, unauthenticated OTP auth for the browser web channel widget.

  Authenticates a `Glific.Contacts.Contact`, never a `Glific.Users.User` — deliberately separate
  from the Pow staff flow in `GlificWeb.API.V1.RegistrationController`. The code travels over
  WhatsApp because SMS is not enabled yet (#5659).

  Signing in alone records no consent. A `verify-otp` carrying `"optin": true` (the widget's consent
  checkbox) records opt-in on the user's web identity, never on `contacts.optin_*`, which keeps its
  meaning of WhatsApp consent (#5713).
  """

  use GlificWeb, :controller

  require Logger

  alias Glific.{
    Contacts,
    Contacts.Contact,
    Messages,
    OTP,
    Partners,
    Providers.Web.Instrumentation,
    Repo,
    SafeLog
  }

  alias GlificWeb.WebChannel.{DisplayName, Flag, Token}
  alias Plug.Conn

  # Identical whether or not `phone` is a known contact and whether or not delivery succeeded, so
  # the endpoint cannot be used to enumerate an organization's contacts.
  @request_otp_message "If this number is registered on WhatsApp, you will receive a one-time code"

  # Compile-time, not a config read: a runtime flag can be flipped by an env var or an IEx console
  # on production, and what this prints is a live credential.
  @log_otp Mix.env() == :dev

  # The IP limit is usually a shared network, where "wait 30 seconds" would be wrong advice.
  @phone_throttled_message "An OTP was just sent. Please try again in 30 seconds."
  @ip_throttled_message "Too many sign-in attempts from your network. Please wait a few minutes and try again."

  # Carried into both the sendability check and the HSM send so the two agree; see
  # `Contacts.can_send_message_to?/3` for why a web OTP is exempt from the opt-in gate.
  @otp_exemption %{is_web_channel_otp: true}

  @doc """
  Requests that an OTP be sent over WhatsApp to `phone`, so a beneficiary can sign in to the
  web channel widget. Always responds 200, whether or not `phone` belongs to a known contact
  and whether or not delivery actually succeeds.
  """
  @spec request_otp(Conn.t(), map()) :: Conn.t()
  def request_otp(conn, %{"phone" => phone}) when is_binary(phone) and phone != "" do
    organization_id = conn.assigns[:organization_id]

    if Flag.web_channel_enabled?(organization_id) do
      Instrumentation.track_event("otp_requested", organization_id)

      case Contacts.parse_phone_number(phone) do
        {:ok, normalized} ->
          request_otp_for(conn, organization_id, normalized)

        {:error, message} ->
          Instrumentation.track_event("otp_refused_invalid_phone", organization_id)
          unprocessable_entity_error(conn, message)
      end
    else
      web_channel_disabled_error(conn)
    end
  end

  def request_otp(conn, _params),
    do: unprocessable_entity_error(conn, "Phone number is required")

  @spec request_otp_for(Conn.t(), non_neg_integer(), String.t()) :: Conn.t()
  defp request_otp_for(conn, organization_id, normalized) do
    case check_rate_limit(conn, normalized) do
      :ok ->
        # In the background, so the response time does not depend on whether the phone can be sent to.
        Glific.Task.Supervisor.start_child(fn ->
          send_web_channel_otp(organization_id, normalized)
        end)

        json(conn, %{data: %{phone: normalized, message: @request_otp_message}})

      {:error, message} ->
        Instrumentation.track_event("otp_refused_rate_limited", organization_id)

        conn
        |> put_status(429)
        |> json(%{error: %{status: 429, message: message}})
    end
  end

  @doc """
  Verifies an OTP minted by `request_otp/2` and, on success, signs the beneficiary in by
  returning a web channel socket token for their contact.
  """
  @spec verify_otp(Conn.t(), map()) :: Conn.t()
  def verify_otp(conn, %{"optin" => optin}) when not is_nil(optin) and not is_boolean(optin),
    do: unprocessable_entity_error(conn, "optin must be true or false")

  def verify_otp(conn, %{"phone" => phone, "otp" => otp} = params)
      when is_binary(phone) and phone != "" and is_binary(otp) and otp != "" do
    organization_id = conn.assigns[:organization_id]

    if Flag.web_channel_enabled?(organization_id) do
      case Contacts.parse_phone_number(phone) do
        {:ok, normalized} ->
          verify_otp_for(
            conn,
            organization_id,
            normalized,
            otp,
            params["optin"] == true
          )

        {:error, message} ->
          unprocessable_entity_error(conn, message)
      end
    else
      web_channel_disabled_error(conn)
    end
  end

  def verify_otp(conn, _params),
    do: unprocessable_entity_error(conn, "Phone number and OTP are required")

  @spec verify_otp_for(Conn.t(), non_neg_integer(), String.t(), String.t(), boolean()) ::
          Conn.t()
  defp verify_otp_for(conn, organization_id, normalized, otp, optin?) do
    case OTP.verify_code(:web_channel, organization_id, normalized, otp) do
      :ok ->
        build_context(organization_id)
        resolve_contact_and_sign_in(conn, organization_id, normalized, optin?)

      # Distinguishing these would tell an attacker whether a code was ever issued for a number.
      {:error, reason} ->
        Instrumentation.track_event("otp_verification_failed", organization_id)
        if reason == :incorrect_code, do: record_failed_verify(organization_id, normalized)
        invalid_otp_error(conn)
    end
  end

  # The code is already spent by the time we get here, so a hard match on a changeset failure
  # would 500 and strand the caller behind the throttle with no code. Two concurrent verifies for
  # an unknown phone can genuinely race on the (phone, organization_id) unique index.
  @spec resolve_contact_and_sign_in(Conn.t(), non_neg_integer(), String.t(), boolean()) ::
          Conn.t()
  defp resolve_contact_and_sign_in(conn, organization_id, normalized, optin?) do
    with {:ok, contact} <- ensure_contact(organization_id, normalized),
         {:ok, contact} <- Contacts.add_identity(contact, :web, contact.phone),
         {:ok, token} <- Token.generate(organization_id, contact.phone),
         :ok <- record_optin(optin?, contact.phone, organization_id) do
      record_history(contact, :web_login_code_verified, "Logged into web")
      Instrumentation.track_event("otp_verified", organization_id)
      Instrumentation.track_action("sign_in", :success, organization_id)

      json(conn, %{
        data: %{
          token: token,
          contact_id: contact.id,
          name: DisplayName.resolve(contact),
          phone: normalized
        }
      })
    else
      {:error, error} ->
        Instrumentation.track_event("sign_in_failed", organization_id)
        Instrumentation.track_action("sign_in", :failure, organization_id)

        Glific.log_error(
          "Verified a web channel OTP but could not resolve the contact for #{normalized}: " <>
            SafeLog.safe_inspect(error)
        )

        conn
        |> put_status(500)
        |> json(%{
          error: %{status: 500, message: "Could not complete sign in. Please request a new code."}
        })
    end
  end

  # The user is signed in by now; a consent write that fails or raises must not take that away.
  @spec record_optin(boolean(), String.t(), non_neg_integer()) :: :ok
  defp record_optin(false, _phone, _organization_id), do: :ok

  defp record_optin(true, phone, organization_id) do
    case Contacts.contact_opted_in(:web, phone, %{organization_id: organization_id},
           method: "OTP"
         ) do
      {:ok, _contact} ->
        :ok

      {:error, reason} ->
        Glific.log_error("Web channel opt-in not recorded: #{SafeLog.safe_inspect(reason)}")
        :ok
    end
  rescue
    error ->
      Glific.log_exception(error)
      :ok
  end

  @doc """
  Exchange a still-valid token for a fresh one, so a 48 hour TTL does not end a conversation the
  beneficiary is still having.

  Requires the current token to be valid for this host's organization: an expired one is refused
  rather than resurrected, which is what keeps expiry meaningful. Renewal is also bounded in
  total — see `GlificWeb.WebChannel.Token` — so refreshing indefinitely does not grant an
  indefinite session.
  """
  @spec renew_token(Conn.t(), map()) :: Conn.t()
  def renew_token(conn, %{"token" => token}) when is_binary(token) and token != "" do
    organization_id = conn.assigns[:organization_id]

    if Flag.web_channel_enabled?(organization_id) do
      renew_token_for(conn, organization_id, token)
    else
      web_channel_disabled_error(conn)
    end
  end

  def renew_token(conn, _params),
    do: unprocessable_entity_error(conn, "Token is required")

  @spec renew_token_for(Conn.t(), non_neg_integer(), String.t()) :: Conn.t()
  defp renew_token_for(conn, organization_id, token) do
    with {:ok, renewed, claims} <- renew(organization_id, token),
         {:ok, contact} <- Contacts.fetch_by_identity(:web, claims.sub) do
      Instrumentation.track_token("renewed", organization_id)

      json(conn, %{
        data: %{
          token: renewed,
          contact_id: contact.id,
          name: DisplayName.resolve(contact),
          phone: contact.phone
        }
      })
    else
      # One answer for every cause, so a caller cannot probe which.
      _refused ->
        conn
        |> put_status(401)
        |> json(%{error: %{status: 401, message: "Invalid or expired session"}})
    end
  end

  @spec renew(non_neg_integer(), String.t()) ::
          {:ok, String.t(), Token.claims()} | {:error, Token.refusal()}
  defp renew(organization_id, token) do
    with {:error, reason} = refused <- Token.renew(organization_id, token) do
      Instrumentation.track_token(renew_refusal_event(reason), organization_id)
      refused
    end
  end

  @spec renew_refusal_event(Token.refusal()) :: String.t()
  defp renew_refusal_event(:expired), do: "renew_refused_token_expired"
  defp renew_refusal_event(:session_expired), do: "renew_refused_session_expired"
  defp renew_refusal_event(:invalid), do: "renew_refused_invalid"

  # Two buckets, because neither dimension is sufficient alone and they fail in opposite
  # directions. Keying only on IP is wrong for this audience: beneficiaries reach the internet
  # through carrier-grade NAT, so a whole district can share one address and a 1-per-30s budget
  # becomes a login outage rather than a throttle. Keying only on the phone leaves an attacker
  # free to walk thousands of numbers from one host, each once per window, spending the
  # organization's HSM budget and spamming strangers. So the phone is throttled tightly and the
  # IP loosely — loose enough for a shared NAT, tight enough that enumeration is not free.
  #
  # Both are keyed separately from the staff `send_otp:` limiter, so the web channel never shares
  # a budget with staff registration.
  @spec check_rate_limit(Conn.t(), String.t()) :: :ok | {:error, String.t()}
  defp check_rate_limit(conn, phone) do
    with :ok <-
           check_bucket(
             :rate_limit_web_channel_otp_phone,
             "web_channel_send_otp:#{phone}",
             @phone_throttled_message
           ) do
      check_bucket(
        :rate_limit_web_channel_otp_ip,
        "web_channel_send_otp_ip:#{GlificWeb.Tenants.remote_ip(conn)}",
        @ip_throttled_message
      )
    end
  end

  @spec check_bucket(atom(), String.t(), String.t()) :: :ok | {:error, String.t()}
  defp check_bucket(config_key, key, message) do
    case Glific.RateLimit.check(config_key, key) do
      :ok -> :ok
      {:error, :rate_limited} -> {:error, message}
    end
  end

  # The permission-checked contact and message calls below raise without a current user.
  @spec build_context(non_neg_integer()) :: map() | nil
  defp build_context(organization_id) do
    organization = Partners.organization(organization_id)
    Repo.put_current_user(organization.root_user)
  end

  # The rescue is load-bearing. `Messages.send_verification_code/3` hard-matches on the
  # "verify_otp" HSM template, so an organization without it *raises* rather than returning
  # {:error, _} — a 500 here would turn a missing-template misconfiguration into an enumeration
  # oracle.
  @spec send_web_channel_otp(non_neg_integer(), String.t()) :: :ok
  defp send_web_channel_otp(organization_id, phone) do
    build_context(organization_id)

    with {:ok, contact} <- ensure_contact(organization_id, phone),
         :ok <- record_history(contact, :web_login_code_requested, "Web login code requested"),
         true <- can_send_message_to?(contact),
         code = mint_code(organization_id, phone),
         {:ok, _response} <- Messages.send_verification_code(contact, code, @otp_exemption) do
      Instrumentation.track_event("otp_sent", organization_id)
      Instrumentation.track_action("otp_send", :success, organization_id)
    else
      error ->
        Instrumentation.track_event("otp_refused_undeliverable", organization_id)
        track_otp_send_failure(error, organization_id)

        # send_appsignal? false: a contact who is opted out or simply not on WhatsApp is ordinary
        # traffic for a public login form, so paging would scale the noise with usage. safe_inspect
        # because the error term may hold a %Tesla.Env{} carrying a live Authorization header.
        Glific.log_error(
          "Failed to send web channel OTP to #{Glific.mask_phone_number(phone)}: " <>
            SafeLog.safe_inspect(error),
          false
        )

        :ok
    end
  rescue
    exception ->
      Instrumentation.track_event("otp_refused_undeliverable", organization_id)
      Instrumentation.track_action("otp_send", :failure, organization_id)

      # Unlike the routine failures above, a raise is a real misconfiguration worth paging on.
      Glific.log_error(
        "Could not send web channel OTP to #{Glific.mask_phone_number(phone)} " <>
          "for organization #{organization_id}: #{describe_send_failure(exception)}"
      )

      :ok
  end

  # Local development has no BSP, so the HSM never arrives and there is no way to read the code.
  # It is minted here regardless of whether the send succeeds, so logging it is enough — no bypass
  # in `verify_code/4`, which means dev exercises the same verification path as production.
  @spec mint_code(non_neg_integer(), String.t()) :: String.t()
  defp mint_code(organization_id, phone) do
    code = OTP.generate_code(:web_channel, organization_id, phone)
    if @log_otp, do: Logger.info("Web channel OTP for #{phone}: #{code}")
    code
  end

  # So whoever reads the alert does not have to reverse-engineer a MatchError into #5662's
  # missing-template precondition.
  @spec describe_send_failure(Exception.t()) :: String.t()
  defp describe_send_failure(%MatchError{
         term: {:error, ["Elixir.Glific.Templates.SessionTemplate", "Resource not found"]}
       }),
       do:
         "no approved HSM template with shortcode \"verify_otp\" exists for this organization, " <>
           "so a contact outside the 24 hour session window cannot be sent a code. " <>
           "Approve that template before enabling the web channel for this organization."

  defp describe_send_failure(exception), do: SafeLog.safe_inspect(exception)

  # Writes no `optin_*`: typing a number into a public login box is not consent to anything.
  # The code is sent as a WhatsApp template, so the person is the WhatsApp contact holding this phone;
  # a verified code proves the phone is theirs.
  @spec ensure_contact(non_neg_integer(), String.t()) ::
          {:ok, Contact.t()} | {:error, Ecto.Changeset.t()}
  defp ensure_contact(organization_id, phone),
    do:
      Contacts.maybe_create_contact(%{phone: phone, organization_id: organization_id}, :whatsapp)

  # A wrong code only carries the phone, so the contact is looked up, never created: a typo must not
  # make a contact. Nothing is recorded for a number the organization has never seen.
  @spec record_failed_verify(non_neg_integer(), String.t()) :: :ok
  defp record_failed_verify(organization_id, phone) do
    build_context(organization_id)

    case Contacts.fetch_by_identity(:whatsapp, phone) do
      {:ok, contact} ->
        record_history(contact, :web_login_code_failed, "Web login code incorrect")

      {:error, _} ->
        Logger.info(
          "Web login code verify failed for a contact that does not exist in org #{organization_id}"
        )
    end
  rescue
    error ->
      Glific.log_exception(error)
      :ok
  end

  # For the contact's History tab on the profile (#5877). Never holds the code itself. Sign-in does
  # not depend on it, so a failed write is logged and the request carries on.
  @spec record_history(Contact.t(), atom(), String.t()) :: :ok
  defp record_history(contact, event_type, event_label) do
    case Contacts.capture_history(contact, event_type, %{event_label: event_label, channel: :web}) do
      {:ok, _history} ->
        :ok

      {:error, error} ->
        Glific.log_error(
          "Web channel history not recorded: #{SafeLog.safe_inspect(error)}",
          false
        )

        :ok
    end
  rescue
    error ->
      Glific.log_exception(error)
      :ok
  end

  # A contact we may not message (opted out, outside the window) is ordinary traffic, not a failure.
  @spec track_otp_send_failure(any(), non_neg_integer()) :: :ok
  defp track_otp_send_failure(false, _organization_id), do: :ok

  defp track_otp_send_failure(_error, organization_id),
    do: Instrumentation.track_action("otp_send", :failure, organization_id)

  @spec can_send_message_to?(Contact.t()) :: boolean()
  defp can_send_message_to?(contact) do
    elem(Contacts.can_send_message_to?(contact, true, @otp_exemption), 0) == :ok
  end

  @spec unprocessable_entity_error(Conn.t(), String.t()) :: Conn.t()
  defp unprocessable_entity_error(conn, message) do
    conn
    |> put_status(422)
    |> json(%{error: %{status: 422, message: message}})
  end

  @spec web_channel_disabled_error(Conn.t()) :: Conn.t()
  defp web_channel_disabled_error(conn) do
    conn
    |> put_status(404)
    |> json(%{error: %{status: 404, message: "Web channel is not enabled for this organization"}})
  end

  @spec invalid_otp_error(Conn.t()) :: Conn.t()
  defp invalid_otp_error(conn) do
    conn
    |> put_status(401)
    |> json(%{error: %{status: 401, message: "Invalid OTP"}})
  end
end
