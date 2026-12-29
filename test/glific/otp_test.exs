defmodule Glific.OTPTest do
  @moduledoc false
  use Glific.DataCase

  alias Glific.OTP

  @org_id 1
  @other_org_id 2

  # PasswordlessAuth's store is global and outlives a single test, so every test gets its own
  # phone to stay independent of ordering.
  setup do
    %{phone: "9198#{System.unique_integer([:positive])}"}
  end

  describe "renew_or_generate_code/3" do
    test "keeps an unexpired code and clears its failed attempts", %{phone: phone} do
      code = OTP.renew_or_generate_code(:login, @org_id, phone)
      for _ <- 1..5, do: OTP.verify_code(:login, @org_id, phone, "wrong")

      assert {:error, :attempt_blocked} == OTP.verify_code(:login, @org_id, phone, code)
      assert code == OTP.renew_or_generate_code(:login, @org_id, phone)
      assert :ok == OTP.verify_code(:login, @org_id, phone, code)
    end

    test "replaces an expired code", %{phone: phone} do
      OTP.renew_or_generate_code(:login, @org_id, phone)
      key = "login:#{@org_id}:#{phone}"
      expired = NaiveDateTime.add(NaiveDateTime.utc_now(), -1)

      Agent.update(PasswordlessAuth.Store, fn state ->
        Map.update!(state, key, &%{&1 | code: "expired", expires: expired})
      end)

      code = OTP.renew_or_generate_code(:login, @org_id, phone)
      assert code != "expired"
      assert :ok == OTP.verify_code(:login, @org_id, phone, code)
    end
  end

  describe "verify_code/4" do
    test "accepts a code generated for the same scope", %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)

      assert :ok == OTP.verify_code(:auth, @org_id, phone, code)
    end

    test "rejects a code generated for another scope", %{phone: phone} do
      trial_code = OTP.generate_code(:trial, @org_id, phone)

      assert {:error, :does_not_exist} == OTP.verify_code(:auth, @org_id, phone, trial_code)
    end

    test "a code for one scope leaves another scope's code untouched", %{phone: phone} do
      auth_code = OTP.generate_code(:auth, @org_id, phone)
      trial_code = OTP.generate_code(:trial, @org_id, phone)

      assert :ok == OTP.verify_code(:auth, @org_id, phone, auth_code)
      assert :ok == OTP.verify_code(:trial, @org_id, phone, trial_code)
    end

    test "rejects a code generated for another organization and leaves it usable in its own",
         %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)

      assert {:error, :does_not_exist} == OTP.verify_code(:auth, @other_org_id, phone, code)
      assert :ok == OTP.verify_code(:auth, @org_id, phone, code)
    end

    test "consumes the code so it cannot be replayed", %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)

      assert :ok == OTP.verify_code(:auth, @org_id, phone, code)
      assert {:error, :does_not_exist} == OTP.verify_code(:auth, @org_id, phone, code)
    end

    test "rejects an incorrect code", %{phone: phone} do
      OTP.generate_code(:auth, @org_id, phone)

      assert {:error, :incorrect_code} == OTP.verify_code(:auth, @org_id, phone, "000000")
    end

    test "rejects a code for a phone that was never issued one", %{phone: phone} do
      assert {:error, :does_not_exist} == OTP.verify_code(:auth, @org_id, phone, "123456")
    end

    test "accepts a :web_channel code verified under :web_channel", %{phone: phone} do
      code = OTP.generate_code(:web_channel, @org_id, phone)

      assert :ok == OTP.verify_code(:web_channel, @org_id, phone, code)
    end

    test "rejects a :web_channel code verified under :auth", %{phone: phone} do
      web_channel_code = OTP.generate_code(:web_channel, @org_id, phone)

      assert {:error, :does_not_exist} == OTP.verify_code(:auth, @org_id, phone, web_channel_code)
    end

    test "rejects an :auth code verified under :web_channel", %{phone: phone} do
      auth_code = OTP.generate_code(:auth, @org_id, phone)

      assert {:error, :does_not_exist} == OTP.verify_code(:web_channel, @org_id, phone, auth_code)
    end

    test "consumes a :web_channel code so it cannot be replayed", %{phone: phone} do
      code = OTP.generate_code(:web_channel, @org_id, phone)

      assert :ok == OTP.verify_code(:web_channel, @org_id, phone, code)
      assert {:error, :does_not_exist} == OTP.verify_code(:web_channel, @org_id, phone, code)
    end
  end

  describe "check_code/4" do
    test "leaves a matching code usable until verify_code/4", %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)

      assert :ok == OTP.check_code(:auth, @org_id, phone, code)
      assert :ok == OTP.check_code(:auth, @org_id, phone, code)
      assert :ok == OTP.verify_code(:auth, @org_id, phone, code)
      assert {:error, :does_not_exist} == OTP.check_code(:auth, @org_id, phone, code)
    end

    test "two requests that both passed check_code/4 cannot both verify the code",
         %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)

      assert :ok == OTP.check_code(:auth, @org_id, phone, code)
      assert :ok == OTP.check_code(:auth, @org_id, phone, code)
      assert :ok == OTP.verify_code(:auth, @org_id, phone, code)
      assert {:error, :does_not_exist} == OTP.verify_code(:auth, @org_id, phone, code)
    end

    test "concurrent checks and verifications leave other stored codes intact", %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)
      other_code = OTP.generate_code(:trial, @org_id, phone)

      results =
        1..20
        |> Enum.map(fn attempt ->
          Glific.Task.Supervisor.async(fn ->
            if rem(attempt, 2) == 0,
              do: {:verify, OTP.verify_code(:auth, @org_id, phone, code)},
              else: {:check, OTP.check_code(:auth, @org_id, phone, code)}
          end)
        end)
        |> Task.await_many()

      assert Enum.count(results, &(&1 == {:verify, :ok})) == 1

      assert Enum.all?(results, fn {_operation, result} ->
               result in [:ok, {:error, :does_not_exist}]
             end)

      assert :ok == OTP.verify_code(:trial, @org_id, phone, other_code)
    end

    test "rejects an expired code", %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)
      expired = NaiveDateTime.add(NaiveDateTime.utc_now(), -1)

      Agent.update(PasswordlessAuth.Store, fn state ->
        Map.update!(state, "auth:#{@org_id}:#{phone}", &%{&1 | expires: expired})
      end)

      assert {:error, :code_expired} == OTP.check_code(:auth, @org_id, phone, code)
    end

    test "counts wrong codes and blocks after too many", %{phone: phone} do
      code = OTP.generate_code(:auth, @org_id, phone)

      for _attempt <- 1..5 do
        assert {:error, :incorrect_code} == OTP.check_code(:auth, @org_id, phone, "not-the-code")
      end

      assert {:error, :attempt_blocked} == OTP.check_code(:auth, @org_id, phone, code)
    end

    test "check_code/4 never matches a nil or empty phone" do
      assert {:error, :does_not_exist} == OTP.check_code(:auth, @org_id, nil, "123456")
      assert {:error, :does_not_exist} == OTP.check_code(:auth, @org_id, "", "123456")
    end
  end

  describe "a missing organization" do
    test "is refused instead of minting a key shared by every organization", %{phone: phone} do
      assert_raise FunctionClauseError, fn -> OTP.generate_code(:auth, nil, phone) end
      assert_raise FunctionClauseError, fn -> OTP.verify_code(:auth, nil, phone, "123456") end
    end
  end

  describe "a missing phone" do
    test "generate_code/3 refuses a nil or empty phone instead of minting a shared key" do
      assert_raise FunctionClauseError, fn -> OTP.generate_code(:web_channel, @org_id, nil) end
      assert_raise FunctionClauseError, fn -> OTP.generate_code(:web_channel, @org_id, "") end
    end

    test "verify_code/4 never matches a nil or empty phone" do
      assert {:error, :does_not_exist} == OTP.verify_code(:web_channel, @org_id, nil, "123456")
      assert {:error, :does_not_exist} == OTP.verify_code(:web_channel, @org_id, "", "123456")
    end
  end
end
