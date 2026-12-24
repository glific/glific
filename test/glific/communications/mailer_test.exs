defmodule Glific.Communications.MailerTest do
  use Glific.DataCase

  import Swoosh.TestAssertions

  alias Glific.Communications.Mailer
  alias Swoosh.Email

  setup do
    Application.put_env(:glific, :allowed_email_domains, ["glific.org", "projecttech4dev.org"])
    on_exit(fn -> Application.put_env(:glific, :allowed_email_domains, []) end)
    :ok
  end

  test "restrict_recipients/1 keeps only allowed domains" do
    mail =
      Email.new(
        to: [{"NGO", "admin@ngo.org"}, {"Team", "team@projecttech4dev.org"}],
        cc: [{"Partner", "partner@ngo.org"}, Mailer.glific_support()],
        bcc: [{"Other", "other@example.com"}]
      )

    restricted = Mailer.restrict_recipients(mail)

    assert restricted.to == [{"Team", "team@projecttech4dev.org"}]
    assert restricted.cc == [Mailer.glific_support()]
    assert restricted.bcc == []
  end

  test "restrict_recipients/1 sends to Glific support when no recipient is allowed" do
    mail = Email.new(to: [{"NGO", "admin@ngo.org"}], cc: [Mailer.glific_support()])

    restricted = Mailer.restrict_recipients(mail)

    assert restricted.to == [Mailer.glific_support()]
    assert restricted.cc == []
  end

  test "restrict_recipients/1 matches domains case-insensitively" do
    mail = Email.new(to: [{"Support", "Support@Glific.ORG"}])

    assert Mailer.restrict_recipients(mail).to == [{"Support", "Support@Glific.ORG"}]
  end

  test "restrict_recipients/1 leaves the mail unchanged when no domains are configured" do
    Application.put_env(:glific, :allowed_email_domains, [])
    mail = Email.new(to: [{"NGO", "admin@ngo.org"}])

    assert Mailer.restrict_recipients(mail) == mail
  end

  test "send/2 delivers only to allowed recipients", %{organization_id: organization_id} do
    mail =
      Email.new(
        to: [{"NGO", "admin@ngo.org"}],
        cc: [Mailer.glific_support()],
        from: Mailer.sender(),
        subject: "Low balance"
      )

    assert {:ok, _} = Mailer.send(mail, %{category: "test", organization_id: organization_id})

    assert_email_sent(to: [Mailer.glific_support()], subject: "Low balance")
  end
end
