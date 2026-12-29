defmodule Glific.OTP.WhatsApp do
  @moduledoc """
  Sends verification codes over WhatsApp.

  An organization that cannot send for itself has its codes delivered by the SaaS organization,
  through a contact created there for the same phone.
  """

  alias Glific.Contacts
  alias Glific.Contacts.Contact
  alias Glific.Messages
  alias Glific.Partners
  alias Glific.Partners.Saas
  alias Glific.Providers.Gupshup.PartnerAPI
  alias Glific.Repo
  alias Glific.SafeLog

  @doc "Returns the contact to send to: the given one, or its SaaS counterpart when the organization has no balance."
  @spec delivery_contact(Contact.t()) :: {:ok, Contact.t()} | {:error, any()}
  def delivery_contact(contact) do
    if has_balance?(contact.organization_id),
      do: {:ok, contact},
      else: saas_contact(contact.phone)
  end

  @doc "Whether the organization has the Gupshup balance to send for itself."
  @spec has_balance?(non_neg_integer()) :: boolean()
  def has_balance?(organization_id) do
    case PartnerAPI.get_balance(organization_id) do
      {:ok, %{"balance" => balance}} when balance > 0 -> true
      _ -> false
    end
  end

  @doc "Opts the phone in to the SaaS organization and returns its contact there."
  @spec saas_contact(String.t()) :: {:ok, Contact.t()} | {:error, any()}
  def saas_contact(phone) do
    Glific.Metrics.increment("otp_sent_via_glific")
    organization_id = Saas.organization_id()
    organization = Partners.organization(organization_id)
    Repo.put_current_user(organization.root_user)

    Contacts.contact_opted_in(:whatsapp, phone, %{organization_id: organization_id},
      method: "registration"
    )
  end

  @doc "Whether the contact can receive either a template or a session message."
  @spec can_send?(Contact.t()) :: boolean()
  def can_send?(contact) do
    hsm = Contacts.can_send_message_to?(contact, true)
    session = Contacts.can_send_message_to?(contact, false)
    elem(hsm, 0) == :ok || elem(session, 0) == :ok
  end

  @doc "Sends the code to the contact."
  @spec send_code(Contact.t(), String.t()) :: {:ok, any()} | {:error, any()}
  def send_code(contact, code) do
    Messages.send_verification_code(contact, code)
  rescue
    # The send raises when the organization has no verify_otp template.
    exception ->
      Glific.log_error("Could not send a verification code: #{SafeLog.safe_inspect(exception)}")
  end
end
