defmodule Glific.Communications.Mailer do
  use Swoosh.Mailer, otp_app: :glific
  import Swoosh.Email

  alias Glific.{
    Mails.MailLog,
    Partners.Organization
  }

  require Logger

  @moduledoc """
  This module provides a simple interface for sending emails.
  """

  @doc """
   Sends an email to the given recipient.
  """
  @spec send(Swoosh.Email.t(), map()) :: {:ok, term} | {:error, term}
  def send(mail, %{category: _category, organization_id: _organization_id} = attrs) do
    mail = restrict_recipients(mail)

    mail
    |> deliver()
    |> capture_log(mail, attrs)
  end

  @doc """
  Drops recipients outside `:allowed_email_domains`, falling back to Glific support; an empty list allows all.
  """
  @spec restrict_recipients(Swoosh.Email.t()) :: Swoosh.Email.t()
  def restrict_recipients(mail) do
    case Application.get_env(:glific, :allowed_email_domains, []) do
      [] ->
        mail

      domains ->
        to =
          case Enum.filter(mail.to, &allowed_recipient?(&1, domains)) do
            [] -> [glific_support()]
            to -> to
          end

        %{
          mail
          | to: to,
            cc: Enum.filter(mail.cc, &allowed_recipient?(&1, domains)) -- to,
            bcc: Enum.filter(mail.bcc, &allowed_recipient?(&1, domains))
        }
    end
  end

  @spec allowed_recipient?(tuple(), [String.t()]) :: boolean()
  defp allowed_recipient?({_name, email}, domains) when is_binary(email) do
    domain = email |> String.downcase() |> String.split("@") |> List.last()
    domain in domains
  end

  defp allowed_recipient?(_recipient, _domains), do: false

  @doc false
  @spec handle_event(list(), any(), any(), any()) :: any()
  def handle_event([:swoosh, _action, event], _measurement, meta, _config)
      when event in [:exception] do
    Logger.error("Error while sending the mail: #{Glific.SafeLog.safe_inspect(meta)}")
  end

  def handle_event(_, _, _, _), do: nil

  @doc """
  Default sender for all the emails
  """
  @spec sender() :: tuple()
  def sender do
    {"Glific Team", "info@glific.org"}
  end

  @doc """
  Support CC for all the emails
  """
  @spec glific_support() :: tuple()
  def glific_support do
    {"Glific support", "support@glific.org"}
  end

  defp add_body(mail, body, false), do: text_body(mail, body)
  defp add_body(mail, body, true), do: html_body(mail, body)

  defp inline_attachments(mail, opts) do
    Enum.reduce([:contacts, :conversations, :optin, :messages], mail, fn key, acc ->
      case Keyword.get(opts, key) do
        nil -> acc
        data -> attachment(acc, create_attachment(data, key))
      end
    end)
  end

  defp create_attachment(data, key) do
    Swoosh.Attachment.new({:data, data},
      filename: "#{key}.png",
      content_type: "image/png",
      type: :inline
    )
  end

  @doc """
  This function creates a mail of type Swoosh.Email

  All notification differ only in subject and content,
  Lets write a common function and centralize notification
  code
  """
  @spec common_send(Organization.t() | nil, String.t(), String.t(), [{atom(), any()}]) ::
          Swoosh.Email.t()
  def common_send(org, subject, body, opts \\ []) do
    team = Keyword.get(opts, :team, nil)
    send_to = Keyword.get(opts, :send_to, nil)
    in_cc = Keyword.get(opts, :in_cc, [])
    from_email = Keyword.get(opts, :from_email, sender())

    is_html = Keyword.get(opts, :is_html, false)

    # Subject can not have a line break
    subject = String.replace(subject, "\n", "")

    send_to = get_team_email(org, team, send_to)

    in_cc =
      if Keyword.get(opts, :ignore_cc_support) do
        in_cc
      else
        in_cc ++ [glific_support()]
      end

    new()
    |> to(send_to)
    |> from(from_email)
    |> cc(in_cc)
    |> subject(subject)
    |> add_body(body, is_html)
    |> inline_attachments(opts)
  end

  @spec get_team_email(Organization.t() | nil, String.t() | nil, tuple | nil) :: tuple()
  defp get_team_email(org, nil, nil), do: {org.name, org.email}

  defp get_team_email(_org, team, send_to) when team in [nil, ""], do: send_to

  defp get_team_email(org, team, _send_to) do
    case Map.get(org.team_emails, team) do
      nil ->
        {org.name, org.email}

      email_list when is_list(email_list) ->
        Enum.map(email_list, fn email ->
          {team, email}
        end)

      email ->
        {team, email}
    end
  end

  defp capture_log(
         {:ok, results},
         mail,
         %{category: category, organization_id: organization_id} = _attrs
       ) do
    {:ok, _} =
      %{
        category: category,
        organization_id: organization_id,
        status: "sent",
        content: %{data: "#{Glific.SafeLog.safe_inspect(Map.from_struct(mail))}"}
      }
      |> MailLog.create_mail_log()

    {:ok, results}
  end

  defp capture_log(
         {:error, error},
         mail,
         %{category: category, organization_id: organization_id} = _attrs
       ) do
    {:ok, _} =
      %{
        category: category,
        organization_id: organization_id,
        status: "error",
        content: %{data: "#{Glific.SafeLog.safe_inspect(Map.from_struct(mail))}"},
        error: "error while sending the mail. #{Glific.SafeLog.safe_inspect(error)}"
      }
      |> MailLog.create_mail_log()

    {:error, error}
  end
end
