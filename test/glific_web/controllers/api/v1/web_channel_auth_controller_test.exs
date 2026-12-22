defmodule GlificWeb.API.V1.WebChannelAuthControllerTest do
  @moduledoc false

  # Not async: this file flips the global `web_channel_enabled` FunWithFlags flag and reads/writes
  # `PasswordlessAuth`'s global OTP store, both of which are shared process/ETS state.
  use GlificWeb.ConnCase

  import Ecto.Query
  import Mock

  alias Glific.{
    Contacts,
    Contacts.Contact,
    Contacts.ContactIdentity,
    Fixtures,
    OTP,
    Partners,
    Repo,
    Seeds.SeedsDev,
    Templates.SessionTemplate,
    Users,
    WebChannelFlagHelpers
  }

  alias GlificWeb.WebChannel.Token

  # Seeded deliverable by `SeedsDev.seed_contacts/1`; our stand-in for a reachable contact.
  @reachable_phone "917834811231"

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_contacts()
    Fixtures.set_bsp_partner_tokens()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)
    Fixtures.otp_hsm_fixture()

    # Catch-all so no OTP dispatch makes a real network call, whichever send path it picks.
    Tesla.Mock.mock_global(fn %{method: :post} ->
      %Tesla.Env{
        status: 200,
        body: Jason.encode!(%{"status" => "submitted", "messageId" => Ecto.UUID.generate()})
      }
    end)

    WebChannelFlagHelpers.reset_web_channel_flag(1)

    :ok
  end

  # E.164-parseable and unique, so tests never collide and never fail phone-number parsing.
  @spec unique_phone() :: String.t()
  defp unique_phone do
    suffix =
      System.unique_integer([:positive])
      |> Integer.to_string()
      |> String.pad_leading(9, "0")

    "919" <> suffix
  end

  @spec report_provider_requests() :: any()
  defp report_provider_requests do
    test_pid = self()

    Tesla.Mock.mock_global(fn %{method: :post, body: body} ->
      send(test_pid, {:provider_request, URI.decode_query(body)})
      %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "submitted"})}
    end)
  end

  # The code is sent from a background task, which has to end before a test can look at its effects.
  @spec post_and_await_send(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  defp post_and_await_send(conn, path) do
    running = Task.Supervisor.children(Glific.TaskSupervisor)
    conn = post(conn, path)

    for pid <- Task.Supervisor.children(Glific.TaskSupervisor) -- running do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    conn
  end

  @spec with_web_channel_enabled((-> any())) :: any()
  defp with_web_channel_enabled(fun), do: WebChannelFlagHelpers.with_web_channel_enabled(1, fun)

  describe "renew_token/2" do
    setup %{conn: conn} do
      # A real login, so the token under test is one the system actually issued.
      %{conn: conn, phone: @reachable_phone}
    end

    defp sign_in(conn, phone) do
      code = OTP.generate_code(:web_channel, 1, phone)

      conn
      |> post(
        Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{"phone" => phone, "otp" => code})
      )
      |> json_response(200)
      |> get_in(["data", "token"])
    end

    test "exchanges a valid token for a fresh one", %{conn: conn, phone: phone} do
      with_web_channel_enabled(fn ->
        token = sign_in(conn, phone)

        renew_conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => token})
          )

        assert json = json_response(renew_conn, 200)
        renewed = get_in(json, ["data", "token"])

        assert is_binary(renewed)
        assert {:ok, %{sub: ^phone}} = Token.verify(1, renewed)
        assert {:ok, %Contact{id: contact_id}} = Contacts.fetch_by_identity(:web, phone)

        # Same response shape as verify-otp, so the widget can store it with the same code path.
        assert get_in(json, ["data", "contact_id"]) == contact_id
        assert get_in(json, ["data", "phone"]) == phone
        assert Map.has_key?(json["data"], "name")
      end)
    end

    test "the renewed token belongs to the same session", %{conn: conn, phone: phone} do
      with_web_channel_enabled(fn ->
        token = sign_in(conn, phone)
        {:ok, before} = Token.verify(1, token)

        renewed =
          conn
          |> post(Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => token}))
          |> json_response(200)
          |> get_in(["data", "token"])

        {:ok, after_renewal} = Token.verify(1, renewed)
        assert after_renewal.session_id == before.session_id
        assert after_renewal.session_started_at == before.session_started_at
      end)
    end

    test "rejects a garbage token with 401", %{conn: conn} do
      with_web_channel_enabled(fn ->
        renew_conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => "not-a-token"})
          )

        assert json = json_response(renew_conn, 401)
        assert get_in(json, ["error", "message"]) == "Invalid or expired session"
      end)
    end

    test "rejects an OTP code presented as a token", %{conn: conn, phone: phone} do
      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        renew_conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => code})
          )

        assert json_response(renew_conn, 401)
      end)
    end

    test "a missing or blank token is a 422, not a 401", %{conn: conn} do
      with_web_channel_enabled(fn ->
        for params <- [%{}, %{"token" => ""}] do
          renew_conn =
            post(conn, Routes.api_v1_web_channel_auth_path(conn, :renew_token, params))

          assert json = json_response(renew_conn, 422)
          assert get_in(json, ["error", "message"]) == "Token is required"
        end
      end)
    end

    test "refuses a token signed for another organization", %{conn: conn, phone: phone} do
      other = Fixtures.organization_fixture(%{shortcode: "otherrenew"})
      WebChannelFlagHelpers.activate_web_channel(other.id)
      {:ok, foreign} = Token.generate(other.id, phone)

      with_web_channel_enabled(fn ->
        renew_conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => foreign})
          )

        assert json = json_response(renew_conn, 401)
        assert get_in(json, ["error", "message"]) == "Invalid or expired session"
      end)
    end

    test "refuses a session that is 7 days old, however fresh its token", %{
      conn: conn,
      phone: phone
    } do
      with_web_channel_enabled(fn ->
        {:ok, token} =
          Token.sign(1, %{
            sub: phone,
            session_id: "old-session",
            session_started_at: System.system_time(:second) - 604_800
          })

        renew_conn =
          post(conn, Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => token}))

        assert json_response(renew_conn, 401)
      end)
    end

    test "records each renewal outcome in AppSignal", %{conn: conn, phone: phone} do
      now = System.system_time(:second)

      with_web_channel_enabled(fn ->
        {:ok, expired} =
          Token.sign(1, %{
            sub: phone,
            session_id: "s",
            session_started_at: now - 7_200,
            iat: now - 7_200,
            exp: now - 3_600
          })

        {:ok, session_over} =
          Token.sign(1, %{sub: phone, session_id: "s", session_started_at: now - 604_800})

        with_mock Appsignal, [:passthrough],
          increment_counter: fn _metric, _count, _tags -> :ok end do
          for token <- [sign_in(conn, phone), expired, session_over, "garbage"] do
            post(
              conn,
              Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => token})
            )
          end

          events =
            for {_pid,
                 {Appsignal, :increment_counter,
                  ["web_channel_token_count", 1, %{event: event, organization_id: "1"}]}, _result} <-
                  call_history(Appsignal),
                do: event

          assert events == [
                   "renewed",
                   "renew_refused_token_expired",
                   "renew_refused_session_expired",
                   "renew_refused_invalid"
                 ]
        end
      end)
    end

    test "refuses to renew an NGO-signed token", %{conn: conn, phone: phone} do
      with_web_channel_enabled(fn ->
        {:ok, token} = Token.sign(1, %{sub: phone})

        renew_conn =
          post(conn, Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => token}))

        assert json_response(renew_conn, 401)
      end)
    end

    test "refuses a token for a contact with no web identity", %{conn: conn} do
      with_web_channel_enabled(fn ->
        {:ok, token} = Token.generate(1, "never_signed_in")

        renew_conn =
          post(conn, Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => token}))

        assert json_response(renew_conn, 401)
      end)
    end

    test "returns 404 when the web channel is off", %{conn: conn} do
      renew_conn =
        post(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :renew_token, %{"token" => "anything"})
        )

      assert json = json_response(renew_conn, 404)

      assert get_in(json, ["error", "message"]) ==
               "Web channel is not enabled for this organization"
    end
  end

  describe "feature flag" do
    test "request-otp returns 404 when web_channel_enabled is off (the ConnCase default)", %{
      conn: conn
    } do
      conn =
        post_and_await_send(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => @reachable_phone})
        )

      assert json = json_response(conn, 404)

      assert get_in(json, ["error", "message"]) ==
               "Web channel is not enabled for this organization"
    end

    test "verify-otp returns 404 when web_channel_enabled is off (the ConnCase default)", %{
      conn: conn
    } do
      conn =
        post(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
            "phone" => @reachable_phone,
            "otp" => "123456"
          })
        )

      assert json = json_response(conn, 404)

      assert get_in(json, ["error", "message"]) ==
               "Web channel is not enabled for this organization"
    end

    test "takes effect without refilling the organization cache", %{conn: conn} do
      # Not using with_web_channel_enabled/1: it refills the cache, the step being asserted as
      # unnecessary. The organization's own half of the switch is on and cached already; this
      # test is about the flag alone.
      Glific.WebChannelFlagHelpers.activate_web_channel(1)
      Partners.organization(1) |> Partners.fill_cache()
      assert Partners.organization(1).web_channel_enabled == false

      FunWithFlags.enable(:web_channel_enabled, for_actor: %{organization_id: 1})

      try do
        # The stale snapshot is still sitting in the cache, and that is the point.
        assert Partners.organization(1).web_channel_enabled == false

        conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json = json_response(conn, 200)

        assert get_in(json, ["data", "message"]) ==
                 "If this number is registered on WhatsApp, you will receive a one-time code"
      after
        FunWithFlags.disable(:web_channel_enabled, for_actor: %{organization_id: 1})
        Partners.organization(1) |> Partners.fill_cache()
      end
    end

    test "both endpoints behave normally once web_channel_enabled is turned on", %{conn: conn} do
      with_web_channel_enabled(fn ->
        request_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json_response(request_conn, 200)

        verify_conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => @reachable_phone,
              "otp" => "wrong_otp"
            })
          )

        # 401, not 404 — the flag no longer gates this request once it is on.
        assert json_response(verify_conn, 401)
      end)
    end
  end

  describe "request_otp/2" do
    test "a valid phone for a reachable contact returns the neutral message and sends a code without storing it",
         %{conn: conn} do
      report_provider_requests()

      with_web_channel_enabled(fn ->
        conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json = json_response(conn, 200)
        assert get_in(json, ["data", "phone"]) == @reachable_phone

        assert get_in(json, ["data", "message"]) ==
                 "If this number is registered on WhatsApp, you will receive a one-time code"

        assert_received {:provider_request, %{"destination" => @reachable_phone}}

        contact = Repo.get_by!(Contact, phone: @reachable_phone)

        refute Repo.exists?(
                 from(m in Glific.Messages.Message, where: m.receiver_id == ^contact.id)
               )
      end)
    end

    test "a phone that has never been seen returns a byte-identical response", %{conn: conn} do
      with_web_channel_enabled(fn ->
        known_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        known_json = json_response(known_conn, 200)

        never_seen_phone = unique_phone()

        unknown_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => never_seen_phone
            })
          )

        unknown_json = json_response(unknown_conn, 200)

        # Identical apart from the echoed phone — this is the enumeration-protection criterion:
        # an attacker cannot tell a known contact from a number that has never been seen.
        assert Map.delete(known_json["data"], "phone") ==
                 Map.delete(unknown_json["data"], "phone")

        assert unknown_json["data"]["phone"] == never_seen_phone
      end)
    end

    test "an undeliverable contact still returns the identical neutral response", %{conn: conn} do
      with_web_channel_enabled(fn ->
        reachable_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        reachable_json = json_response(reachable_conn, 200)

        # :blocked, not :invalid — an :invalid contact is still sent a code, so it would
        # silently exercise the success path.
        undeliverable = Fixtures.contact_fixture(%{status: :blocked, phone: unique_phone()})

        report_provider_requests()

        undeliverable_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => undeliverable.phone
            })
          )

        undeliverable_json = json_response(undeliverable_conn, 200)

        assert Map.delete(reachable_json["data"], "phone") ==
                 Map.delete(undeliverable_json["data"], "phone")

        assert undeliverable_json["data"]["phone"] == undeliverable.phone

        # Proves the response above really is the failure branch and not the success path
        # wearing its clothes.
        refute_received {:provider_request, _request}
      end)
    end

    test "an organization with no verify_otp HSM template still returns the neutral response", %{
      conn: conn
    } do
      with_web_channel_enabled(fn ->
        # Outside the 24h window, so the HSM-template branch is taken rather than the session
        # one.
        hsm_only =
          Fixtures.contact_fixture(%{
            phone: unique_phone(),
            bsp_status: :hsm,
            optin_time: DateTime.utc_now() |> DateTime.truncate(:second),
            optin_status: true,
            last_message_at: Glific.go_back_time(48)
          })

        # Remove the template that branch hard-matches on. This is the shape of a real pilot-org
        # misconfiguration: the flag gets switched on before the `verify_otp` HSM is approved.
        {:ok, _} =
          SessionTemplate
          |> Repo.get_by!(shortcode: "verify_otp", organization_id: 1)
          |> Repo.delete()

        report_provider_requests()

        conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => hsm_only.phone})
          )

        # The template lookup raises; without the rescue this 500s and becomes an enumeration
        # oracle.
        assert json = json_response(conn, 200)

        assert get_in(json, ["data", "message"]) ==
                 "If this number is registered on WhatsApp, you will receive a one-time code"

        refute_received {:provider_request, _request}
      end)
    end

    test "missing phone returns 422", %{conn: conn} do
      with_web_channel_enabled(fn ->
        conn =
          post_and_await_send(conn, Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{}))

        assert json = json_response(conn, 422)
        assert get_in(json, ["error", "message"]) == "Phone number is required"
      end)
    end

    test "blank phone returns 422", %{conn: conn} do
      with_web_channel_enabled(fn ->
        conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => ""})
          )

        assert json = json_response(conn, 422)
        assert get_in(json, ["error", "message"]) == "Phone number is required"
      end)
    end

    test "an invalid E.164 phone returns 422 without consulting the rate limiter", %{conn: conn} do
      with_web_channel_enabled(fn ->
        rate_limit_key = "web_channel_send_otp:#{@reachable_phone}"
        original_config = Application.get_env(:glific, :rate_limit_web_channel_otp_phone)

        Application.put_env(:glific, :rate_limit_web_channel_otp_phone,
          scale_ms: 30_000,
          count: 1
        )

        ExRated.delete_bucket(rate_limit_key)

        on_exit(fn ->
          Application.put_env(:glific, :rate_limit_web_channel_otp_phone, original_config)
          ExRated.delete_bucket(rate_limit_key)
        end)

        not_a_phone_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => "notaphone"})
          )

        assert not_a_phone_json = json_response(not_a_phone_conn, 422)
        assert get_in(not_a_phone_json, ["error", "message"])

        too_short_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => "12345"})
          )

        assert too_short_json = json_response(too_short_conn, 422)
        assert get_in(too_short_json, ["error", "message"])

        # A valid request still succeeds, so validation runs before the rate limiter.
        valid_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json_response(valid_conn, 200)
      end)
    end

    test "is rate limited to one request per phone within the window", %{conn: conn} do
      with_web_channel_enabled(fn ->
        rate_limit_key = "web_channel_send_otp:#{@reachable_phone}"
        original_config = Application.get_env(:glific, :rate_limit_web_channel_otp_phone)

        Application.put_env(:glific, :rate_limit_web_channel_otp_phone,
          scale_ms: 30_000,
          count: 1
        )

        ExRated.delete_bucket(rate_limit_key)

        on_exit(fn ->
          Application.put_env(:glific, :rate_limit_web_channel_otp_phone, original_config)
          ExRated.delete_bucket(rate_limit_key)
        end)

        first =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json_response(first, 200)

        second =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json = json_response(second, 429)

        assert get_in(json, ["error", "message"]) ==
                 "An OTP was just sent. Please try again in 30 seconds."
      end)
    end

    # Why the key is not the IP alone: behind carrier-grade NAT one login would lock out
    # everyone sharing the address.
    test "two different phones behind one IP do not share a budget", %{conn: conn} do
      with_web_channel_enabled(fn ->
        other_phone = "917834811232"
        keys = ["web_channel_send_otp:#{@reachable_phone}", "web_channel_send_otp:#{other_phone}"]
        original_config = Application.get_env(:glific, :rate_limit_web_channel_otp_phone)

        Application.put_env(:glific, :rate_limit_web_channel_otp_phone,
          scale_ms: 30_000,
          count: 1
        )

        Enum.each(keys, &ExRated.delete_bucket/1)

        on_exit(fn ->
          Application.put_env(:glific, :rate_limit_web_channel_otp_phone, original_config)
          Enum.each(keys, &ExRated.delete_bucket/1)
        end)

        first =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json_response(first, 200)

        second =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => other_phone})
          )

        assert json_response(second, 200)
      end)
    end

    # And the reason the phone is not the key alone: without this bucket, walking a list of
    # numbers from one host costs nothing and spends the organization's HSM budget.
    test "one IP cannot walk an unlimited number of phones", %{conn: conn} do
      with_web_channel_enabled(fn ->
        ip_key = "web_channel_send_otp_ip:#{GlificWeb.Tenants.remote_ip(conn)}"
        phones = ["917834811233", "917834811234", "917834811235"]
        original_config = Application.get_env(:glific, :rate_limit_web_channel_otp_ip)
        Application.put_env(:glific, :rate_limit_web_channel_otp_ip, scale_ms: 60_000, count: 2)
        ExRated.delete_bucket(ip_key)
        Enum.each(phones, &ExRated.delete_bucket("web_channel_send_otp:#{&1}"))

        on_exit(fn ->
          Application.put_env(:glific, :rate_limit_web_channel_otp_ip, original_config)
          ExRated.delete_bucket(ip_key)
          Enum.each(phones, &ExRated.delete_bucket("web_channel_send_otp:#{&1}"))
        end)

        responses =
          Enum.map(phones, fn phone ->
            conn
            |> post_and_await_send(
              Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => phone})
            )
          end)

        assert Enum.map(responses, & &1.status) == [200, 200, 429]

        assert get_in(json_response(List.last(responses), 429), ["error", "message"]) ==
                 "Too many sign-in attempts from your network. Please wait a few minutes and try again."
      end)
    end

    test "the web channel rate-limit budget is independent of the staff registration budget", %{
      conn: conn
    } do
      with_web_channel_enabled(fn ->
        web_channel_key = "web_channel_send_otp:#{@reachable_phone}"
        staff_key = "send_otp:#{GlificWeb.Tenants.remote_ip(conn)}"

        original_web_channel_config =
          Application.get_env(:glific, :rate_limit_web_channel_otp_phone)

        original_staff_config = Application.get_env(:glific, :rate_limit_api_otp)

        Application.put_env(:glific, :rate_limit_web_channel_otp_phone,
          scale_ms: 30_000,
          count: 1
        )

        Application.put_env(:glific, :rate_limit_api_otp, scale_ms: 30_000, count: 1)
        ExRated.delete_bucket(web_channel_key)
        ExRated.delete_bucket(staff_key)

        on_exit(fn ->
          Application.put_env(
            :glific,
            :rate_limit_web_channel_otp_phone,
            original_web_channel_config
          )

          Application.put_env(:glific, :rate_limit_api_otp, original_staff_config)
          ExRated.delete_bucket(web_channel_key)
          ExRated.delete_bucket(staff_key)
        end)

        Tesla.Mock.mock(fn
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
                  "{\"status\":\"success\",\"walletResponse\":{\"currency\":\"USD\",\"currentBalance\":1.787,\"overDraftLimit\":-20.0}}"
              }
            else
              env
            end
        end)

        # Exhaust the staff `send_otp:` budget first ...
        staff_params = %{
          "user" => %{
            "phone" => unique_phone(),
            "registration" => "true",
            "token" => "some_token"
          }
        }

        staff_first = post(conn, Routes.api_v1_registration_path(conn, :send_otp, staff_params))
        assert json_response(staff_first, 200)

        staff_second = post(conn, Routes.api_v1_registration_path(conn, :send_otp, staff_params))
        assert json_response(staff_second, 429)

        # ... a web-channel request from the same IP is unaffected: it does not share the budget.
        web_channel_conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json_response(web_channel_conn, 200)

        # And the converse: exhaust the web-channel budget ...
        web_channel_second =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => @reachable_phone
            })
          )

        assert json_response(web_channel_second, 429)

        # Reset the staff bucket first, or it 429s for its own reason and the assertion proves
        # nothing.
        ExRated.delete_bucket(staff_key)

        staff_params_2 = %{
          "user" => %{
            "phone" => unique_phone(),
            "registration" => "true",
            "token" => "some_token"
          }
        }

        staff_third =
          post(conn, Routes.api_v1_registration_path(conn, :send_otp, staff_params_2))

        assert json_response(staff_third, 200)
      end)
    end

    test "normalizes a loosely formatted phone number in the response body", %{conn: conn} do
      with_web_channel_enabled(fn ->
        conn =
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
              "phone" => "+91 98201 98765"
            })
          )

        assert json = json_response(conn, 200)
        assert get_in(json, ["data", "phone"]) == "919820198765"
      end)
    end
  end

  describe "a web login never touches the WhatsApp opt-in fields (#5713)" do
    defp sign_in_new_contact(conn, phone) do
      code = OTP.generate_code(:web_channel, 1, phone)

      post(
        conn,
        Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{"phone" => phone, "otp" => code})
      )
    end

    test "a first web login leaves every WhatsApp opt-in field at its default", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        assert %{status: 200} = sign_in_new_contact(conn, phone)

        contact = Repo.get_by!(Contact, phone: phone)

        assert is_nil(contact.optin_time)
        assert contact.optin_status == false
        assert is_nil(contact.optin_method)
        assert is_nil(contact.optin_message_id)
        assert is_nil(contact.optout_time)
      end)
    end

    test "an existing WhatsApp opt-in survives a web login byte for byte", %{conn: conn} do
      with_web_channel_enabled(fn ->
        before = Repo.get_by!(Contact, phone: @reachable_phone)

        assert %{status: 200} = sign_in_new_contact(conn, @reachable_phone)

        unchanged = Repo.get_by!(Contact, phone: @reachable_phone)

        assert unchanged.optin_time == before.optin_time
        assert unchanged.optin_status == before.optin_status
        assert unchanged.optin_method == before.optin_method
        assert unchanged.status == before.status
      end)
    end

    test "a contact opted out of WhatsApp is not silently opted back in", %{conn: conn} do
      phone = unique_phone()

      opted_out =
        Fixtures.contact_fixture(%{
          phone: phone,
          status: :invalid,
          optin_time: nil,
          optin_status: false,
          optout_time: DateTime.utc_now() |> DateTime.truncate(:second),
          optout_method: "user"
        })

      with_web_channel_enabled(fn ->
        assert %{status: 200} = sign_in_new_contact(conn, phone)

        after_login = Repo.get_by!(Contact, phone: phone)

        assert after_login.optin_status == false
        assert is_nil(after_login.optin_time)
        assert after_login.optout_time == opted_out.optout_time
        assert after_login.status == :invalid
      end)
    end
  end

  describe "the OTP the login mints" do
    test "mints a code that verify-otp accepts", %{conn: conn} do
      with_web_channel_enabled(fn ->
        post_and_await_send(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => @reachable_phone})
        )

        %{code: code} =
          Agent.get(
            PasswordlessAuth.Store,
            &Map.fetch!(&1, "web_channel:1:#{@reachable_phone}")
          )

        assert %{status: 200} =
                 post(
                   conn,
                   Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
                     "phone" => @reachable_phone,
                     "otp" => code
                   })
                 )
      end)
    end
  end

  defp verify_otp_login(conn, phone) do
    code = OTP.generate_code(:web_channel, 1, phone)

    conn
    |> post(
      Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{"phone" => phone, "otp" => code})
    )
    |> json_response(200)
    |> get_in(["data", "contact_id"])
  end

  describe "login history on the contact profile (#5877)" do
    test "requesting a code records it on the web channel", %{conn: conn} do
      with_web_channel_enabled(fn ->
        post_and_await_send(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => @reachable_phone})
        )

        assert login_history(@reachable_phone) == [
                 {"web_login_code_requested", "Web login code requested", :web}
               ]
      end)
    end

    test "a request is recorded even when the code cannot be delivered", %{conn: conn} do
      with_web_channel_enabled(fn ->
        undeliverable = Fixtures.contact_fixture(%{status: :blocked, phone: unique_phone()})

        post_and_await_send(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{
            "phone" => undeliverable.phone
          })
        )

        assert [{"web_login_code_requested", _label, :web}] = login_history(undeliverable.phone)
      end)
    end

    test "a correct code records a verified login", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        post(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
            "phone" => phone,
            "otp" => code
          })
        )

        assert login_history(phone) == [
                 {"web_login_code_verified", "Logged into web", :web}
               ]
      end)
    end

    test "a wrong code for a known contact records the failure", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{phone: unique_phone()})

      with_web_channel_enabled(fn ->
        OTP.generate_code(:web_channel, 1, contact.phone)

        conn
        |> post(
          Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
            "phone" => contact.phone,
            "otp" => "000000"
          })
        )
        |> json_response(401)

        assert login_history(contact.phone) == [
                 {"web_login_code_failed", "Web login code incorrect", :web}
               ]
      end)
    end

    test "a request refused by the phone rate limit records nothing", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{status: :blocked, phone: unique_phone()})
      rate_limit_key = "web_channel_send_otp:#{contact.phone}"
      original_config = Application.get_env(:glific, :rate_limit_web_channel_otp_phone)

      Application.put_env(:glific, :rate_limit_web_channel_otp_phone, scale_ms: 30_000, count: 1)
      ExRated.delete_bucket(rate_limit_key)

      on_exit(fn ->
        Application.put_env(:glific, :rate_limit_web_channel_otp_phone, original_config)
        ExRated.delete_bucket(rate_limit_key)
      end)

      with_web_channel_enabled(fn ->
        request = fn ->
          post_and_await_send(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => contact.phone})
          )
        end

        assert json_response(request.(), 200)
        assert json_response(request.(), 429)

        assert [{"web_login_code_requested", _label, :web}] = login_history(contact.phone)
      end)
    end

    test "wrong codes past the attempt limit record nothing more", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{phone: unique_phone()})

      with_web_channel_enabled(fn ->
        OTP.generate_code(:web_channel, 1, contact.phone)

        for _attempt <- 1..8 do
          conn
          |> post(
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => contact.phone,
              "otp" => "000000"
            })
          )
          |> json_response(401)
        end

        attempts = Application.fetch_env!(:passwordless_auth, :num_attempts_before_timeout)
        assert length(login_history(contact.phone)) == attempts
      end)
    end

    test "a verify with no code issued records nothing", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{phone: unique_phone()})

      with_web_channel_enabled(fn ->
        conn
        |> post(
          Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
            "phone" => contact.phone,
            "otp" => "000000"
          })
        )
        |> json_response(401)

        assert login_history(contact.phone) == []
      end)
    end

    test "a wrong code for an unknown phone creates no contact", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        conn
        |> post(
          Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
            "phone" => phone,
            "otp" => "000000"
          })
        )
        |> json_response(401)

        refute Repo.exists?(from(c in Contact, where: c.phone == ^phone),
                 skip_organization_id: true
               )
      end)
    end

    test "a login still succeeds when its history write returns an error", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        with_mock(Contacts, [:passthrough],
          capture_history: fn _contact, _event_type, _attrs ->
            {:error, "history write failed"}
          end
        ) do
          response =
            conn
            |> post(
              Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
                "phone" => phone,
                "otp" => code
              })
            )
            |> json_response(200)

          assert response["data"]["token"]
        end

        assert login_history(phone) == []
      end)
    end

    test "a login still succeeds when its history write raises", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        with_mock(Contacts, [:passthrough],
          capture_history: fn _contact, _event_type, _attrs -> raise "history write failed" end
        ) do
          response =
            conn
            |> post(
              Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
                "phone" => phone,
                "otp" => code
              })
            )
            |> json_response(200)

          assert response["data"]["token"]
        end

        assert login_history(phone) == []
      end)
    end

    test "a wrong code still returns 401 when looking up its contact raises", %{conn: conn} do
      contact = Fixtures.contact_fixture(%{phone: unique_phone()})

      with_web_channel_enabled(fn ->
        OTP.generate_code(:web_channel, 1, contact.phone)

        with_mock(Contacts, [:passthrough],
          fetch_by_identity: fn _channel, _identifier -> raise "lookup failed" end
        ) do
          conn
          |> post(
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => contact.phone,
              "otp" => "000000"
            })
          )
          |> json_response(401)
        end

        assert login_history(contact.phone) == []
      end)
    end
  end

  defp login_history(phone) do
    Glific.Contacts.ContactHistory
    |> join(:inner, [h], c in Contact, on: c.id == h.contact_id)
    |> where([_h, c], c.phone == ^phone)
    |> where([h], like(h.event_type, "web_login_code_%"))
    |> order_by([h], h.id)
    |> select([h], {h.event_type, h.event_label, h.channel})
    |> Repo.all(skip_organization_id: true)
  end

  describe "verify_otp/2" do
    test "fails closed when the organization has no secret to sign with", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        WebChannelFlagHelpers.remove_web_channel_secret(1)
        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert json = json_response(conn, 500)
        refute get_in(json, ["data", "token"])
      end)
    end

    test "a correct code returns a valid contact-scoped token and resolves the contact", %{
      conn: conn,
      organization_id: organization_id
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert json = json_response(conn, 200)
        assert token = get_in(json, ["data", "token"])
        assert contact_id = get_in(json, ["data", "contact_id"])
        assert get_in(json, ["data", "phone"]) == phone

        assert {:ok, %{sub: ^phone, session_id: session_id, session_started_at: started_at}} =
                 Token.verify(organization_id, token)

        assert is_binary(session_id)
        assert_in_delta started_at, System.system_time(:second), 5
        assert {:ok, %Contact{id: ^contact_id}} = Contacts.fetch_by_identity(:web, phone)

        assert {:ok, %Contact{phone: ^phone, organization_id: ^organization_id}} =
                 Repo.fetch_by(Contact, %{id: contact_id, organization_id: organization_id})
      end)
    end

    test "with optin records opt-in on the web identity only", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(conn, Routes.api_v1_web_channel_auth_path(conn, :verify_otp), %{
            "phone" => phone,
            "otp" => code,
            "optin" => true
          })

        contact_id = conn |> json_response(200) |> get_in(["data", "contact_id"])

        assert %{optin_status: true, optin_method: "OTP"} =
                 Repo.get_by!(ContactIdentity, contact_id: contact_id, channel: :web)

        assert %Contact{optin_time: nil, optin_status: false} = Repo.get!(Contact, contact_id)
      end)
    end

    test "a non-boolean optin is rejected", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(conn, Routes.api_v1_web_channel_auth_path(conn, :verify_otp), %{
            "phone" => phone,
            "otp" => code,
            "optin" => "yes"
          })

        assert %{"error" => %{"message" => "optin must be true or false"}} =
                 json_response(conn, 422)
      end)
    end

    test "without optin records no consent", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        contact_id = verify_otp_login(conn, phone)

        assert %{optin_status: false, optin_time: nil} =
                 Repo.get_by!(ContactIdentity, contact_id: contact_id, channel: :web)
      end)
    end

    test "records the contact's WhatsApp identity", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        contact_id = verify_otp_login(conn, phone)

        assert [%{contact_id: ^contact_id}] =
                 ContactIdentity
                 |> where([i], i.channel == :whatsapp and i.identifier == ^phone)
                 |> Repo.all()
      end)
    end

    test "records the contact's web identity once, however often it signs in", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        contact_id = verify_otp_login(conn, phone)
        ^contact_id = verify_otp_login(conn, phone)

        assert [%{contact_id: ^contact_id}] =
                 ContactIdentity
                 |> where([i], i.channel == :web and i.identifier == ^phone)
                 |> Repo.all()
      end)
    end

    test "a username equal to an OTP user's phone resolves to that user", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        phone_contact_id = verify_otp_login(conn, phone)

        assert {:ok, %{id: ^phone_contact_id}} = Contacts.maybe_create_contact(%{}, :web, phone)
      end)
    end

    test "a username already holding the phone's web identity refuses the phone login", %{
      conn: conn
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        {:ok, username_contact} = Contacts.maybe_create_contact(%{}, :web, phone)
        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert json = json_response(conn, 500)
        refute get_in(json, ["data", "token"])
        assert {:ok, %{id: id}} = Contacts.fetch_by_identity(:web, phone)
        assert id == username_contact.id
      end)
    end

    test "a wrong code returns 401 Invalid OTP", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => "000000"
            })
          )

        assert json = json_response(conn, 401)
        assert get_in(json, ["error", "message"]) == "Invalid OTP"
      end)
    end

    test "cross-scope, direction 1: an :auth-scoped code is rejected by verify-otp", %{
      conn: conn
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        # A code minted for the staff/registration `:auth` scope must never authenticate a
        # web-channel contact.
        auth_code = OTP.generate_code(:auth, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => auth_code
            })
          )

        assert json = json_response(conn, 401)
        assert get_in(json, ["error", "message"]) == "Invalid OTP"
      end)
    end

    test "cross-scope, direction 2: a :web_channel-scoped code is rejected by the staff password reset endpoint",
         %{conn: conn} do
      # No flag needed: this direction never touches the web_channel controller.
      user = Fixtures.user_fixture()
      web_channel_code = OTP.generate_code(:web_channel, 1, user.phone)

      reset_params = %{
        "user" => %{
          "phone" => user.phone,
          "password" => "BrandNew1234!",
          "otp" => web_channel_code
        }
      }

      conn = post(conn, Routes.api_v1_registration_path(conn, :reset_password, reset_params))

      assert json = json_response(conn, 500)
      assert json["error"]["status"] == 500
      assert json["error"]["message"] == "Couldn't update user password"
      assert Repo.get!(Users.User, user.id).password_hash == user.password_hash
    end

    test "replay: a code that verified once is rejected on a second attempt", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        first =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert json_response(first, 200)

        second =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert json = json_response(second, 401)
        assert get_in(json, ["error", "message"]) == "Invalid OTP"
      end)
    end

    test "attempt lockout: a sixth wrong guess still returns the generic 401 Invalid OTP", %{
      conn: conn
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        OTP.generate_code(:web_channel, 1, phone)

        responses =
          for _ <- 1..6 do
            post(
              conn,
              Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
                "phone" => phone,
                "otp" => "000000"
              })
            )
          end

        last_response = List.last(responses)

        # `:attempt_blocked` (the 6th guess) must not leak a status or message different from
        # `:incorrect_code` (guesses 1-5) — both collapse to the same 401 Invalid OTP.
        assert json = json_response(last_response, 401)
        assert get_in(json, ["error", "message"]) == "Invalid OTP"
      end)
    end

    # Real expiry is not covered: the code store is global and not injectable, so it would need
    # a 300-second sleep. `verify_otp_for/4` collapses every error reason to one response, and
    # the tests above exercise that clause for the other three.

    test "missing otp returns 422", %{conn: conn} do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{"phone" => phone})
          )

        assert json = json_response(conn, 422)
        assert get_in(json, ["error", "message"]) == "Phone number and OTP are required"
      end)
    end

    test "an invalid E.164 phone returns 422", %{conn: conn} do
      with_web_channel_enabled(fn ->
        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => "notaphone",
              "otp" => "123456"
            })
          )

        assert json = json_response(conn, 422)
        assert get_in(json, ["error", "message"])
      end)
    end

    test "an existing WhatsApp contact resolves to that contact, not a new one", %{conn: conn} do
      with_web_channel_enabled(fn ->
        existing_contact = Repo.get_by!(Contact, phone: @reachable_phone)
        code = OTP.generate_code(:web_channel, 1, @reachable_phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => @reachable_phone,
              "otp" => code
            })
          )

        assert json = json_response(conn, 200)
        assert get_in(json, ["data", "contact_id"]) == existing_contact.id
      end)
    end

    test "prefers the flow-captured contact.fields.name over contact.name", %{
      conn: conn,
      organization_id: organization_id
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        {:ok, _contact} =
          Contacts.create_contact(%{
            phone: phone,
            name: "WhatsApp Pushname",
            fields: %{
              "name" => %{"value" => "Priya", "label" => "Name", "type" => "string"}
            },
            organization_id: organization_id
          })

        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert get_in(json_response(conn, 200), ["data", "name"]) == "Priya"
      end)
    end

    test "falls back to contact.name when contact.fields.name is absent", %{
      conn: conn,
      organization_id: organization_id
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        {:ok, _contact} =
          Contacts.create_contact(%{
            phone: phone,
            name: "Ravi",
            organization_id: organization_id
          })

        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert get_in(json_response(conn, 200), ["data", "name"]) == "Ravi"
      end)
    end

    test "returns a nil name when neither contact.fields.name nor contact.name is set", %{
      conn: conn
    } do
      phone = unique_phone()

      with_web_channel_enabled(fn ->
        code = OTP.generate_code(:web_channel, 1, phone)

        conn =
          post(
            conn,
            Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{
              "phone" => phone,
              "otp" => code
            })
          )

        assert get_in(json_response(conn, 200), ["data", "name"]) == nil
      end)
    end
  end

  describe "sign-in funnel counters (#5721)" do
    # The `web_channel_event_count` events recorded while `fun` runs, in order.
    defp counted(fun) do
      with_mock Appsignal, [:passthrough],
        increment_counter: fn _metric, _count, _tags -> :ok end do
        fun.()

        for {_pid,
             {Appsignal, :increment_counter,
              ["web_channel_event_count", 1, %{event: event, organization_id: "1"}]}, _result} <-
              call_history(Appsignal),
            do: event
      end
    end

    # The AppSignal counters the web provider records while `fun` runs, as {metric, tags}.
    defp provider_counted(fun) do
      with_mock Appsignal, [:passthrough],
        increment_counter: fn _metric, _count, _tags -> :ok end do
        fun.()

        for {_pid, {Appsignal, :increment_counter, [metric, 1, %{provider: "web"} = tags]},
             _result} <-
              call_history(Appsignal),
            do: {metric, Map.drop(tags, [:provider, :organization_id])}
      end
    end

    defp request_otp(conn, phone),
      do:
        post_and_await_send(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => phone})
        )

    defp verify_otp(conn, phone, otp),
      do:
        post(
          conn,
          Routes.api_v1_web_channel_auth_path(conn, :verify_otp, %{"phone" => phone, "otp" => otp})
        )

    test "the response does not wait for the provider", %{conn: conn} do
      test_pid = self()

      Tesla.Mock.mock_global(fn %{method: :post} ->
        send(test_pid, {:sending, self()})

        receive do
          :continue -> :ok
        after
          1_000 -> :ok
        end

        %Tesla.Env{status: 200, body: Jason.encode!(%{"status" => "submitted"})}
      end)

      with_web_channel_enabled(fn ->
        path =
          Routes.api_v1_web_channel_auth_path(conn, :request_otp, %{"phone" => @reachable_phone})

        assert conn |> post(path) |> json_response(200)

        assert_receive {:sending, sender}
        ref = Process.monitor(sender)
        send(sender, :continue)

        refute sender == test_pid
        assert_receive {:DOWN, ^ref, :process, ^sender, :normal}
      end)
    end

    test "a delivered code is requested and sent", %{conn: conn} do
      events =
        counted(fn -> with_web_channel_enabled(fn -> request_otp(conn, @reachable_phone) end) end)

      assert events == ["otp_requested", "otp_sent"]
    end

    test "a code that cannot be delivered is refused as undeliverable", %{conn: conn} do
      blocked = Fixtures.contact_fixture(%{status: :blocked, phone: unique_phone()})

      events =
        counted(fn -> with_web_channel_enabled(fn -> request_otp(conn, blocked.phone) end) end)

      assert events == ["otp_requested", "otp_refused_undeliverable"]
    end

    test "an invalid phone is refused as invalid", %{conn: conn} do
      events = counted(fn -> with_web_channel_enabled(fn -> request_otp(conn, "12") end) end)

      assert events == ["otp_requested", "otp_refused_invalid_phone"]
    end

    test "a request over the phone limit is refused as rate limited", %{conn: conn} do
      phone = unique_phone()
      rate_limit_key = "web_channel_send_otp:#{phone}"
      original_config = Application.get_env(:glific, :rate_limit_web_channel_otp_phone)
      Application.put_env(:glific, :rate_limit_web_channel_otp_phone, scale_ms: 30_000, count: 1)
      ExRated.delete_bucket(rate_limit_key)

      on_exit(fn ->
        Application.put_env(:glific, :rate_limit_web_channel_otp_phone, original_config)
        ExRated.delete_bucket(rate_limit_key)
      end)

      events =
        counted(fn ->
          with_web_channel_enabled(fn ->
            request_otp(conn, phone)
            request_otp(conn, phone)
          end)
        end)

      assert [
               "otp_requested",
               _first_outcome,
               "otp_requested",
               "otp_refused_rate_limited"
             ] =
               events
    end

    test "a correct code is verified", %{conn: conn} do
      phone = unique_phone()

      events =
        counted(fn ->
          with_web_channel_enabled(fn ->
            code = OTP.generate_code(:web_channel, 1, phone)
            conn |> verify_otp(phone, code) |> json_response(200)
          end)
        end)

      assert events == ["otp_verified"]
    end

    test "a wrong code fails verification", %{conn: conn} do
      phone = unique_phone()

      events =
        counted(fn ->
          with_web_channel_enabled(fn ->
            OTP.generate_code(:web_channel, 1, phone)
            conn |> verify_otp(phone, "000000") |> json_response(401)
          end)
        end)

      assert events == ["otp_verification_failed"]
    end

    test "a verified code that cannot be turned into a sign in fails the sign in", %{conn: conn} do
      phone = unique_phone()

      events =
        counted(fn ->
          with_mock Token, [:passthrough],
            generate: fn _organization_id, _sub -> {:error, :no_secret} end do
            with_web_channel_enabled(fn ->
              code = OTP.generate_code(:web_channel, 1, phone)
              conn |> verify_otp(phone, code) |> json_response(500)
            end)
          end
        end)

      assert events == ["sign_in_failed"]
    end

    test "every request ends as exactly one sent or refused", %{conn: conn} do
      blocked = Fixtures.contact_fixture(%{status: :blocked, phone: unique_phone()})

      events =
        counted(fn ->
          with_web_channel_enabled(fn ->
            for phone <- [@reachable_phone, blocked.phone, "12", unique_phone()],
                do: request_otp(conn, phone)
          end)
        end)

      outcomes =
        Enum.count(
          events,
          &(&1 == "otp_sent" or String.starts_with?(&1, "otp_refused_"))
        )

      assert Enum.count(events, &(&1 == "otp_requested")) == 4
      assert outcomes == 4
    end

    test "nothing is counted while the web channel is off", %{conn: conn} do
      assert counted(fn -> request_otp(conn, @reachable_phone) end) == []
    end

    test "a delivered code is a successful otp_send in AppSignal", %{conn: conn} do
      counters =
        provider_counted(fn ->
          with_web_channel_enabled(fn -> request_otp(conn, @reachable_phone) end)
        end)

      assert counters == [{"provider_action_count", %{action: "otp_send", status: "success"}}]
    end

    test "a contact we may not message is not an otp_send failure", %{conn: conn} do
      blocked = Fixtures.contact_fixture(%{status: :blocked, phone: unique_phone()})

      counters =
        provider_counted(fn ->
          with_web_channel_enabled(fn -> request_otp(conn, blocked.phone) end)
        end)

      assert counters == []
    end

    test "a send error is an otp_send failure", %{conn: conn} do
      counters =
        provider_counted(fn ->
          with_mock Glific.Messages, [:passthrough],
            send_verification_code: fn _contact, _code, _exemption ->
              {:error, "send failed"}
            end do
            with_web_channel_enabled(fn -> request_otp(conn, unique_phone()) end)
          end
        end)

      assert counters == [{"provider_action_count", %{action: "otp_send", status: "failure"}}]
    end

    test "a sign in is a success, and a verified code without a session a failure", %{
      conn: conn
    } do
      phone = unique_phone()

      signed_in =
        provider_counted(fn ->
          with_web_channel_enabled(fn ->
            code = OTP.generate_code(:web_channel, 1, phone)
            conn |> verify_otp(phone, code) |> json_response(200)
          end)
        end)

      failed =
        provider_counted(fn ->
          with_mock Token, [:passthrough],
            generate: fn _organization_id, _sub -> {:error, :no_secret} end do
            with_web_channel_enabled(fn ->
              code = OTP.generate_code(:web_channel, 1, phone)
              conn |> verify_otp(phone, code) |> json_response(500)
            end)
          end
        end)

      assert signed_in == [{"provider_action_count", %{action: "sign_in", status: "success"}}]
      assert failed == [{"provider_action_count", %{action: "sign_in", status: "failure"}}]
    end

    test "a wrong code is not a sign_in failure", %{conn: conn} do
      phone = unique_phone()

      counters =
        provider_counted(fn ->
          with_web_channel_enabled(fn ->
            OTP.generate_code(:web_channel, 1, phone)
            conn |> verify_otp(phone, "000000") |> json_response(401)
          end)
        end)

      assert counters == []
    end
  end
end
