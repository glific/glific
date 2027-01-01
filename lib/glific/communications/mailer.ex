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
   Sends an email to the given recipient. Pass `omit_body: true` for a mail carrying a credential,
   to keep its body out of the mail log.
  """
  @spec send(Swoosh.Email.t(), map()) :: {:ok, term} | {:error, term}
  def send(mail, %{category: _category, organization_id: _organization_id} = attrs) do
    ## We will do all the validation here.
    deliver(mail)
    |> capture_log(mail, attrs)
  end

  @doc false
  @spec handle_event(list(), any(), any(), any()) :: any()
  def handle_event([:swoosh, _action, event], _measurement, meta, _config)
      when event in [:exception] do
    Logger.error("Error while sending the mail: #{loggable_meta(meta)}")
  end

  def handle_event(_, _, _, _), do: nil

  # A body can carry a credential, and a stacktrace entry can hold the mail as a call argument.
  @spec loggable_meta(map()) :: String.t()
  defp loggable_meta(meta) do
    meta
    |> Map.replace_lazy(:email, &without_body/1)
    |> Map.replace_lazy(:emails, fn mails -> Enum.map(mails, &without_body/1) end)
    |> Map.replace_lazy(:stacktrace, fn entries -> Enum.map(entries, &without_arguments/1) end)
    |> Glific.SafeLog.safe_inspect()
  end

  @spec without_body(Swoosh.Email.t()) :: Swoosh.Email.t()
  defp without_body(mail), do: %{mail | text_body: nil, html_body: nil}

  @spec without_arguments(tuple()) :: tuple()
  defp without_arguments({module, function, arguments, location}) when is_list(arguments),
    do: {module, function, length(arguments), location}

  defp without_arguments(entry), do: entry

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

  @spec loggable_content(Swoosh.Email.t(), map()) :: map()
  defp loggable_content(mail, attrs) do
    content = %{
      "from" => address(mail.from),
      "to" => Enum.map(mail.to, &address/1),
      "cc" => Enum.map(mail.cc, &address/1),
      "bcc" => Enum.map(mail.bcc, &address/1),
      "reply_to" => address(mail.reply_to),
      "subject" => mail.subject,
      "text_body" => mail.text_body,
      "html_body" => mail.html_body,
      "attachments" => Enum.map(mail.attachments, & &1.filename)
    }

    if attrs[:omit_body], do: Map.drop(content, ["text_body", "html_body"]), else: content
  end

  @spec address(tuple() | String.t() | nil) :: map() | nil
  defp address({name, email}), do: %{"name" => name, "email" => email}
  defp address(email) when is_binary(email), do: %{"name" => "", "email" => email}
  defp address(nil), do: nil

  defp capture_log(
         {:ok, results},
         mail,
         %{category: category, organization_id: organization_id} = attrs
       ) do
    {:ok, _} =
      %{
        category: category,
        organization_id: organization_id,
        status: "sent",
        content: loggable_content(mail, attrs)
      }
      |> MailLog.create_mail_log()

    {:ok, results}
  end

  defp capture_log(
         {:error, error},
         mail,
         %{category: category, organization_id: organization_id} = attrs
       ) do
    {:ok, _} =
      %{
        category: category,
        organization_id: organization_id,
        status: "error",
        content: loggable_content(mail, attrs),
        error: "error while sending the mail. #{Glific.SafeLog.safe_inspect(error)}"
      }
      |> MailLog.create_mail_log()

    {:error, error}
  end
end
