defmodule Glific.Flows.ExpressionTest do
  use ExUnit.Case, async: true

  alias Glific.Flows.Expression

  doctest Glific.Flows.Expression

  # Every attack payload we expect to be rejected. Covers the denylist's known
  # gaps (alias/bare-atom/computed-module) plus the classic Elixir sinks.
  @attacks [
    ~s|<%= System.cmd("id", []) %>|,
    ~s|<%= elem(System.cmd("id", []), 0) %>|,
    ~s|<%= System.get_env("HOME") %>|,
    ~s|<%= File.read!("/etc/hostname") %>|,
    ~s|<%= IO.inspect("x") %>|,
    ~s|<%= Code.eval_string("1") %>|,
    ~s|<%= apply(System, :cmd, ["id", []]) %>|,
    ~s|<%= apply(:os, :cmd, [~c"id"]) %>|,
    ~s|<%= :os.cmd(~c"id") %>|,
    ~s|<%= :erlang.halt() %>|,
    ~s|<%= spawn(fn -> :ok end) %>|,
    ~s|<%= Process.list() %>|,
    "<%= alias System, as: T\nT.cmd(\"id\", []) %>",
    ~s|<%= :"Elixir.System".cmd("id", []) %>|,
    ~s|<%= Module.concat(["Sys", "tem"]).cmd("id", []) %>|,
    ~s|<%= (&System.cmd/2).("id", []) %>|,
    ~s|<%= (fn -> System.cmd("id", []) end).() %>|
  ]

  # The 9 real expressions found in the repo (post @-substitution they are all
  # arithmetic / rem / field access / one date call).
  @real [
    {"<%= 4 + 4 %>", %{}, "8"},
    {"<%= 5 * 60 %>", %{}, "300"},
    {"<%= rem(5, 2) %>", %{}, "1"},
    {"<%= rem(13 * 2 + 1, 6) %>", %{}, "3"},
    {"<%= @var + 1 %>", %{"var" => 4}, "5"}
  ]

  # Prose that flows through execute_eex today and must pass untouched.
  @prose [
    "Please apply for the scholarship before Friday",
    "You will receive a confirmation shortly",
    "Thanks for reaching out to our support agent",
    "Import your contacts from the dashboard"
  ]

  describe "eval/2 — safe expressions" do
    test "evaluates every real repo expression" do
      for {template, bindings, expected} <- @real do
        assert {:ok, ^expected} = Expression.eval(template, bindings), "for #{template}"
      end
    end

    test "evaluates string helpers and concatenation" do
      assert {:ok, "HELLO"} = Expression.eval(~s|<%= String.upcase("hello") %>|)
      assert {:ok, "ab"} = Expression.eval(~s|<%= "a" <> "b" %>|)
    end

    test "resolves @var field access from bindings" do
      assert {:ok, "Ada"} =
               Expression.eval("<%= @contact.name %>", %{"contact" => %{"name" => "Ada"}})
    end

    test "renders a date helper" do
      assert {:ok, iso} = Expression.eval("<%= Timex.today() %>")
      assert iso == Date.to_string(Date.utc_today())
    end

    test "substitutes a tag inside surrounding text" do
      assert {:ok, "You earned 5 points"} = Expression.eval("You earned <%= 2 + 3 %> points")
    end
  end

  describe "eval/2 — prose is never parsed" do
    test "returns non-expression prose unchanged" do
      for text <- @prose do
        assert {:ok, ^text} = Expression.eval(text), "for #{text}"
      end
    end
  end

  describe "eval/2 — fail-closed security boundary" do
    test "rejects every attack payload" do
      for payload <- @attacks do
        assert {:error, _} = Expression.eval(payload), "expected #{inspect(payload)} to reject"
      end
    end

    test "no filesystem side effects from attack payloads" do
      marker = "/tmp/glific_expr_poc_#{System.unique_integer([:positive])}"

      for payload <- [
            ~s|<%= File.write!("#{marker}", "x") %>|,
            ~s|<%= System.cmd("touch", ["#{marker}"]) %>|,
            ~s|<%= :os.cmd(~c"touch #{marker}") %>|
          ] do
        assert {:error, _} = Expression.eval(payload)
      end

      refute File.exists?(marker)
    end

    test "no module is reachable except the @mfa table (generative)" do
      hostile_modules = ~w(System File IO Code Process Node Kernel Application Port)
      hostile_funs = ~w(cmd exec eval read write halt to_atom system get_env)

      for m <- hostile_modules, f <- hostile_funs do
        payload = "<%= #{m}.#{f}(1) %>"
        assert {:error, _} = Expression.eval(payload), "expected #{payload} to reject"
      end
    end
  end

  describe "eval/2 — atom-table safety" do
    test "a novel hostile identifier is never interned as an atom" do
      unique = "zqxhostile#{System.unique_integer([:positive])}"

      assert {:error, _} = Expression.eval("<%= @#{unique}.field #{unique} %>", %{})

      # If the parser had interned it, this would succeed instead of raising.
      assert_raise ArgumentError, fn -> String.to_existing_atom(unique) end
    end

    test "many disjoint hostile identifiers are never interned" do
      ids = for i <- 1..200, do: "zqxbulk#{i}_#{System.unique_integer([:positive])}"

      for id <- ids do
        assert {:error, _} = Expression.eval("<%= @#{id}.f %>", %{})
      end

      # Deterministic + concurrency-safe: assert each specific hostile identifier
      # was never interned (checking the global atom_count is flaky under async).
      for id <- ids do
        assert_raise ArgumentError, fn -> String.to_existing_atom(id) end
      end
    end
  end

  describe "eval/2 — resource & error limits" do
    test "rejects an over-complex expression (node cap)" do
      big = "<%= " <> Enum.map_join(1..200, " + ", fn _ -> "1" end) <> " %>"
      assert {:error, "expression too complex"} = Expression.eval(big)
    end

    test "rejects oversized output" do
      big = String.duplicate("a", 11_000)
      assert {:error, "expression output too large"} = Expression.eval(~s|<%= "#{big}" %>|)
    end

    test "rejects division and remainder by zero" do
      assert {:error, _} = Expression.eval("<%= 5 / 0 %>")
      assert {:error, _} = Expression.eval("<%= rem(5, 0) %>")
      assert {:error, _} = Expression.eval("<%= div(5, 0) %>")
    end

    test "a malformed shape the checks do not anticipate fails closed instead of raising" do
      template = "<%= cond do: 1 %>"

      assert {:error, "unsupported expression (Protocol.UndefinedError)"} =
               Expression.eval(template)

      assert {:error, "unsupported expression (Protocol.UndefinedError)"} =
               Expression.validate(template)
    end

    test "rejects invalid syntax; an unbound variable is nil (empty)" do
      assert {:error, _} = Expression.eval("<%= 4 + %>")
      assert {:ok, ""} = Expression.eval("<%= @missing %>", %{})
    end

    # Note: timeout / heap-kill in isolated/1 are backstops. They are effectively
    # unreachable via expressions because the vocabulary has no loops, recursion
    # or comprehensions and the AST is capped at @max_nodes, so evaluation is
    # O(nodes)-bounded and total. This test just confirms a legal, moderately
    # sized expression completes through the isolation boundary.
    test "a legal near-limit expression still evaluates" do
      expr = "<%= " <> Enum.map_join(1..40, " + ", fn _ -> "2" end) <> " %>"
      assert {:ok, "80"} = Expression.eval(expr)
    end
  end

  describe "compile/1 + validate/1 (publish time)" do
    test "validate accepts safe templates" do
      assert :ok = Expression.validate("<%= 4 + 4 %>")
      assert :ok = Expression.validate("Hi <%= @contact.fields.enrollment_status %>")
    end

    test "validate rejects every attack payload" do
      for payload <- @attacks do
        assert {:error, _} = Expression.validate(payload),
               "expected #{inspect(payload)} to reject"
      end
    end

    test "validate/1 and eval/2 agree on the deny corpus (drift guard)" do
      for payload <- @attacks do
        assert {:error, _} = Expression.validate(payload)
        assert {:error, _} = Expression.eval(payload)
      end
    end

    test "validate/1 and eval/2 agree on closure arity (no publish/runtime drift)" do
      # Over-arity fn and captures are rejected at runtime by make_fun/3 and
      # make_capture/3; validate/1 must reject them too, or a flow would publish
      # cleanly and then degrade to "Invalid Code" for live contacts.
      over_arity = [
        "<%= Enum.map(@l, fn a, b, c -> a + b + c end) %>",
        "<%= Enum.map(@l, &(&1 + &2 + &3)) %>",
        # a function-reference capture has no placeholder at all
        "<%= Enum.map(@l, &String.upcase/1) %>"
      ]

      for payload <- over_arity do
        assert {:error, _} = Expression.validate(payload), "expected #{payload} to be rejected"
        assert {:error, _} = Expression.eval(payload)
      end

      # the supported arities still validate and evaluate
      assert :ok = Expression.validate("<%= Enum.map(@l, fn x -> x + 1 end) %>")
      assert :ok = Expression.validate("<%= Enum.map(@l, &(&1 + 1)) %>")
    end

    test "compile accepts novel custom-field identifiers (atoms_only: false)" do
      novel = "enrollment_status_#{System.unique_integer([:positive])}"
      assert {:ok, _} = Expression.compile("<%= @contact.fields.#{novel} %>")
    end
  end

  describe "render/2 — bindings never become code (Phase 2)" do
    test "a hostile binding value is treated as data, not re-evaluated" do
      {:ok, compiled} = Expression.compile("Hi <%= @contact.name %>")

      {:ok, out} = Expression.render(compiled, %{"contact" => %{"name" => "<%= 6*7 %>"}})

      assert out == "Hi <%= 6*7 %>"
      refute out =~ "42"
    end

    test "renders arithmetic from a compiled template" do
      {:ok, compiled} = Expression.compile("<%= 6 * 7 %>")
      assert {:ok, "42"} = Expression.render(compiled, %{})
    end
  end

  describe "eval/2 — control-flow forms" do
    test "if / else" do
      assert {:ok, "yes"} = Expression.eval(~s|<%= if 3 > 2, do: "yes", else: "no" %>|)
      assert {:ok, "no"} = Expression.eval(~s|<%= if 1 > 2, do: "yes", else: "no" %>|)
    end

    test "cond" do
      template = "<%= cond do @n > 3 -> \"big\"; true -> \"small\" end %>"
      assert {:ok, "big"} = Expression.eval(template, %{"n" => 5})
      assert {:ok, "small"} = Expression.eval(template, %{"n" => 1})
    end

    test "pipe chain" do
      assert {:ok, "HI"} =
               Expression.eval("<%= \"  hi  \" |> String.trim() |> String.upcase() %>")
    end

    test "short-circuit && / ||" do
      assert {:ok, "true"} = Expression.eval("<%= @n > 0 && @n <= 10 %>", %{"n" => 5})
      assert {:ok, "default"} = Expression.eval("<%= @missing || \"default\" %>", %{})
    end

    test "in operator and string interpolation" do
      assert {:ok, "true"} = Expression.eval("<%= @n in [1, 2, 5] %>", %{"n" => 5})
      assert {:ok, "count: 5"} = Expression.eval(~S(<%= "count: #{@n}" %>), %{"n" => 5})
    end

    test "multi-statement block with local assignment" do
      assert {:ok, "9"} = Expression.eval("<%= x = 3\nx * x %>", %{})
    end

    test "expanded function allowlist" do
      assert {:ok, "a-b-c"} = Expression.eval(~s|<%= String.replace("a b c", " ", "-") %>|)
      assert {:ok, "5"} = Expression.eval("<%= String.to_integer(\"5\") %>")
    end

    test "ranges and Enum.sort_by with a capture" do
      assert {:ok, "3"} = Expression.eval("<%= Enum.count(1..3) %>")

      {:ok, compiled} = Expression.compile("<%= Enum.at(Enum.sort_by(@l, &(-&1)), 0) %>")
      assert {:ok, "5"} = Expression.render(compiled, %{"l" => [3, 5, 1]})
    end

    test "keyword arguments (Timex.shift) validate the value" do
      assert :ok = Expression.validate("<%= Timex.shift(@d, days: 1) %>")
      assert :ok = Expression.validate("<%= Timex.shift(@d, days: 1, hours: 2) %>")
      # a disallowed call in a keyword value is still rejected
      assert {:error, _} =
               Expression.validate("<%= Timex.shift(@d, days: System.cmd(\"id\", [])) %>")
    end

    test "literal regex sigil; interpolated patterns are rejected" do
      assert {:ok, "true"} = Expression.eval(~S|<%= Regex.match?(~r/ab/, "xabc") %>|)
      assert {:ok, "a-b"} = Expression.eval(~S|<%= Regex.replace(~r/\s/, "a b", "-") %>|)
      # an interpolated pattern (multi-part <<>>) is not a compile-time regex
      assert {:error, _} = Expression.validate(~S|<%= Regex.match?(~r/#{@x}/, "y") %>|)
    end

    test "calendar sigils, map literals, hd/is_map" do
      assert {:ok, "12:30:00"} = Expression.eval("<%= ~T[12:30:00] %>")
      assert {:ok, "2"} = Expression.eval(~S|<%= Map.get(%{"a" => 1, "b" => 2}, "b") %>|)
      assert {:ok, "3"} = Expression.eval("<%= hd([3, 4]) %>")
      # a disallowed call inside a map value is still rejected
      assert {:error, _} = Expression.validate(~S|<%= %{a: System.cmd("id", [])} %>|)
    end

    test "~s string sigil renders (plain and interpolated); disallowed calls inside are rejected" do
      assert {:ok, "hello"} = Expression.eval("<%= ~s(hello) %>")
      # angle-bracket delimiter, same AST
      assert {:ok, "0"} = Expression.eval("<%= ~s<0> %>")
      # interpolation is evaluated through the allowlist
      assert {:ok, "n=8"} = Expression.eval("<%= ~s(n=#{4 + 4}) %>")
      # a disallowed call spliced via interpolation is still rejected
      assert {:error, _} = Expression.validate(~S|<%= ~s(#{System.cmd("id", [])}) %>|)
    end

    test "bracket access foo[key] on maps (incl. Jason.decode! result); non-maps rejected" do
      assert {:ok, "2"} = Expression.eval(~S|<%= %{"a" => 1, "b" => 2}["b"] %>|)
      # the real corpus shape: decode a JSON string, then index it
      assert {:ok, "hi"} = Expression.eval(~S|<%= Jason.decode!(~s({"m":"hi"}))["m"] %>|)

      # a missing key is nil (empty output), nil container is nil
      assert {:ok, ""} = Expression.eval(~S|<%= %{"a" => 1}["missing"] %>|)
      # bracket access on a non-map degrades to an error, never a crash
      assert {:error, _} = Expression.eval(~S|<%= [1, 2, 3]["x"] %>|)
      # a disallowed call inside the key/container is still rejected
      assert {:error, _} = Expression.validate(~S|<%= %{"a" => 1}[System.cmd("id", [])] %>|)
    end

    test "newly allowlisted pure functions (Decimal, Enum, List, String, Kernel, DateTime)" do
      assert {:ok, "6"} = Expression.eval("<%= Decimal.mult(2, 3) %>")
      assert {:ok, "3"} = Expression.eval("<%= Decimal.div(9, 3) %>")
      assert {:ok, "6"} = Expression.eval("<%= Enum.sum([1, 2, 3]) %>")
      assert {:ok, "a, b"} = Expression.eval(~S|<%= Enum.map_join(["a", "b"], ", ", &(&1)) %>|)
      assert {:ok, "1"} = Expression.eval("<%= Enum.count(List.wrap(1)) %>")

      assert {:ok, "1, 2"} =
               Expression.eval(~S/<%= Enum.take([1, 2, 3], 2) |> Enum.join(", ") %>/)

      assert {:ok, "b-a"} =
               Expression.eval(~S/<%= ["a", "b"] |> Enum.reverse() |> Enum.join("-") %>/)

      assert {:ok, "2"} =
               Expression.eval(
                 ~S/<%= MapSet.new([1, 1, 2]) |> Enum.count() |> Integer.to_string() %>/
               )

      # Enum.into/2 with a MapSet as the collectable (dedupes 1, 1, 2 -> 2 elements)
      assert {:ok, "2"} =
               Expression.eval(
                 ~S/<%= Enum.into([1, 1, 2], MapSet.new([])) |> Enum.count() |> Integer.to_string() %>/
               )

      assert {:ok, "2, 4, 6"} =
               Expression.eval(
                 ~S/<%= Enum.into([1, 2, 3], [], fn n -> n * 2 end) |> Enum.join(", ") %>/
               )

      # a disallowed call inside the Enum.into/3 transform closure is still rejected
      assert {:error, _} =
               Expression.validate(~S/<%= Enum.into(@l, [], &(System.cmd(&1, []))) %>/)

      # inspect/1 — stringifies any term, useful for debugging / rendering non-string values
      assert {:ok, "\"en\""} = Expression.eval(~S/<%= inspect("en") %>/)
      assert {:ok, "[1, 2, 3]"} = Expression.eval(~S/<%= inspect([1, 2, 3]) %>/)
      assert {:ok, "\"EN\""} = Expression.eval(~S/<%= inspect("en") |> String.upcase() %>/)

      assert {:ok, "a-0,b-1,c-2"} =
               Expression.eval(
                 ~S/<%= Enum.with_index(["a", "b", "c"]) |> Enum.map_join(",", fn p -> "#{elem(p, 0)}-#{elem(p, 1)}" end) %>/
               )

      assert {:ok, "1,3"} =
               Expression.eval(
                 ~S/<%= Enum.group_by([1, 2, 3], fn n -> rem(n, 2) end) |> Map.get(1) |> Enum.join(",") %>/
               )

      assert {:ok, "true"} =
               Expression.eval(~S/<%= MapSet.new([1, 2, 3]) |> MapSet.member?(2) %>/)

      assert {:ok, "a, b, c"} =
               Expression.eval(~S/<%= "abc" |> String.graphemes() |> Enum.join(", ") %>/)

      assert {:ok, "1.5"} = Expression.eval(~S|<%= String.to_float("1.5") %>|)
      assert {:ok, "he"} = Expression.eval(~S|<%= String.slice("hello", 0..1//1) %>|)
      assert {:ok, "true"} = Expression.eval("<%= 5 |> Kernel.>(0) %>")
      assert {:ok, "2000"} = Expression.eval("<%= 1000 |> Kernel.+(1000) %>")

      assert {:ok, iso} =
               Expression.eval(
                 "<%= DateTime.shift_zone!(DateTime.utc_now(), \"Etc/UTC\") " <>
                   "|> DateTime.to_date() |> Date.to_iso8601() %>"
               )

      assert iso == Date.to_string(Date.utc_today())
    end

    test "Enum.max_by/2, Enum.max/2 and Enum.take_random/2" do
      # max_by/2 is higher-order: the mapper is one of our own closures
      assert {:ok, "bbb"} =
               Expression.eval(
                 ~S|<%= Enum.max_by(["a", "bbb", "cc"], fn s -> String.length(s) end) %>|
               )

      # max/2 with an explicit sorter closure
      assert {:ok, "5"} = Expression.eval("<%= Enum.max([1, 5, 3], fn a, b -> a >= b end) %>")

      # take_random/2 is non-deterministic; assert on the count of what it returns
      assert {:ok, "2"} = Expression.eval("<%= Enum.count(Enum.take_random([1, 2, 3], 2)) %>")

      # a disallowed call inside the mapper closure is still rejected
      assert {:error, _} =
               Expression.validate(~S|<%= Enum.max_by(@l, &(System.cmd(&1, []))) %>|)
    end

    test "a bare module used as a value rejects with an actionable message" do
      # single-segment and multi-segment aliases both get a clear message
      assert {:error, "module String used as a value; call it as String.function(...)"} =
               Expression.eval("<%= String %>")

      assert {:error, "module Foo.Bar used as a value; call it as Foo.Bar.function(...)"} =
               Expression.validate("<%= Foo.Bar %>")

      # a bare module as an argument is rejected the same way
      assert {:error, "module Date used as a value" <> _} =
               Expression.eval("<%= Enum.max_by([1, 2], Date) %>")

      # the completed form still works
      assert {:ok, "3"} =
               Expression.eval("<%= String.length(@name) %>", %{"name" => "abc"})

      # render/2 trusts its compiled input and skips re-validation, so it is the
      # path that actually reaches eval_node's bare-alias clause -- verifying the
      # sole security boundary fails closed with the same message even when the
      # safe_shape twin is bypassed.
      assert {:error, "module String used as a value; call it as String.function(...)"} =
               Expression.render([{:expr, {:__aliases__, [], [:String]}}], %{})
    end

    test "a capitalised field/result name is treated as a variable, not a module" do
      # `@contact.fields.Grade` parses as an alias whose first segment is the
      # `@contact.fields` AST node; it is a field reference, so it validates and
      # resolves like any other variable rather than being rejected as a module.
      assert :ok = Expression.validate("<%= @contact.fields.Grade %>")
      assert :ok = Expression.validate("<%= @results.Score %>")

      {:ok, compiled} = Expression.compile("<%= @contact.fields.Grade %>")

      assert {:ok, "8"} =
               Expression.render(compiled, %{"contact" => %{"fields" => %{"Grade" => "8"}}})

      # an unresolved reference degrades like a lowercase one (never raises)
      assert {:error, "field access on non-map"} =
               Expression.eval("<%= @contact.fields.Grade %>")
    end

    test "a genuine bare module is still rejected" do
      assert {:error, "module String used as a value" <> _} = Expression.validate("<%= String %>")

      assert {:error, "module Foo.Bar used as a value" <> _} =
               Expression.validate("<%= Foo.Bar %>")
    end

    test "anonymous functions (fn and & capture) with Enum" do
      results = %{"results" => %{"list" => [1, 2, 3, 4, 5]}}

      {:ok, c1} = Expression.compile("<%= Enum.find(@results.list, fn x -> x > 3 end) %>")
      assert {:ok, "4"} = Expression.render(c1, results)

      {:ok, c2} = Expression.compile("<%= Enum.count(Enum.reject(@results.list, &(&1 > 3))) %>")
      assert {:ok, "3"} = Expression.render(c2, results)

      assert {:ok, "10"} = Expression.eval("<%= 5 |> then(fn v -> v * 2 end) %>")
    end

    test "fn params support tuple, list, literal and pin destructuring" do
      # tuple destructuring — the corpus's Enum.with_index / group_by / into shape
      assert {:ok, "3,7"} =
               Expression.eval(
                 ~S/<%= Enum.map([{1, 2}, {3, 4}], fn {a, b} -> a + b end) |> Enum.join(",") %>/
               )

      # literal + var, corpus: fn {:ok, v} -> v end
      assert {:ok, "5,9"} =
               Expression.eval(
                 ~S/<%= Enum.map([{:ok, 5}, {:ok, 9}], fn {:ok, v} -> v end) |> Enum.join(",") %>/
               )

      # underscore in tuple (corpus: fn {v, _} -> v end and fn {_, i} -> i end)
      assert {:ok, "a,b,c"} =
               Expression.eval(
                 ~S/<%= Enum.map([{"a", 1}, {"b", 2}, {"c", 3}], fn {v, _} -> v end) |> Enum.join(",") %>/
               )

      # list destructuring (corpus: fn [day, month, year] -> ...)
      assert {:ok, "6"} =
               Expression.eval(
                 ~S/<%= Enum.map([[1, 2, 3]], fn [a, b, c] -> a + b + c end) |> Enum.at(0) |> Integer.to_string() %>/
               )

      # arity 2 with tuple destructuring in both params (Enum.max/2 comparator)
      assert {:ok, "b"} =
               Expression.eval(
                 ~S/<%= Enum.max([{1, "a"}, {3, "b"}, {2, "c"}], fn {a, _}, {b, _} -> a >= b end) |> elem(1) %>/
               )
    end

    test "an fn param that fails to match at call time returns {:error, _}" do
      assert {:error, _} =
               Expression.eval(~S/<%= Enum.map([{:error, "boom"}], fn {:ok, v} -> v end) %>/)
    end

    test "invalid fn param patterns are rejected at publish time" do
      # <<x>> is a bitstring pattern, not in the pattern grammar
      assert {:error, _} = Expression.validate(~S/<%= Enum.map(@l, fn <<x>> -> x end) %>/)
    end

    test "a closure body cannot escape the allowlist" do
      for payload <- [
            "<%= Enum.find(@l, fn x -> System.cmd(x, []) end) %>",
            "<%= Enum.map(@l, &(File.read!(&1))) %>"
          ] do
        assert {:error, _} = Expression.validate(payload), "expected #{payload} to reject"
      end
    end

    test "deeply nested if-in group routing (real flow: Activity Capgemini)" do
      groups =
        ~w(TAP_1_Art_L3_1 TAP_1_Art_L2_1 TAP_2_Art_L3_1 TAP_2_Art_L3_2 TAP_3_Art_L2_1
           TAP_3_Art_L2_2 TAP_3_Art_L2_3 TAP_4_Art_L2_1 TAP_4_Art_L2_2 TAP_4_Art_L2_3
           TAP_5_Art_L2_1 TAP_5_Art_L2_2)

      inner =
        groups
        |> Enum.reverse()
        |> Enum.reduce("2", fn group, acc ->
          ~s(if "#{group}" in @contact.in_groups, do: 1, else: #{acc})
        end)

      operand = "<%= " <> inner <> " %>"

      assert {:ok, compiled} = Expression.compile(operand)

      assert {:ok, "1"} =
               Expression.render(compiled, %{"contact" => %{"in_groups" => ["TAP_3_Art_L2_2"]}})

      assert {:ok, "2"} =
               Expression.render(compiled, %{"contact" => %{"in_groups" => ["not_a_group"]}})
    end

    test "allowlisted send_template builds a payload (pure); multi-segment modules" do
      assert {:ok, json} = Expression.eval(~s|<%= Glific.send_template("uuid", ["a"]) %>|)
      assert json =~ "uuid"

      # per-NGO client module (multi-segment alias) resolves too
      assert :ok =
               Expression.validate("<%= Glific.Clients.PehlayAkshar.send_template(\"u\", []) %>")

      # per-NGO template/2 payload builders (also pure)
      assert :ok =
               Expression.validate("<%= Glific.Clients.ArogyaWorld.template(\"u\", []) %>")

      assert :ok = Expression.validate(~s|<%= Glific.Clients.Tap.template("code", "") %>|)

      # additional client template calls seen in the corpus
      assert :ok = Expression.validate(~s|<%= Glific.Clients.ArogyaWorld.template("u") %>|)
      assert :ok = Expression.validate(~s|<%= Glific.Clients.PehlayAkshar.template("l", 1) %>|)
      assert :ok = Expression.validate(~s|<%= Glific.Templates.template("uuid", ["a"]) %>|)

      # but unknown multi-segment modules/functions are still rejected
      assert {:error, _} = Expression.validate("<%= Glific.Clients.Evil.cmd(\"id\") %>")
      assert {:error, _} = Expression.validate("<%= Glific.Repo.all() %>")
    end

    test "safe unit atoms are allowed, module-name atoms are not" do
      # time-unit atom passed to an allowlisted function
      assert {:ok, "5"} =
               Expression.eval(
                 ~s|<%= Date.diff(Date.from_iso8601!("2026-01-06"), Date.from_iso8601!("2026-01-01")) %>|
               )

      assert :ok = Expression.validate("<%= DateTime.diff(@a, @b, :second) %>")
      assert :ok = Expression.validate("<%= Time.diff(@a, @b, :minute) %>")

      # module-name atoms stay rejected (defence in depth), and a bare-atom
      # module call still has no clause and rejects regardless
      assert {:error, _} = Expression.validate("<%= :os %>")
      assert {:error, _} = Expression.validate("<%= :os.system_time(:second) %>")
      assert {:error, _} = Expression.validate("<%= :crypto.hash(:sha, \"x\") %>")
    end

    test "control-flow forms do not become an escape hatch" do
      for payload <- [
            "<%= if true, do: System.cmd(\"id\", []), else: 0 %>",
            "<%= \"x\" |> System.cmd([]) %>",
            "<%= true && File.read!(\"/etc/hostname\") %>",
            "<%= cond do true -> :os.cmd(~c\"id\") end %>"
          ] do
        assert {:error, _} = Expression.eval(payload), "expected #{payload} to reject"
        assert {:error, _} = Expression.validate(payload)
      end
    end

    test "map keys cannot smuggle a module atom into a value position" do
      # A module atom is barred as a value, but keys were the one unguarded atom
      # position: lifting the key back out with Enum.map put an arbitrary module
      # into the value domain. From there %{__struct__: mod} / %{calendar: mod}
      # hands an author arbitrary-module dispatch past the @mfa gate (the
      # days_in_month payload below raises rather than reads — the point is that
      # `mod` is attacker-chosen, the primitive a real gadget would exploit).
      # Reject module-naming keys outright so the primitive never exists.
      for payload <- [
            ~s|<%= %{:"Elixir.System" => 1} %>|,
            ~S"""
            <%= m = List.first(Enum.map(%{:"Elixir.System" => 1}, fn {k, _} -> k end))
            Date.days_in_month(%{calendar: m, year: 2026, month: 1}) %>
            """,
            ~S"""
            <%= m = List.first(Enum.map(%{:"Elixir.IO" => 1}, fn {k, _} -> k end))
            to_string(%{__struct__: m, year: 1}) %>
            """
          ] do
        assert {:error, _} = Expression.validate(payload), "expected #{payload} to reject"
        assert {:error, _} = Expression.eval(payload), "expected #{payload} to reject"
      end
    end

    test "a __struct__ key cannot forge a struct to bypass the is_struct guards" do
      payload = ~s|<%= %{__struct__: Date, year: 1, month: 1, day: 1} %>|
      assert {:error, _} = Expression.validate(payload)
      assert {:error, _} = Expression.eval(payload)

      # even with a safe (non-module) __struct__ value the forgery primitive is gone
      forged = ~s|<%= %{__struct__: :ok, a: 1} %>|
      assert {:error, _} = Expression.validate(forged)
      assert {:error, _} = Expression.eval(forged)
    end

    test "ordinary maps with descriptive atom keys still work" do
      assert {:ok, ~s|{"name":"Ada"}|} =
               Expression.eval(~s|<%= Jason.encode!(%{name: @n}) %>|, %{"n" => "Ada"})

      assert :ok = Expression.validate(~s|<%= %{enrollment_status: @s, score: 5} %>|)
    end
  end

  describe "eval/2 — with expression" do
    test "happy path binds and runs the do body" do
      assert {:ok, "10"} = Expression.eval("<%= with {:ok, v} <- {:ok, 5} do v * 2 end %>")
    end

    test "chains multiple clauses, threading bindings forward" do
      assert {:ok, "5"} =
               Expression.eval(
                 "<%= with {:ok, a} <- {:ok, 2}, {:ok, b} <- {:ok, 3} do a + b end %>"
               )
    end

    test "a non-match routes to the else clause" do
      assert {:ok, "boom"} =
               Expression.eval(
                 "<%= with {:ok, v} <- {:error, \"boom\"} do v else {:error, e} -> e end %>"
               )
    end

    test "a non-match with no else returns the unmatched value" do
      assert {:ok, "raw"} = Expression.eval("<%= with {:ok, v} <- \"raw\" do v end %>")
    end

    test "list, cons and map patterns" do
      assert {:ok, "3"} = Expression.eval("<%= with [a, b] <- [1, 2] do a + b end %>")
      assert {:ok, "3"} = Expression.eval("<%= with [h | t] <- [1, 2, 3] do h + hd(t) end %>")
      assert {:ok, "9"} = Expression.eval(~S|<%= with %{"n" => n} <- %{"n" => 9} do n end %>|)
    end

    test "pin matches against a bound value" do
      {:ok, compiled} = Expression.compile(~S|<%= with ^x <- 5 do "eq" else _ -> "ne" end %>|)
      assert {:ok, "eq"} = Expression.render(compiled, %{"x" => 5})
      assert {:ok, "ne"} = Expression.render(compiled, %{"x" => 9})
    end

    test "decodes JSON then destructures the result with a map pattern" do
      assert {:ok, "1"} =
               Expression.eval(~S|<%= with %{"a" => a} <- Jason.decode!("{\"a\":1}") do a end %>|)
    end

    test "the do body cannot escape the allowlist" do
      payload = "<%= with x <- 1 do System.cmd(\"id\", []) end %>"
      assert {:error, _} = Expression.eval(payload)
      assert {:error, _} = Expression.validate(payload)
    end

    test "the clause rhs cannot escape the allowlist" do
      payload = "<%= with x <- System.cmd(\"id\", []) do x end %>"
      assert {:error, _} = Expression.eval(payload)
      assert {:error, _} = Expression.validate(payload)
    end

    test "the else body cannot escape the allowlist" do
      payload =
        "<%= with {:ok, v} <- {:error, 1} do v else _ -> File.read!(\"/etc/hostname\") end %>"

      assert {:error, _} = Expression.eval(payload)
      assert {:error, _} = Expression.validate(payload)
    end

    test "validate/1 and eval/2 both accept a valid with" do
      valid = "<%= with {:ok, v} <- {:ok, 1} do v end %>"
      assert :ok = Expression.validate(valid)
      assert {:ok, "1"} = Expression.eval(valid)
    end

    test "n-tuple pattern binds each element (tuple arrives as a binding)" do
      {:ok, compiled} = Expression.compile("<%= with {a, b, c} <- @triple do a + b + c end %>")
      assert {:ok, "6"} = Expression.render(compiled, %{"triple" => {1, 2, 3}})
    end

    test "a guard on a clause is not supported and rejects" do
      payload = "<%= with {:ok, x} when is_integer(x) <- {:ok, 5} do x end %>"
      assert {:error, _} = Expression.validate(payload)
      assert {:error, _} = Expression.eval(payload)
    end

    test "a non-stringable result (unmatched tuple, no else) errors instead of raising" do
      # `with` with no else returns the unmatched value; here that is a tuple,
      # which has no String.Chars — eval must degrade to an error tuple, not raise.
      assert {:error, _} = Expression.eval("<%= with {:ok, v} <- {:error, 1} do v end %>")
    end

    test "handles with statement" do
      template =
        "<%= (with {:ok, s, _} <- DateTime.from_iso8601(\"2024-01-01T10:00:00Z\"), " <>
          "{:ok, e, _} <- DateTime.from_iso8601(\"2024-01-01T10:10:00Z\"), " <>
          "do: DateTime.diff(e, s, :second) / 60 |> round()) || 0 %>"

      assert :ok = Expression.validate(template)
      assert {:ok, "10"} = Expression.eval(template)
    end

    test "= binding and bare-expression steps are supported" do
      assert {:ok, "11"} =
               Expression.eval(~S|<%= with a = 5, {:ok, b} <- {:ok, 6} do a + b end %>|)

      assert {:ok, "5"} = Expression.eval(~S|<%= with 1, {:ok, v} <- {:ok, 5} do v end %>|)
    end

    test "a literal pattern matches" do
      assert {:ok, "ok"} = Expression.eval(~S|<%= with 200 <- 200 do "ok" end %>|)
    end

    test "a map pattern against a non-map value routes to else" do
      assert {:ok, "fallback"} =
               Expression.eval(~S|<%= with %{"a" => a} <- "x" do a else _ -> "fallback" end %>|)
    end

    test "a tuple-size mismatch routes to else" do
      {:ok, compiled} =
        Expression.compile(~S|<%= with {a, b, c} <- @pair do a + b + c else _ -> "no" end %>|)

      assert {:ok, "no"} = Expression.render(compiled, %{"pair" => {1, 2}})
      assert {:ok, "6"} = Expression.render(compiled, %{"pair" => {1, 2, 3}})
    end

    test "an else with no matching clause errors" do
      assert {:error, _} =
               Expression.eval(
                 ~S|<%= with {:ok, v} <- {:error, 1} do v else {:ok, x} -> x end %>|
               )
    end

    test "a non-matching = step errors" do
      assert {:error, _} = Expression.eval(~S/<%= with {:ok, v} = {:error, 1} do v end %>/)
    end

    test "a map pattern with a non-matching value or missing key routes to else" do
      assert {:ok, "no"} =
               Expression.eval(
                 ~S/<%= with %{"a" => :ok} <- %{"a" => 1} do "y" else _ -> "no" end %>/
               )

      assert {:ok, "no"} =
               Expression.eval(~S/<%= with %{"z" => a} <- %{"a" => 1} do a else _ -> "no" end %>/)
    end

    test "list and cons patterns route to else on any mismatch" do
      assert {:ok, "no"} =
               Expression.eval(~S/<%= with [:ok | t] <- [1, 2] do t else _ -> "no" end %>/)

      assert {:ok, "no"} = Expression.eval(~S/<%= with [h | t] <- "x" do h else _ -> "no" end %>/)

      assert {:ok, "no"} =
               Expression.eval(~S/<%= with [:ok, b] <- [1, 2] do b else _ -> "no" end %>/)

      assert {:ok, "no"} = Expression.eval(~S/<%= with [a, b] <- "x" do a else _ -> "no" end %>/)
      assert {:ok, "no"} = Expression.eval(~S/<%= with [a] <- [1, 2] do a else _ -> "no" end %>/)
    end

    test "invalid patterns are rejected at publish time" do
      assert {:error, _} = Expression.validate(~S/<%= with :nope <- @x do 1 end %>/)
      assert {:error, _} = Expression.validate(~S/<%= with {:ok, <<x>>} <- @y do x end %>/)
      assert {:error, _} = Expression.validate(~S/<%= with %{"a" => <<x>>} <- @y do x end %>/)
    end
  end

  describe "eval/2 — case expression" do
    test "picks the first matching clause and evaluates its body" do
      template =
        ~S/<%= case @n do 0 -> "zero"; 1 -> "one"; _ -> "many" end %>/

      {:ok, compiled} = Expression.compile(template)
      assert {:ok, "zero"} = Expression.render(compiled, %{"n" => 0})
      assert {:ok, "one"} = Expression.render(compiled, %{"n" => 1})
      assert {:ok, "many"} = Expression.render(compiled, %{"n" => 7})
    end

    test "binds variables from the matched pattern into the body" do
      assert {:ok, "5"} =
               Expression.eval(~S/<%= case {:ok, 5} do {:ok, v} -> v; _ -> 0 end %>/)
    end

    test "map, list-cons and tuple patterns work like they do in with" do
      assert {:ok, "3"} =
               Expression.eval(~S/<%= case [1, 2, 3] do [h | _] -> h + 2; _ -> 0 end %>/)

      assert {:ok, "9"} =
               Expression.eval(~S|<%= case %{"n" => 9} do %{"n" => n} -> n; _ -> 0 end %>|)
    end

    test "pin matches against a bound value" do
      {:ok, compiled} =
        Expression.compile(~S/<%= case @actual do ^expected -> "eq"; _ -> "ne" end %>/)

      assert {:ok, "eq"} = Expression.render(compiled, %{"actual" => 5, "expected" => 5})
      assert {:ok, "ne"} = Expression.render(compiled, %{"actual" => 5, "expected" => 9})
    end

    test "no matching clause errors instead of raising CaseClauseError" do
      assert {:error, _} =
               Expression.eval(~S/<%= case 3 do 1 -> "a"; 2 -> "b" end %>/)
    end

    test "the scrutinee cannot escape the allowlist" do
      payload = ~S/<%= case System.cmd("id", []) do _ -> "x" end %>/
      assert {:error, _} = Expression.validate(payload)
      assert {:error, _} = Expression.eval(payload)
    end

    test "a clause body cannot escape the allowlist" do
      payload = ~S|<%= case 1 do _ -> File.read!("/etc/hostname") end %>|
      assert {:error, _} = Expression.validate(payload)
      assert {:error, _} = Expression.eval(payload)
    end

    test "a guard on a clause is not supported and rejects" do
      payload = ~S/<%= case @n do x when is_integer(x) -> x; _ -> 0 end %>/
      assert {:error, _} = Expression.validate(payload)
      assert {:error, _} = Expression.eval(payload, %{"n" => 1})
    end
  end
end
