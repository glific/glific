defmodule GlificTest do
  use Glific.DataCase

  describe "execute_eex/1" do
    test "renders a safe expression through the interpreter (never EEx)" do
      assert Glific.execute_eex("<%= rem(5, 2) %>") == "1"
      assert Glific.execute_eex("You earned <%= 4 + 4 %> points") == "You earned 8 points"
    end

    test "a dangerous call is rejected by the interpreter and never executes" do
      payload = ~s|<%= System.cmd("touch", ["/tmp/glific_poc_marker"]) %>|
      assert Glific.execute_eex(payload) == "Invalid Code"
      refute File.exists?("/tmp/glific_poc_marker")
    end

    test "an expression the interpreter cannot handle degrades to Invalid Code" do
      assert Glific.execute_eex("<%= Enum.map(@l, &String.upcase/1) %>") == "Invalid Code"
    end

    test "a malformed expression from substituted contact input returns Invalid Code" do
      assert Glific.execute_eex("<%= cond do: 1 %>") == "Invalid Code"
    end

    test "renders a string literal that mentions a module name" do
      assert Glific.execute_eex(~s|<%= "Node.js is great" %>|) == "Node.js is great"

      assert Glific.execute_eex(~s|<%= "Email us at System.Support" %>|) ==
               "Email us at System.Support"
    end
  end

  describe "execute_eex/1 failure logging" do
    setup do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "logs the reason category but not the snippet, which can hold contact input" do
      for {template, category} <- [
            {~s|<%= case "SECRETX" do "SECRET" <> _ -> 1 end %>|, "unsupported pattern"},
            {~s|<%= cond do: ["SECRET"] %>|, "disallowed cond clause"}
          ] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert Glific.execute_eex(template) == "Invalid Code"
          end)

        assert log =~ "Safe expression eval failed: #{category}"
        refute log =~ "SECRET"
      end
    end

    test "keeps call names, which only reference existing atoms" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Glific.execute_eex(~s|<%= System.cmd("id", []) %>|) == "Invalid Code"
        end)

      assert log =~ "Safe expression eval failed: System.cmd/2"
    end
  end

  describe "validate_flow_expression/1" do
    test "accepts blank, non-string and safe expressions" do
      assert Glific.validate_flow_expression("") == :ok
      assert Glific.validate_flow_expression(%{"name" => "@results.name"}) == :ok
      assert Glific.validate_flow_expression("<%= 5 * 60 %>") == :ok
    end

    test "rejects a disallowed call" do
      assert {:error, _reason} = Glific.validate_flow_expression(~s|<%= System.cmd("id", []) %>|)
    end
  end

  describe "encode_url_path/1" do
    test "encodes spaces and non-ASCII characters in the path" do
      assert Glific.encode_url_path("https://storage.googleapis.com/b/outbound/SAAS Admin/अ.mp4") ==
               "https://storage.googleapis.com/b/outbound/SAAS%20Admin/%E0%A4%85.mp4"
    end

    test "does not encode an already encoded path twice" do
      url = "https://storage.googleapis.com/b/outbound/SAAS%20Admin/x.mp4"
      assert Glific.encode_url_path(url) == url
    end

    test "encodes a stray percent sign that is not an escape" do
      assert Glific.encode_url_path("https://example.com/offer 50%.jpg") ==
               "https://example.com/offer%2050%25.jpg"
    end

    test "leaves valid path characters and the query string unchanged" do
      url = "https://example.com/a+b(1).jpg?token=abc&x=1"
      assert Glific.encode_url_path(url) == url
    end

    test "keeps existing escapes exactly as they are, so a signed URL is not altered" do
      url = "https://storage.googleapis.com/b/a%2Bb%2fc%20d.mp4?X-Goog-Signature=abc"
      assert Glific.encode_url_path(url) == url

      assert Glific.encode_url_path("https://example.com/a%2Bb c.mp4") ==
               "https://example.com/a%2Bb%20c.mp4"
    end
  end

  describe "mask_phone_number/1" do
    test "masks the last five digits" do
      assert "9198*****" == Glific.mask_phone_number("919876543")
    end

    test "returns an empty string for a contact without a phone" do
      assert "" == Glific.mask_phone_number(nil)
    end
  end

  describe "verify_google_captcha/2" do
    defp mock_captcha(response) do
      Tesla.Mock.mock(fn %{method: :post, url: "https://www.google.com/recaptcha/api/siteverify"} ->
        response
      end)
    end

    defp captcha_body(body), do: %Tesla.Env{status: 200, body: Jason.encode!(body)}

    test "accepts a passing token minted for an allowed action" do
      mock_captcha(captcha_body(%{"success" => true, "score" => 0.9, "action" => "register"}))

      assert {:ok, "success"} == Glific.verify_google_captcha("a_token", ["register"])
    end

    test "refuses a missing or empty token without calling Google" do
      assert {:error, "Captcha token is missing"} ==
               Glific.verify_google_captcha(nil, ["register"])

      assert {:error, "Captcha token is missing"} ==
               Glific.verify_google_captcha("", ["register"])
    end

    test "refuses a passing token that has no score" do
      mock_captcha(captcha_body(%{"success" => true, "action" => "register"}))

      assert {:error, "Failed to verify Google Captcha: Token verification failed"} ==
               Glific.verify_google_captcha("a_token", ["register"])
    end

    test "refuses a token minted for another action" do
      mock_captcha(captcha_body(%{"success" => true, "score" => 0.9, "action" => "reachout"}))

      assert {:error, "Failed to verify Google Captcha: unexpected action \"reachout\""} ==
               Glific.verify_google_captcha("a_token", ["register"])
    end

    test "reports Google's error code for a failed token" do
      mock_captcha(captcha_body(%{"success" => false, "error-codes" => ["timeout-or-duplicate"]}))

      assert {:error, "Failed to verify Google Captcha: timeout-or-duplicate"} ==
               Glific.verify_google_captcha("a_token", ["register"])
    end

    test "verifies Google's certificate even though the app-wide adapter does not" do
      test_pid = self()

      Tesla.Mock.mock(fn %{url: "https://www.google.com/recaptcha/api/siteverify"} = env ->
        send(test_pid, {:ssl_options, env.opts[:adapter][:ssl_options]})
        captcha_body(%{"success" => true, "score" => 0.9, "action" => "register"})
      end)

      Glific.verify_google_captcha("a_token", ["register"])

      assert_received {:ssl_options, ssl_options}
      assert ssl_options[:verify] == :verify_peer
      assert ssl_options[:server_name_indication] == ~c"www.google.com"
    end

    test "refuses without crashing when Google answers JSON that is not an object" do
      for body <- ["null", "[]"] do
        mock_captcha(%Tesla.Env{status: 200, body: body})

        assert {:error, "Failed to verify Google Captcha: invalid response"} ==
                 Glific.verify_google_captcha("a_token", ["register"])
      end
    end

    test "refuses without crashing when Google does not answer 200" do
      mock_captcha(%Tesla.Env{status: 500, body: "unavailable"})

      assert {:error, "Failed to verify Google Captcha: invalid response"} ==
               Glific.verify_google_captcha("a_token", ["register"])
    end
  end
end
