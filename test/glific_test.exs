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
end
