defmodule GlificWeb.API.V1.SessionLoginCodeTest do
  use GlificWeb.ConnCase

  import Ecto.Query
  import ExUnit.CaptureLog
  import Mock
  import Swoosh.TestAssertions

  alias FunWithFlags.Store.Cache
  alias Glific.Contacts
  alias Glific.Contacts.Contact
  alias Glific.Fixtures
  alias Glific.Mails.MailLog
  alias Glific.Messages
  alias Glific.OTP
  alias Glific.OTP.WhatsApp
  alias Glific.Partners
  alias Glific.Repo
  alias Glific.Seeds.SeedsDev
  alias Glific.Users
  alias Glific.Users.LoginCode
  alias Glific.Users.User

  defmodule RaisingAdapter do
    @moduledoc false
    use Swoosh.Adapter

    @impl true
    def deliver(_mail, _config), do: raise("mail adapter crashed")
  end

  defmodule UnmatchedAdapter do
    @moduledoc false
    use Swoosh.Adapter

    @impl true
    def deliver(mail, _config), do: deliver_body(mail.text_body)

    defp deliver_body(nil), do: {:ok, %{}}
  end

  @password "Secret12345!"

  setup %{organization_id: organization_id} do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    Fixtures.set_bsp_partner_tokens()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)
    Fixtures.otp_hsm_fixture()
    put_env(:login_mfa_enabled, true)
    mock_provider(200)
    set_swoosh_global()

    # The OTP store outlives a test, so each test has its own phone.
    phone =
      "9198#{System.unique_integer([:positive]) |> rem(100_000_000) |> Integer.to_string() |> String.pad_leading(8, "0")}"

    contact = Fixtures.contact_fixture(%{phone: phone, bsp_status: :session_and_hsm})

    user =
      %User{}
      |> User.changeset(%{
        phone: phone,
        name: "Jane Jana",
        email: "jane@example.com",
        password: @password,
        password_confirmation: @password,
        contact_id: contact.id,
        organization_id: organization_id
      })
      |> Repo.insert!()

    %{user: user, contact: contact}
  end

  defp put_env(key, value) do
    original = Application.fetch_env!(:glific, key)
    Application.put_env(:glific, key, value)
    on_exit(fn -> Application.put_env(:glific, key, original) end)
  end

  defp mock_provider(post_status) do
    provider = fn
      %{method: :get} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(%{"walletResponse" => %{"currentBalance" => 1.7}})
        }

      %{method: :post} ->
        %Tesla.Env{status: post_status, body: Jason.encode!(%{"status" => "submitted"})}
    end

    Tesla.Mock.mock(provider)
    Tesla.Mock.mock_global(provider)
  end

  defp login(conn, user, password \\ @password) do
    params = %{"user" => %{"phone" => user.phone, "password" => password}}
    post(conn, Routes.api_v1_session_path(conn, :create), params)
  end

  defp verify(conn, mfa_token, otp) do
    params = %{"mfa_token" => mfa_token, "otp" => otp}
    post(conn, Routes.api_v1_session_path(conn, :verify_otp), params)
  end

  defp resend(conn, mfa_token) do
    post(conn, Routes.api_v1_session_path(conn, :resend_otp), %{"mfa_token" => mfa_token})
  end

  defp emailed_code do
    assert_receive {:email, email}
    [code] = Regex.run(~r/\d{6}/, email.text_body)
    code
  end

  defp mfa_token(conn, user), do: json_response(login(conn, user), 200)["data"]["mfa_token"]

  defp last_login(user), do: Repo.get!(User, user.id).last_login_at

  describe "a login that needs a code" do
    test "the password alone gives no session", %{conn: conn, user: user} do
      conn = login(conn, user)
      data = json_response(conn, 200)["data"]

      assert data["mfa_required"]
      assert data["sent_to"] == ["whatsapp", "email"]
      assert Map.keys(data) |> Enum.sort() == ["mfa_required", "mfa_token", "sent_to"]
      refute conn.private[:api_access_token]
      refute last_login(user)
    end

    test "the code completes the login once", %{conn: conn, user: user} do
      mfa_token = mfa_token(conn, user)
      code = emailed_code()

      data = conn |> verify(mfa_token, code) |> json_response(200) |> Map.fetch!("data")

      assert data["access_token"]
      assert data["renewal_token"]
      assert data["token_expiry_time"]
      assert last_login(user)
      assert conn |> verify(mfa_token, code) |> json_response(400)
    end

    test "both channels carry the same code", %{conn: conn, user: user} do
      test_pid = self()

      with_mock Messages, [:passthrough],
        send_verification_code: fn _contact, code ->
          send(test_pid, {:whatsapp_code, code})
          {:ok, :sent}
        end do
        login(conn, user)
      end

      assert_receive {:whatsapp_code, code}
      assert code == emailed_code()
    end

    test "a wrong password sends nothing", %{conn: conn, user: user} do
      assert conn |> login(user, "Wrong12345!") |> json_response(401)
      refute_receive {:email, _email}
    end

    test "the code is kept out of the mail log", %{conn: conn, user: user} do
      login(conn, user)
      code = emailed_code()

      mail_log = MailLog |> where([m], m.category == "login_code") |> Repo.one!()

      assert mail_log.content["data"] =~ "jane@example.com"
      refute mail_log.content["data"] =~ code
    end
  end

  describe "delivery" do
    test "a user without an email gets only WhatsApp", %{conn: conn, user: user} do
      user |> Ecto.Changeset.change(email: nil) |> Repo.update!()

      assert json_response(login(conn, user), 200)["data"]["sent_to"] == ["whatsapp"]
      refute_receive {:email, _email}
    end

    test "email alone is enough when WhatsApp fails", %{conn: conn, user: user} do
      mock_provider(400)
      data = json_response(login(conn, user), 200)["data"]

      assert data["sent_to"] == ["email"]
      assert conn |> verify(data["mfa_token"], emailed_code()) |> json_response(200)
    end

    test "WhatsApp alone is enough when email fails", %{conn: conn, user: user} do
      with_mock Glific.Communications.Mailer, [:passthrough],
        send: fn _mail, _attrs -> {:error, :refused} end do
        assert json_response(login(conn, user), 200)["data"]["sent_to"] == ["whatsapp"]
      end
    end

    test "a delivery that raises counts as failed", %{conn: conn, user: user} do
      with_mock Glific.Communications.Mailer, [:passthrough],
        send: fn _mail, _attrs -> raise "mail adapter crashed" end do
        assert json_response(login(conn, user), 200)["data"]["sent_to"] == ["whatsapp"]
      end
    end

    test "no channel working refuses the login", %{conn: conn, user: user} do
      user |> Ecto.Changeset.change(email: nil) |> Repo.update!()
      mock_provider(400)
      conn = login(conn, user)

      assert json_response(conn, 503)
      refute conn.private[:api_access_token]
    end

    test "falls back to the SaaS organization's number", %{user: user} do
      saas_organization = Fixtures.organization_fixture(%{shortcode: "saas-fallback"})
      test_pid = self()

      with_mocks [
        {Glific.Partners.Saas, [:passthrough], organization_id: fn -> saas_organization.id end},
        {Messages, [:passthrough],
         send_verification_code: fn contact, _code ->
           send(test_pid, {:sent_from, contact.organization_id})

           if contact.organization_id == saas_organization.id,
             do: {:ok, :sent},
             else: {:error, "template not approved"}
         end}
      ] do
        assert {:ok, ["whatsapp", "email"]} = LoginCode.send(user)
      end

      assert_receive {:sent_from, 1}
      assert_receive {:sent_from, saas_organization_id}
      assert saas_organization_id == saas_organization.id
    end

    test "a crashing mail adapter does not log the code", %{conn: conn, user: user} do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      for adapter <- [RaisingAdapter, UnmatchedAdapter] do
        put_env(Glific.Communications.Mailer, adapter: adapter)
        {log, code} = log_and_code_of_login(conn, user)

        assert log =~ "Error while sending the mail"
        assert log =~ "Login code not sent over email"
        refute log =~ code
      end
    end

    defp log_and_code_of_login(conn, user) do
      test_pid = self()

      log =
        with_mock Messages, [:passthrough],
          send_verification_code: fn _contact, code ->
            send(test_pid, {:whatsapp_code, code})
            {:ok, :sent}
          end do
          capture_log(fn ->
            assert json_response(login(conn, user), 200)["data"]["sent_to"] == ["whatsapp"]
          end)
        end

      assert_receive {:whatsapp_code, code}
      {log, code}
    end

    test "a contact that cannot be saved is logged without its phone", %{user: user} do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)
      mock_provider(400)
      saas_organization = Fixtures.organization_fixture(%{shortcode: "saas-refused"})

      changeset =
        %Contact{}
        |> Ecto.Changeset.change(phone: user.phone)
        |> Ecto.Changeset.add_error(:phone, "could not be saved")

      log =
        with_mocks [
          {Glific.Partners.Saas, [:passthrough], organization_id: fn -> saas_organization.id end},
          {Contacts, [:passthrough],
           contact_opted_in: fn _channel, _phone, _attrs, _opts -> {:error, changeset} end}
        ] do
          capture_log(fn -> assert {:ok, ["email"]} = LoginCode.send(user) end)
        end

      assert log =~ "could not be saved"
      refute log =~ user.phone
    end

    test "the SaaS contact is separate from the organization's own", %{contact: contact} do
      saas_organization = Fixtures.organization_fixture(%{shortcode: "saas-contact"})
      Partners.organization(saas_organization.id)
      Repo.put_process_state(contact.organization_id)

      with_mock Glific.Partners.Saas, [:passthrough],
        organization_id: fn -> saas_organization.id end do
        assert {:ok, saas_contact} = WhatsApp.saas_contact(contact.phone)
        assert saas_contact.organization_id == saas_organization.id
        assert saas_contact.id != contact.id
      end

      unchanged = Repo.get!(Contact, contact.id, skip_organization_id: true)
      assert unchanged.organization_id == contact.organization_id
    end
  end

  describe "verify_otp/2" do
    test "refuses a wrong code", %{conn: conn, user: user} do
      mfa_token = mfa_token(conn, user)
      code = emailed_code()
      wrong_code = if code == "000000", do: "000001", else: "000000"

      assert conn |> verify(mfa_token, wrong_code) |> json_response(400)
      assert conn |> verify(mfa_token, code) |> json_response(200)
    end

    test "refuses a password reset code", %{conn: conn, user: user} do
      mfa_token = mfa_token(conn, user)
      login_code = emailed_code()

      reset_code =
        fn -> OTP.generate_code(:auth, user.organization_id, user.phone) end
        |> Stream.repeatedly()
        |> Enum.find(&(&1 != login_code))

      assert conn |> verify(mfa_token, reset_code) |> json_response(400)
    end

    test "refuses a tampered, malformed or expired token", %{conn: conn, user: user} do
      expired_token =
        Phoenix.Token.sign(
          GlificWeb.Endpoint,
          "login mfa",
          %{user_id: user.id, organization_id: user.organization_id},
          signed_at: System.system_time(:second) - 301
        )

      for mfa_token <- ["tampered", %{"a" => "b"}, expired_token] do
        assert conn |> verify(mfa_token, "123456") |> json_response(401)
        assert conn |> resend(mfa_token) |> json_response(401)
      end
    end

    test "refuses a token issued by another organization", %{conn: conn, user: user} do
      foreign_token =
        Phoenix.Token.sign(GlificWeb.Endpoint, "login mfa", %{
          user_id: user.id,
          organization_id: user.organization_id + 1
        })

      assert conn |> verify(foreign_token, "123456") |> json_response(401)
    end

    test "refuses a request without its parameters", %{conn: conn} do
      assert conn
             |> post(Routes.api_v1_session_path(conn, :verify_otp), %{})
             |> json_response(400)

      assert conn
             |> post(Routes.api_v1_session_path(conn, :resend_otp), %{})
             |> json_response(400)
    end

    test "refuses when the organization was suspended after the password step", %{
      conn: conn,
      user: user
    } do
      mfa_token = mfa_token(conn, user)
      code = emailed_code()

      user.organization_id
      |> Partners.get_organization!()
      |> Partners.update_organization(%{status: :suspended})

      assert conn |> verify(mfa_token, code) |> json_response(403)
      assert conn |> resend(mfa_token) |> json_response(403)
    end

    test "refuses a token issued before a password change", %{conn: conn, user: user} do
      mfa_token = mfa_token(conn, user)
      code = emailed_code()

      {:ok, _user} =
        Users.update_user(user, %{
          password: "Changed12345!",
          password_confirmation: "Changed12345!"
        })

      assert conn |> verify(mfa_token, code) |> json_response(401)
      assert conn |> resend(mfa_token) |> json_response(401)
    end

    test "limits attempts across codes", %{conn: conn, user: user} do
      put_env(:rate_limit_api_login_code_verify, scale_ms: 600_000, count: 1)
      mfa_token = mfa_token(conn, user)
      code = emailed_code()

      verify(conn, mfa_token, "wrong")
      assert conn |> verify(mfa_token, code) |> json_response(429)
    end
  end

  describe "resend_otp/2" do
    test "sends the same code again", %{conn: conn, user: user} do
      mfa_token = mfa_token(conn, user)
      code = emailed_code()

      new_token = json_response(resend(conn, mfa_token), 200)["data"]["mfa_token"]
      assert code == emailed_code()
      assert conn |> verify(new_token, code) |> json_response(200)
    end

    test "a resend that fails leaves the earlier code working", %{conn: conn, user: user} do
      user |> Ecto.Changeset.change(email: nil) |> Repo.update!()
      test_pid = self()

      with_mock Messages, [:passthrough],
        send_verification_code: fn _contact, code ->
          send(test_pid, {:whatsapp_code, code})
          {:ok, :sent}
        end do
        send(test_pid, {:mfa_token, mfa_token(conn, user)})
      end

      assert_receive {:whatsapp_code, code}
      assert_receive {:mfa_token, mfa_token}

      mock_provider(400)
      assert conn |> resend(mfa_token) |> json_response(503)
      assert conn |> verify(mfa_token, code) |> json_response(200)
    end

    test "logging in again while a code is waiting returns a token for it", %{
      conn: conn,
      user: user
    } do
      put_env(:rate_limit_api_login_code_send, scale_ms: 600_000, count: 1)
      login(conn, user)
      code = emailed_code()

      data = json_response(login(conn, user), 200)["data"]
      assert data["sent_to"] == ["whatsapp", "email"]
      refute_receive {:email, _email}
      assert conn |> verify(data["mfa_token"], code) |> json_response(200)

      # The code is used up, so there is nothing left to enter.
      assert conn |> login(user) |> json_response(429)
    end

    test "logging in again after a failed send is rate limited", %{conn: conn, user: user} do
      put_env(:rate_limit_api_login_code_send, scale_ms: 600_000, count: 1)
      user |> Ecto.Changeset.change(email: nil) |> Repo.update!()
      mock_provider(400)

      assert conn |> login(user) |> json_response(503)
      assert conn |> login(user) |> json_response(429)
    end

    test "is rate limited together with the login", %{conn: conn, user: user} do
      put_env(:rate_limit_api_login_code_send, scale_ms: 600_000, count: 1)
      mfa_token = mfa_token(conn, user)

      assert conn |> resend(mfa_token) |> json_response(429)
    end
  end

  describe "logging in without a code" do
    setup do
      # The flag rows roll back with the test, but the flag cache does not.
      on_exit(&Cache.flush/0)
    end

    test "when it is switched off for the environment", %{conn: conn, user: user} do
      put_env(:login_mfa_enabled, false)

      assert json_response(login(conn, user), 200)["data"]["access_token"]
      refute_receive {:email, _email}
    end

    test "an exempt user skips it, a colleague does not", %{conn: conn, user: user} do
      colleague_contact = Fixtures.contact_fixture()

      colleague =
        Fixtures.user_fixture(%{
          phone: colleague_contact.phone,
          contact_id: colleague_contact.id,
          email: "colleague@example.com",
          password: @password,
          password_confirmation: @password
        })

      FunWithFlags.enable(:login_mfa_exempt, for_actor: user)

      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log([level: :info], fn ->
          assert json_response(login(conn, user), 200)["data"]["access_token"]
        end)

      assert log =~ "Login MFA skipped: user_id: '#{user.id}', exempt: 'user'"
      assert json_response(login(conn, colleague), 200)["data"]["mfa_required"]

      FunWithFlags.disable(:login_mfa_exempt, for_actor: user)
      assert json_response(login(conn, user), 200)["data"]["mfa_required"]
    end

    test "an exempt organization skips it", %{conn: conn, user: user} do
      FunWithFlags.enable(:login_mfa_exempt,
        for_actor: %{organization_id: user.organization_id}
      )

      assert json_response(login(conn, user), 200)["data"]["access_token"]
    end
  end
end
