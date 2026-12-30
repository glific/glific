defmodule Glific.Mails.LoginCodeMail do
  @moduledoc """
  The email carrying a staff user's one-time login code.
  """

  alias Glific.Communications.Mailer
  alias Glific.Users.User

  @doc "Builds the login code email for the user."
  @spec new_mail(User.t(), String.t()) :: Swoosh.Email.t()
  def new_mail(user, code) do
    Mailer.common_send(nil, "Your Glific login code", body(user.name, code),
      send_to: [{user.name, user.email}],
      ignore_cc_support: true
    )
  end

  @spec body(String.t(), String.t()) :: String.t()
  defp body(name, code) do
    """
    Hi #{name},

    Your Glific login code is #{code}

    The code works for 5 minutes. Do not share it with anyone.

    If you did not try to log in, reset your password and report this to support@glific.org.

    Team Glific
    """
  end
end
