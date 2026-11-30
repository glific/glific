defmodule GlificTest do
  use Glific.DataCase

  describe "execute_eex/1 flow-expression guard" do
    @blocked_marker "Suspicious Code. Please change your code."

    test "evaluates a legitimate, safe expression" do
      assert Glific.execute_eex("<%= rem(5, 2) %>") == "1"
    end

    test "blocks OS command execution via System.cmd/2" do
      payload = ~s|<%= System.cmd("touch", ["/tmp/glific_poc_marker"]) %>|
      assert Glific.suspicious_code(payload)
      assert Glific.execute_eex(payload) =~ @blocked_marker
      refute File.exists?("/tmp/glific_poc_marker")
    end

    test "blocks command output exfiltration via System.cmd/2" do
      payload = ~s|<%= elem(System.cmd("id", []), 0) %>|
      assert Glific.execute_eex(payload) =~ @blocked_marker
    end

    test "blocks the omitted tokens" do
      for payload <- [
            ~s|<%= System.get_env("HOME") %>|,
            ~s|<%= :os.cmd(~c"id") %>|,
            ~s|<%= :erlang.halt() %>|,
            ~s|<%= apply(System, :cmd, ["id", []]) %>|,
            ~s|<%= apply(:os, :cmd, [~c"id"]) %>|,
            ~s|<%= spawn(fn -> :ok end) %>|,
            ~s|<%= Process.list() %>|,
            ~s|<%= File.read!("/etc/hostname") %>|,
            ~s|<%= IO.inspect("x") %>|,
            ~s|<%= Code.eval_string("1") %>|
          ] do
        assert Glific.suspicious_code(payload), "expected #{payload} to be flagged"
        assert Glific.execute_eex(payload) =~ @blocked_marker
      end
    end

    test "does not flag ordinary message text that merely contains the words" do
      # These flow through execute_eex/1 via set_run_result, contact fields and
      # templating; they must not be mistaken for code.
      for text <- [
            "Please apply for the scholarship before Friday",
            "You will receive a confirmation shortly",
            "Thanks for reaching out to our support agent",
            "Import your contacts from the dashboard"
          ] do
        refute Glific.suspicious_code(text), "expected #{text} to be allowed"
      end
    end
  end

  describe "execute_eex/1 with the :safe_expressions flag enabled" do
    setup do
      # Use a fresh org so the ETS-cached flag never collides with (or leaks into)
      # the shared org-1 tests; the DB write rolls back with the SQL sandbox.
      organization = Glific.Fixtures.organization_fixture()
      Glific.Repo.put_organization_id(organization.id)
      FunWithFlags.enable(:safe_expressions, for_actor: %{organization_id: organization.id})

      %{organization: organization}
    end

    test "renders a safe expression through the interpreter (never EEx)" do
      assert Glific.execute_eex("<%= rem(5, 2) %>") == "1"
      assert Glific.execute_eex("You earned <%= 4 + 4 %> points") == "You earned 8 points"
    end

    test "a dangerous call is rejected by the interpreter and never executes" do
      # On this path the denylist does not run; the interpreter's allowlist is the
      # gate. The call is rejected to Invalid Code and must have no side effect.
      payload = ~s|<%= System.cmd("touch", ["/tmp/glific_poc_marker"]) %>|
      assert Glific.execute_eex(payload) == "Invalid Code"
      refute File.exists?("/tmp/glific_poc_marker")
    end

    test "an expression the interpreter cannot handle degrades to Invalid Code, not EEx" do
      # A function-reference capture (&String.upcase/1) is not supported by the
      # interpreter; the enabled path must reject it rather than silently falling
      # back to EEx.
      assert Glific.execute_eex("<%= Enum.map(@l, &String.upcase/1) %>") == "Invalid Code"
    end

    test "renders a string literal containing a denylisted substring (no denylist on this path)" do
      # The substring denylist only guards the legacy EEx path. On the interpreter
      # path it would be a false positive: "Node." / "System." inside a string
      # literal is harmless and must render, not be blocked.
      assert Glific.execute_eex(~s|<%= "Node.js is great" %>|) == "Node.js is great"

      assert Glific.execute_eex(~s|<%= "Email us at System.Support" %>|) ==
               "Email us at System.Support"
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
