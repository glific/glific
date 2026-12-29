defmodule GlificWeb.API.V1.RegistrationControllerTest do
  use GlificWeb.ConnCase

  require Logger

  import Ecto.Query
  import ExUnit.CaptureLog
  import Mock

  alias GlificWeb.API.V1.RegistrationController

  alias Glific.{
    Contacts,
    Contacts.Contact,
    Fixtures,
    Messages.Message,
    OTP,
    Partners.Saas,
    Repo,
    Seeds.SeedsDev,
    Templates.SessionTemplate,
    Users
  }

  @password "Secret12345!"
  @captcha_url "https://www.google.com/recaptcha/api/siteverify"

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_contacts()
    Fixtures.set_bsp_partner_tokens()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)
    Fixtures.otp_hsm_fixture()
    :ok
  end

  describe "create/2" do
    @valid_params %{
      "user" => %{
        "phone" => "+919820198765",
        "name" => "John Doe",
        "password" => @password,
        "password_confirmation" => @password
      }
    }

    test "with valid params", %{conn: conn} do
      receiver = Fixtures.contact_fixture()
      {:ok, otp} = RegistrationController.create_and_send_verification_code(receiver, 1)

      valid_params = %{
        "user" => %{
          "phone" => receiver.phone,
          "name" => receiver.name,
          "password" => @password,
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :create, valid_params))

      assert json = json_response(conn, 200)
      assert json["data"]["access_token"]
      assert json["data"]["renewal_token"]
      assert json["data"]["token_expiry_time"]

      {:ok, _contact} =
        Repo.fetch_by(Contact, %{
          phone: receiver.phone,
          organization_id: conn.assigns[:organization_id]
        })
    end

    test "a password that fails the policy does not spend the OTP", %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      {:ok, otp} = RegistrationController.create_and_send_verification_code(receiver, 1)

      params = %{
        "user" => %{
          "phone" => receiver.phone,
          "name" => receiver.name,
          "password" => "weakpassword",
          "otp" => otp
        }
      }

      rejected = post(conn, Routes.api_v1_registration_path(conn, :create, params))

      assert "must contain at least one digit" in json_response(rejected, 500)["error"]["errors"][
               "password"
             ]

      params = put_in(params, ["user", "password"], @password)
      accepted = post(conn, Routes.api_v1_registration_path(conn, :create, params))
      assert json_response(accepted, 200)["data"]["access_token"]
    end

    test "with password less than minimum characters should give error",
         %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      {:ok, otp} = RegistrationController.create_and_send_verification_code(receiver, 1)

      valid_params = %{
        "user" => %{
          "phone" => receiver.phone,
          "name" => receiver.name,
          "password" => "Secret12",
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :create, valid_params))

      assert json = json_response(conn, 500)

      assert json["error"]["status"] == 500

      assert json["error"]["errors"] ==
               %{
                 "password" => [
                   "must contain at least one special character",
                   "should be at least 12 character(s)"
                 ]
               }
    end

    test "with wrong otp", %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      invalid_params =
        @valid_params
        |> put_in(["user", "phone"], receiver.phone)
        |> put_in(["user", "otp"], "wrong_otp")

      conn = post(conn, Routes.api_v1_registration_path(conn, :create, invalid_params))

      assert json = json_response(conn, 500)
      assert json["error"]["status"] == 500
    end

    test "with invalid params", %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      {:ok, otp} = RegistrationController.create_and_send_verification_code(receiver, 1)

      invalid_params = %{
        "user" => %{
          "phone" => "incorrect_phone",
          "name" => receiver.name,
          "password" => @password,
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :create, invalid_params))

      assert json = json_response(conn, 500)

      assert json["error"]["message"] == "Couldn't create user"
      assert json["error"]["status"] == 500
    end
  end

  describe "create/2 without a matching contact" do
    test "a verified phone with no contact gets an error response, not a crash", %{conn: conn} do
      phone = "919800000123"
      otp = OTP.generate_code(:auth, 1, phone)

      params = %{
        "user" => %{
          "phone" => phone,
          "name" => "No contact",
          "password" => @password,
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :create, params))

      assert %{"error" => %{"errors" => ["Contact not found"]}} = json_response(conn, 500)
    end
  end

  describe "send_otp/2" do
    setup do
      provider = fn
        %{method: :post} ->
          %Tesla.Env{
            body:
              "{\n  \"success\": true,\n  \"challenge_ts\": \"2023-01-09T04:58:39Z\",\n  \"hostname\": \"glific.test\",\n  \"score\": 0.9,\n  \"action\": \"register\"\n}",
            status: 200
          }

        %{method: :get, url: "https://partner.gupshup.io/partner/app/Glific42/wallet/balance"} ->
          %Tesla.Env{
            status: 200,
            body:
              "{\"status\":\"success\",\"walletResponse\":{\"currency\":\"USD\",\"currentBalance\":1.787,\"overDraftLimit\":-20.0}}"
          }
      end

      Tesla.Mock.mock(provider)
      Tesla.Mock.mock_global(provider)

      :ok
    end

    test "send otp successfully from NGO bot when balance is greater than 0", %{conn: conn} do
      valid_params = %{
        "user" => %{"phone" => "918456732456", "registration" => "true", "token" => "some_token"}
      }

      conn =
        post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))

      assert json = json_response(conn, 200)
      assert get_in(json, ["data", "phone"]) == valid_params["user"]["phone"]
    end

    test "send_otp is rate limited to one request per IP within the window", %{conn: conn} do
      rate_limit_key = "send_otp:#{GlificWeb.Tenants.remote_ip(conn)}"
      original_config = Application.get_env(:glific, :rate_limit_api_otp)
      Application.put_env(:glific, :rate_limit_api_otp, scale_ms: 30_000, count: 1)
      ExRated.delete_bucket(rate_limit_key)

      on_exit(fn ->
        Application.put_env(:glific, :rate_limit_api_otp, original_config)
        ExRated.delete_bucket(rate_limit_key)
      end)

      valid_params = %{
        "user" => %{"phone" => "918456732456", "registration" => "true", "token" => "some_token"}
      }

      first = post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))
      assert json_response(first, 200)

      second = post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))
      assert json = json_response(second, 429)

      assert get_in(json, ["error", "message"]) ==
               "An OTP was just sent. Please try again in 30 seconds."
    end

    test "send otp to invalid contact", %{conn: conn} do
      phone = nil

      invalid_params = %{
        "user" => %{"phone" => phone, "registration" => "true", "token" => "some_token"}
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp, invalid_params))

      assert json = json_response(conn, 400)
      assert get_in(json, ["error", "message"]) == "Cannot send the otp to #{phone}"
    end

    test "send otp to existing user will return an error", %{conn: conn} do
      [user | _] = Users.list_users(%{filter: %{organization_id: conn.assigns[:organization_id]}})
      phone = user.phone

      invalid_params = %{
        "user" => %{"phone" => phone, "registration" => "true", "token" => "some_token"}
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp, invalid_params))

      assert json = json_response(conn, 400)

      assert get_in(json, ["error", "message"]) ==
               "Account with phone number #{phone} already exists"
    end

    test "send otp to a non existing contact should not disclose that the account is missing",
         %{conn: conn} do
      phone = "912345375758"

      invalid_params = %{
        "user" => %{"phone" => phone, "registration" => "false", "token" => "some_token"}
      }

      conn =
        await_tasks(fn ->
          post(conn, Routes.api_v1_registration_path(conn, :send_otp), invalid_params)
        end)

      assert json = json_response(conn, 200)

      assert get_in(json, ["data", "message"]) ==
               "If you have an account, you will receive an OTP to confirm"
    end

    test "OTP delivery failure when registration is false is not disclosed to the caller",
         %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      Contacts.contact_opted_in(:whatsapp, receiver.phone, %{
        organization_id: receiver.organization_id
      })

      {:ok, receiver} = Contacts.update_contact(receiver, %{status: :invalid})
      Fixtures.user_fixture(%{phone: receiver.phone})

      invalid_params = %{
        "user" => %{"phone" => receiver.phone, "registration" => "false", "token" => "some_token"}
      }

      conn =
        await_tasks(fn ->
          post(conn, Routes.api_v1_registration_path(conn, :send_otp), invalid_params)
        end)

      # Even when delivery fails for an existing account, the response must match the
      # account-missing case so account existence cannot be enumerated.
      assert json = json_response(conn, 200)

      assert get_in(json, ["data", "message"]) ==
               "If you have an account, you will receive an OTP to confirm"
    end

    test "a refused otp is logged with the provider's reason and a masked phone", %{conn: conn} do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      provider = fn
        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"walletResponse" => %{"currentBalance" => 1.7}})
          }

        %{method: :post} ->
          %Tesla.Env{status: 400, body: "template not approved"}
      end

      provider = with_captcha(provider)

      Tesla.Mock.mock(provider)
      Tesla.Mock.mock_global(provider)

      existing_phone = "918456732457"

      Fixtures.contact_fixture(%{phone: existing_phone, bsp_status: :hsm})
      Fixtures.user_fixture(%{phone: existing_phone})

      for {phone, registration, status} <- [
            {"918456732456", "true", 400},
            {existing_phone, "false", 200}
          ] do
        params = %{
          "user" => %{"phone" => phone, "registration" => registration, "token" => "some_token"}
        }

        log =
          capture_log(fn ->
            conn =
              await_tasks(fn ->
                post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)
              end)

            assert json_response(conn, status)
          end)

        assert log =~ "template not approved"
        assert log =~ "9184567*****"
        refute log =~ phone
      end
    end

    test "a contact that cannot be saved is logged without its phone", %{conn: conn} do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      phone = "918456732456"
      changeset = %Contact{} |> Ecto.Changeset.change(phone: phone)
      changeset = Ecto.Changeset.add_error(changeset, :phone, "could not be saved")

      log =
        with_mock Contacts, [:passthrough],
          contact_opted_in: fn _channel, _phone, _attrs, _opts -> {:error, changeset} end do
          capture_log(fn ->
            params = %{
              "user" => %{"phone" => phone, "registration" => "true", "token" => "a_token"}
            }

            conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)
            assert json_response(conn, 400)
          end)
        end

      assert log =~ "could not be saved"
      refute log =~ phone
    end

    test "the reset response does not wait for the provider", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{bsp_status: :hsm})
      Fixtures.user_fixture(%{phone: contact.phone})
      test_pid = self()

      # Each provider call blocks until released; the long timeout is only for cleanup. A
      # response that returns while a call is held proves the request did not wait on it.
      Tesla.Mock.mock_global(
        with_captcha(fn _request ->
          send(test_pid, {:provider_called, self()})

          receive do
            :release -> :ok
          after
            30_000 -> :ok
          end

          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"walletResponse" => %{"currentBalance" => 1.7}})
          }
        end)
      )

      params = %{
        "user" => %{"phone" => contact.phone, "registration" => "false", "token" => "some_token"}
      }

      responder =
        Task.async(fn ->
          conn
          |> post(Routes.api_v1_registration_path(conn, :send_otp), params)
          |> json_response(200)
        end)

      assert_receive {:provider_called, first_call}, 1_000
      refute first_call == test_pid
      assert {:ok, _body} = Task.yield(responder, 1_000)

      release_provider_calls(first_call)
    end

    test "a send that raises gives the same reset response as an unknown phone", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{bsp_status: :hsm})
      Fixtures.user_fixture(%{phone: contact.phone})

      # The send raises when the organization has no verify_otp template.
      SessionTemplate
      |> Repo.get_by!(shortcode: "verify_otp", organization_id: 1)
      |> Repo.delete!()

      params = %{
        "user" => %{"phone" => contact.phone, "registration" => "false", "token" => "some_token"}
      }

      with_mock Appsignal, [:passthrough],
        send_error: fn _kind, _reason, _stacktrace -> :ok end do
        conn =
          await_tasks(fn ->
            post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)
          end)

        assert json_response(conn, 200)["data"]["message"] ==
                 "If you have an account, you will receive an OTP to confirm"

        assert_called(Appsignal.send_error(:error, :_, :_))
      end
    end

    test "send otp to optout contact will optin the contact again", %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      Contacts.contact_opted_out(
        :whatsapp,
        receiver.phone,
        receiver.organization_id,
        DateTime.utc_now()
      )

      valid_params = %{
        "user" => %{"phone" => receiver.phone, "registration" => "true", "token" => "some_token"}
      }

      post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))

      updated_contact = Repo.get_by!(Contact, %{phone: receiver.phone})
      assert updated_contact.bsp_status in [:hsm, :session_and_hsm]
      assert updated_contact.optin_status == true
    end

    test "send otp from Glific when NGO's wallet balance is less than 0", %{conn: conn} do
      org = Fixtures.organization_fixture(%{shortcode: "neworg"})

      conn = assign(conn, :organization_id, org.id)

      valid_params = %{
        "user" => %{"phone" => "918456732456", "registration" => "true", "token" => "some_token"}
      }

      glific_org_id = Saas.organization_id()

      Tesla.Mock.mock(fn
        %{
          method: :post
        } ->
          %Tesla.Env{
            body:
              "{\n  \"success\": true,\n  \"challenge_ts\": \"2023-01-09T04:58:39Z\",\n  \"hostname\": \"glific.test\",\n  \"score\": 0.9,\n  \"action\": \"register\"\n}",
            status: 200
          }

        %{method: :get, url: url} = env ->
          if String.contains?(url, "/wallet/balance") do
            %Tesla.Env{
              status: 200,
              body:
                "{\"status\":\"success\",\"walletResponse\":{\"currency\":\"USD\",\"currentBalance\":-1.787,\"overDraftLimit\":-20.0}}"
            }
          else
            env
          end
      end)

      conn =
        post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))

      assert json = json_response(conn, 200)
      assert get_in(json, ["data", "phone"]) == valid_params["user"]["phone"]

      contact =
        Repo.get_by!(Contacts.Contact,
          phone: valid_params["user"]["phone"]
        )

      # it used the fallback org
      assert contact.organization_id == glific_org_id
      assert contact.organization_id != org.id
    end

    test "send otp with registration 'false' flag when NGO's wallet balance is less than 0", %{
      conn: conn
    } do
      org = Fixtures.organization_fixture(%{shortcode: "neworg"})

      conn = assign(conn, :organization_id, org.id)

      # create a user for a contact
      receiver = Fixtures.contact_fixture(%{organization_id: org.id, phone: "918456732452"})

      Contacts.contact_opted_in(:whatsapp, receiver.phone, %{
        organization_id: receiver.organization_id
      })

      {:ok, _user} =
        %{
          "phone" => receiver.phone,
          "name" => receiver.name,
          "password" => @password,
          "password_confirmation" => @password,
          "contact_id" => receiver.id,
          "organization_id" => receiver.organization_id
        }
        |> Users.create_user()

      valid_params = %{
        "user" => %{"phone" => "918456732452", "registration" => "false", "token" => "some_token"}
      }

      glific_org_id = Saas.organization_id()

      Tesla.Mock.mock_global(fn
        %{
          method: :post
        } ->
          %Tesla.Env{
            body:
              "{\n  \"success\": true,\n  \"challenge_ts\": \"2023-01-09T04:58:39Z\",\n  \"hostname\": \"glific.test\",\n  \"score\": 0.9,\n  \"action\": \"register\"\n}",
            status: 200
          }

        %{method: :get, url: url} = env ->
          if String.contains?(url, "/wallet/balance") do
            %Tesla.Env{
              status: 200,
              body:
                "{\"status\":\"success\",\"walletResponse\":{\"currency\":\"USD\",\"currentBalance\":-1.787,\"overDraftLimit\":-20.0}}"
            }
          else
            env
          end
      end)

      conn =
        await_tasks(fn ->
          post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))
        end)

      assert json = json_response(conn, 200)
      assert get_in(json, ["data", "phone"]) == valid_params["user"]["phone"]

      # it used the fallback org
      assert Repo.get_by(
               Contact,
               [phone: valid_params["user"]["phone"], organization_id: glific_org_id],
               skip_organization_id: true
             )
    end

    test "forget-password falls back to Glific when NGO contact is not deliverable and balance is low",
         %{conn: conn} do
      # Regression for glific/glific#4598: an org with no balance should still
      # deliver the reset-password OTP from the prod Glific account, even when
      # the contact cannot be messaged directly in the NGO org (e.g. opted out
      # or outside the 24h window). Previously the deliverability check ran
      # against the NGO-org contact *before* switching to Glific, so the flow
      # aborted with "Cannot send the otp" and no OTP was sent.
      org = Fixtures.organization_fixture(%{shortcode: "neworg"})

      conn = assign(conn, :organization_id, org.id)

      receiver =
        Fixtures.contact_fixture(%{
          organization_id: org.id,
          phone: "918456732452",
          optin_time: nil,
          optin_status: false,
          bsp_status: :none
        })

      {:ok, _user} =
        %{
          "phone" => receiver.phone,
          "name" => receiver.name,
          "password" => @password,
          "password_confirmation" => @password,
          "contact_id" => receiver.id,
          "organization_id" => org.id
        }
        |> Users.create_user()

      glific_org_id = Saas.organization_id()

      Tesla.Mock.mock_global(fn
        %{method: :post} ->
          %Tesla.Env{
            body:
              "{\n  \"success\": true,\n  \"challenge_ts\": \"2023-01-09T04:58:39Z\",\n  \"hostname\": \"glific.test\",\n  \"score\": 0.9,\n  \"action\": \"register\"\n}",
            status: 200
          }

        %{method: :get, url: url} = env ->
          if String.contains?(url, "/wallet/balance") do
            %Tesla.Env{
              status: 200,
              body:
                "{\"status\":\"success\",\"walletResponse\":{\"currency\":\"USD\",\"currentBalance\":-1.787,\"overDraftLimit\":-20.0}}"
            }
          else
            env
          end
      end)

      valid_params = %{
        "user" => %{"phone" => receiver.phone, "registration" => "false", "token" => "some_token"}
      }

      conn =
        await_tasks(fn ->
          post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))
        end)

      assert json = json_response(conn, 200)
      assert get_in(json, ["data", "phone"]) == receiver.phone

      # the fallback opts the contact into the Glific org and sends from there,
      # so a contact for this phone now exists under the Glific org (scope the
      # lookup explicitly since a separate NGO-org contact also exists)
      assert contact =
               Repo.get_by(
                 Contact,
                 [phone: receiver.phone, organization_id: glific_org_id],
                 skip_organization_id: true
               )

      assert contact.organization_id == glific_org_id
    end

    test "send otp with registration 'false' flag to existing user should succeed", %{conn: conn} do
      # create a user for a contact
      receiver = Fixtures.contact_fixture()

      Contacts.contact_opted_in(:whatsapp, receiver.phone, %{
        organization_id: receiver.organization_id
      })

      {:ok, user} =
        %{
          "phone" => receiver.phone,
          "name" => receiver.name,
          "password" => @password,
          "password_confirmation" => @password,
          "contact_id" => receiver.id,
          "organization_id" => Fixtures.get_org_id()
        }
        |> Users.create_user()

      valid_params = %{
        "user" => %{
          "phone" => user.phone,
          "registration" => "false",
          "token" => "some_token"
        }
      }

      conn =
        await_tasks(fn ->
          post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))
        end)

      assert json = json_response(conn, 200)

      # Same neutral message as the non-existing case so account existence is not disclosed
      assert get_in(json, ["data", "message"]) ==
               "If you have an account, you will receive an OTP to confirm"
    end

    test "a registration otp without a captcha token is refused", %{conn: conn} do
      phone = "918456732456"
      params = %{"user" => %{"phone" => phone, "registration" => "true"}}

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)

      assert json_response(conn, 400)["error"]["message"] == "Captcha token is missing"
      assert {:error, _} = Repo.fetch_by(Contact, %{phone: phone})
    end

    test "a password reset otp without a captcha token is refused", %{conn: conn} do
      params = %{"user" => %{"phone" => "918456732456", "registration" => "false"}}

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)

      assert json_response(conn, 400)["error"]["message"] == "Captcha token is missing"
    end

    test "an unknown registration value is refused", %{conn: conn} do
      params = %{
        "user" => %{"phone" => "918456732456", "registration" => "maybe", "token" => "a_token"}
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)

      assert json_response(conn, 400)["error"]["message"] == "Invalid registration value"
    end

    test "a captcha token minted for another action is refused", %{conn: conn} do
      Tesla.Mock.mock(fn %{method: :post, url: @captcha_url} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(%{"success" => true, "score" => 0.9, "action" => "reachout"})
        }
      end)

      params = %{
        "user" => %{"phone" => "918456732456", "registration" => "false", "token" => "a_token"}
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)

      assert json_response(conn, 400)["error"]["message"] ==
               "Failed to verify Google Captcha: unexpected action \"reachout\""
    end

    test "a signed-in user gets a password otp without a captcha token", %{
      conn: conn,
      manager: manager
    } do
      params = %{"user" => %{"phone" => manager.phone, "registration" => "false"}}
      conn = api_auth_conn(conn, manager)

      conn =
        await_tasks(fn ->
          post(conn, Routes.api_v1_registration_path(conn, :send_otp), params)
        end)

      assert json_response(conn, 200)["data"]["message"] ==
               "If you have an account, you will receive an OTP to confirm"
    end

    test "send otp when Gupshup is not active", %{conn: conn} do
      org = Fixtures.organization_fixture(%{shortcode: "neworg"})

      conn = assign(conn, :organization_id, org.id)

      valid_params = %{
        "user" => %{"phone" => "919999999999", "registration" => "true", "token" => "some_token"}
      }

      glific_org_id = Saas.organization_id()

      org =
        Fixtures.organization_fixture(%{
          shortcode: "shortcode"
        })

      Tesla.Mock.mock(fn
        %{
          method: :post
        } ->
          %Tesla.Env{
            body:
              "{\n  \"success\": true,\n  \"challenge_ts\": \"2023-01-09T04:58:39Z\",\n  \"hostname\": \"glific.test\",\n  \"score\": 0.9,\n  \"action\": \"register\"\n}",
            status: 200
          }

        %{method: :get, url: url} = _env ->
          if String.contains?(url, "/wallet/balance") do
            %Tesla.Env{
              status: 500,
              body:
                "{\"status\":\"error\",\"message\":\"Unauthorised access to the resource. Please review request parameters and headers and retry\"}"
            }
          end
      end)

      _org = Map.put(org, :services, Map.put(org.services, "bsp", nil))

      conn = post(conn, Routes.api_v1_registration_path(conn, :send_otp, valid_params))
      assert json = json_response(conn, 200)
      assert get_in(json, ["data", "phone"]) == valid_params["user"]["phone"]

      contact =
        Repo.get_by!(Contacts.Contact,
          phone: valid_params["user"]["phone"]
        )

      # it used the fallback org
      assert contact.organization_id == glific_org_id
      assert contact.organization_id != org.id
    end
  end

  describe "reset_password/2" do
    @password "Secret12345!"
    @new_password "Not12345678!"

    def user_fixture do
      # create a user for a contact
      receiver = Fixtures.contact_fixture()

      valid_user_attrs = %{
        "phone" => receiver.phone,
        "name" => receiver.name,
        "password" => @password,
        "password_confirmation" => @password,
        "contact_id" => receiver.id,
        "organization_id" => Fixtures.get_org_id()
      }

      {:ok, user} =
        valid_user_attrs
        |> Users.create_user()

      user
    end

    test "with valid params", %{conn: conn} do
      user = user_fixture() |> Repo.preload([:contact])

      # reset password of a user
      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      valid_params = %{
        "user" => %{
          "phone" => user.phone,
          "password" => @new_password,
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :reset_password, valid_params))
      assert json = json_response(conn, 200)
      assert json["data"]["access_token"]
      assert json["data"]["renewal_token"]
      assert json["data"]["token_expiry_time"]
    end

    test "with an otp minted by the trial signup flow", %{conn: conn} do
      user = user_fixture()

      # The trial flow mails its OTP to a self-declared address, so a code minted there must
      # never authorize a password reset for the same phone.
      invalid_params = %{
        "user" => %{
          "phone" => user.phone,
          "password" => @new_password,
          "otp" => OTP.generate_code(:trial, 1, user.phone)
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :reset_password, invalid_params))
      assert json = json_response(conn, 500)
      assert json["error"]["status"] == 500
      assert json["error"]["message"] == "Couldn't update user password"
      assert Repo.get!(Users.User, user.id).password_hash == user.password_hash
    end

    test "with an otp requested from another organization", %{conn: conn} do
      user = user_fixture()
      other_org = low_balance_organization_with_user(user.phone)

      otp = request_otp(conn, other_org.id, user.phone)
      Repo.put_organization_id(user.organization_id)

      conn = reset_password(conn, user.organization_id, user.phone, otp)

      assert json = json_response(conn, 500)
      assert json["error"]["message"] == "Couldn't update user password"
      assert Repo.get!(Users.User, user.id).password_hash == user.password_hash
    end

    test "with an otp delivered by the SaaS organization for one with no balance", %{conn: conn} do
      phone = "918456732452"
      org = low_balance_organization_with_user(phone)

      Repo.put_organization_id(org.id)
      otp = request_otp(conn, org.id, phone)

      contact_organization_ids =
        Contact
        |> where([c], c.phone == ^phone)
        |> select([c], c.organization_id)
        |> Repo.all(skip_organization_id: true)

      assert Enum.sort(contact_organization_ids) == Enum.sort([org.id, Saas.organization_id()])

      Repo.put_organization_id(org.id)
      conn = reset_password(conn, org.id, phone, otp)

      assert json_response(conn, 200)["data"]["access_token"]
    end

    test "never stores the otp as a message", %{conn: conn} do
      phone = "918456732452"
      org = low_balance_organization_with_user(phone)

      otp = request_otp(conn, org.id, phone)

      refute Message
             |> where([m], like(m.body, ^"%#{otp}%"))
             |> Repo.exists?(skip_organization_id: true)
    end

    defp low_balance_organization_with_user(phone) do
      org = Fixtures.organization_fixture(%{shortcode: "low_balance_org"})
      contact = Fixtures.contact_fixture(%{organization_id: org.id, phone: phone})

      {:ok, _user} =
        Users.create_user(%{
          "phone" => phone,
          "name" => contact.name,
          "password" => @password,
          "password_confirmation" => @password,
          "contact_id" => contact.id,
          "organization_id" => org.id
        })

      org
    end

    # Requests a reset code on the organization's host and reads it off the provider request.
    defp request_otp(conn, organization_id, phone) do
      test_pid = self()

      provider =
        with_captcha(fn
          %{method: :post, body: body} ->
            send(test_pid, {:provider_request, URI.decode_query(body)})
            %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "submitted"})}

          %{method: :get} ->
            %Tesla.Env{
              status: 200,
              body: Jason.encode!(%{"walletResponse" => %{"currentBalance" => -1.7}})
            }
        end)

      # The captcha is checked in the request process, which the setup's local mock answers.
      Tesla.Mock.mock(provider)
      Tesla.Mock.mock_global(provider)

      params = %{"user" => %{"phone" => phone, "registration" => "false", "token" => "a_token"}}

      conn = assign(conn, :organization_id, organization_id)
      path = Routes.api_v1_registration_path(conn, :send_otp, params)

      assert await_tasks(fn -> post(conn, path) end) |> json_response(200)

      assert_received {:provider_request, %{"destination" => ^phone} = request}
      [code] = Regex.run(~r/\d{6}/, request["message"] || template_params(request))
      code
    end

    defp template_params(request),
      do: Jason.decode!(request["template"])["params"] |> Enum.join(" ")

    # Releases the held provider call and any that follow, then waits for the background task to
    # exit, so the test does not drop its sandbox and mock while the task is still running.
    defp release_provider_calls(call) do
      ref = Process.monitor(call)
      send(call, :release)
      drain_provider_calls(ref)
    end

    defp drain_provider_calls(ref) do
      receive do
        {:provider_called, next_call} ->
          send(next_call, :release)
          drain_provider_calls(ref)

        {:DOWN, ^ref, :process, _pid, _reason} ->
          :ok
      after
        5_000 -> flunk("background send task did not finish")
      end
    end

    defp reset_password(conn, organization_id, phone, otp) do
      params = %{"user" => %{"phone" => phone, "password" => @new_password, "otp" => otp}}

      conn
      |> assign(:organization_id, organization_id)
      |> post(Routes.api_v1_registration_path(conn, :reset_password, params))
    end

    test "with wrong otp", %{conn: conn} do
      user = user_fixture()

      invalid_params = %{
        "user" => %{
          "phone" => user.phone,
          "password" => @new_password,
          "otp" => "incorrect otp"
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :reset_password, invalid_params))

      assert json = json_response(conn, 500)
      assert json["error"]["status"] == 500
    end

    test "with incorrect phone number", %{conn: conn} do
      user = user_fixture() |> Repo.preload([:contact])

      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      invalid_params = %{
        "user" => %{
          "phone" => "incorrect_phone",
          "password" => @new_password,
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :create, invalid_params))

      assert json = json_response(conn, 500)
      assert json["error"]["status"] == 500
    end

    test "a password that fails the policy does not spend the reset OTP", %{conn: conn} do
      user = user_fixture() |> Repo.preload([:contact])

      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      params = %{"user" => %{"phone" => user.phone, "password" => "weakpassword", "otp" => otp}}

      rejected = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))

      assert "must contain at least one digit" in json_response(rejected, 500)["error"]["errors"][
               "password"
             ]

      params = put_in(params, ["user", "password"], @new_password)
      accepted = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))
      assert json_response(accepted, 200)["data"]["access_token"]
    end

    test "a password containing the stored name does not spend the reset OTP", %{conn: conn} do
      user =
        user_fixture()
        |> Ecto.Changeset.change(name: "Priya Sharma")
        |> Repo.update!()
        |> Repo.preload([:contact])

      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      params = %{"user" => %{"phone" => user.phone, "password" => "Sharma@Pass123", "otp" => otp}}

      rejected = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))

      assert json_response(rejected, 500)["error"]["errors"]["password"] == [
               "must not contain your name"
             ]

      assert Repo.get!(Users.User, user.id).password_hash == user.password_hash

      params = put_in(params, ["user", "password"], @new_password)
      accepted = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))
      assert json_response(accepted, 200)["data"]["access_token"]

      replayed = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))
      assert json_response(replayed, 500)["error"]["message"] == "Couldn't update user password"
    end

    test "the current password is refused without spending the reset OTP", %{conn: conn} do
      user = user_fixture() |> Repo.preload([:contact])

      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      params = %{"user" => %{"phone" => user.phone, "password" => "Secret12345!", "otp" => otp}}
      rejected = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))

      assert json_response(rejected, 500)["error"]["errors"]["password"] == [
               "must be different from your current password"
             ]

      params = put_in(params, ["user", "password"], @new_password)
      accepted = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))
      assert json_response(accepted, 200)["data"]["access_token"]
    end

    test "a missing password is reported without spending the reset OTP", %{conn: conn} do
      user = user_fixture() |> Repo.preload([:contact])

      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      params = %{"user" => %{"phone" => user.phone, "otp" => otp}}
      rejected = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))
      assert json_response(rejected, 500)["error"]["errors"]["password"] == ["can't be blank"]

      params = put_in(params, ["user", "password"], @new_password)
      accepted = post(conn, Routes.api_v1_registration_path(conn, :reset_password, params))
      assert json_response(accepted, 200)["data"]["access_token"]
    end

    test "with a password that fails the password policy", %{conn: conn} do
      user = user_fixture() |> Repo.preload([:contact])

      # reset password of user
      {:ok, otp} = RegistrationController.create_and_send_verification_code(user.contact, 1)

      valid_params = %{
        "user" => %{
          "phone" => user.phone,
          "password" => "1234567",
          "otp" => otp
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :reset_password, valid_params))

      assert json = json_response(conn, 500)
      assert json["error"]["status"] == 500
      assert json["error"]["message"] == "Couldn't update user password"
      assert "should be at least 12 character(s)" in json["error"]["errors"]["password"]
      assert "must contain at least one uppercase letter" in json["error"]["errors"]["password"]
      assert Repo.get!(Users.User, user.id).password_hash == user.password_hash
    end
  end

  describe "rate limit tests" do
    @password "Secret12345!"
    @max_unauth_requests 50

    # config/test.exs raises the unauthenticated limit out of the suite's way, so a test that wants
    # the limiter to actually fire has to ask for a real limit.
    setup do
      previous = Application.get_env(:glific, :rate_limit_api_unauthenticated)

      Application.put_env(:glific, :rate_limit_api_unauthenticated,
        scale_ms: 60_000,
        count: @max_unauth_requests
      )

      on_exit(fn -> Application.put_env(:glific, :rate_limit_api_unauthenticated, previous) end)
      :ok
    end

    test "with invalid request", %{conn: conn} do
      receiver = Fixtures.contact_fixture()

      valid_user_attrs = %{
        "phone" => receiver.phone,
        "name" => receiver.name,
        "password" => @password,
        "password_confirmation" => @password,
        "contact_id" => receiver.id,
        "organization_id" => Fixtures.get_org_id()
      }

      {:ok, user} =
        valid_user_attrs
        |> Users.create_user()

      invalid_params = %{
        "user" => %{
          "phone" => user.phone,
          "password" => @new_password,
          "otp" => "incorrect otp"
        }
      }

      for _i <- 0..@max_unauth_requests,
          do: post(conn, Routes.api_v1_registration_path(conn, :reset_password, invalid_params))

      conn = post(conn, Routes.api_v1_registration_path(conn, :reset_password, invalid_params))

      assert conn.status == 429
      assert conn.resp_body == "Rate limit exceeded"
    end
  end

  # Passes the captcha check and hands every other request to `provider`.
  defp with_captcha(provider) do
    fn
      %{method: :post, url: @captcha_url} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(%{"success" => true, "score" => 0.9, "action" => "reset_password"})
        }

      request ->
        provider.(request)
    end
  end
end
