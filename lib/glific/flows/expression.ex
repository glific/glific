defmodule Glific.Flows.Expression do
  @moduledoc """
  Safe, non-Turing-complete evaluator for flow expressions.

  Flow authors embed small expressions in `<%= ... %>` tags inside flow content
  (router operands, wait timeouts, contact-field values, templating, ...). This
  module evaluates those expressions with a fixed, allowlisted vocabulary — it
  never hands user-influenced content to `EEx.eval_string/1` or
  `Code.eval_quoted/2`.

  ## Design

  1. **Split, don't parse.** Text outside `<%= ... %>` is opaque literal and is
     never parsed. NGO message copy ("Please apply for the scholarship") passes
     through untouched.
  2. **Interpret, don't eval.** We never call `Code.eval_quoted/2`. A syntactic
     allowlist over the *pre-expansion* AST is unsound, because `alias` rebinds
     names during macro expansion: `alias System, as: Timex` makes a hostile
     call to `System.cmd/2` byte-identical, post-expansion, to a legitimate
     call to `Timex.today/0`.
     Validating one representation and executing another is the bug. We walk and
     execute the same tree.
  3. **Fail closed.** `eval_node/2` implements only the allowed node types. `alias`,
     `import`, `fn`, captures, computed modules and `apply/3` need no dedicated
     rule — they have no clause and fall to the catch-all, which rejects.
  4. **Modules resolve through `@mfa` only**, never Elixir's alias resolution.
     The module position must be a literal alias on the table.
  5. **Variables are data.** `@foo` reads from a bindings map; a value can never
     become code.

  ## Where the security guarantee lives

  `eval_node/2` (and its catch-all) is the **sole** security boundary. `safe_shape/1` is
  a cheap, deliberately permissive structural pre-check used at publish time for
  early author feedback — it is NOT a gate, and nothing that reaches `eval_node/2` may
  rely on it having run. Do not "optimise" by trusting `safe_shape/1` at runtime.

  ## Known limitations — anonymous functions

  `fn` and `&(...)` support is intentionally partial. None of these are security
  holes (a closure body is still interpreted through `eval_node`, so it can only
  run allowlisted operations), but they are gaps to close before this is
  considered complete:

    * **Only single-clause functions, arity 1 or 2.** Multi-clause functions
      (`fn 1 -> ...; _ -> ... end`) and arity > 2 are rejected. Params may use
      the same pattern grammar as `with` / `case` clauses — bare variables and
      `_`, literals, tuples, lists (including `[h | t]`), maps (subset match),
      and pins. A call whose argument does not match the pattern returns
      `{:error, _}` (there is no `FunctionClauseError` escape hatch).
    * **No function-reference captures.** `&String.upcase/1` is rejected; it must
      be written `&String.upcase(&1)` or `fn x -> String.upcase(x) end`.
    * **The node cap does not bound closure work.** `@max_nodes` limits AST size,
      but `Enum.map(list, fn ...)` runs the body once per element, so a small AST
      can do work proportional to the list length. Runtime cost is still bounded
      by the `isolated/1` heap and timeout caps — not by `@max_nodes`.

  ## `with` and `case` expressions

  `with pat <- expr, ... do body [else pat -> body ...] end` and
  `case expr do pat -> body ... end` are both supported. They are pure control
  flow — every clause rhs, body and else body is interpreted through `eval_node`,
  and patterns only *bind data* (the sole sub-evaluation is a pin `^x`, an
  allowlisted lookup), so they introduce no new reachability. Supported patterns:
  variables and `_`, literals and safe atoms, tuples, lists (including `[h | t]`),
  maps (subset match), and pins. Guards on a clause
  (`{:ok, x} when is_integer(x) -> ...`) are **not** supported and reject.
  A `case` with no matching clause rejects at runtime (there is no `CaseClauseError`
  escape hatch — we return `{:error, _}`).
  """

  # The complete set of callable functions, keyed `{alias, fun, arity}`.
  # Every entry must be pure, total, and cheap. Never add anything that evals
  # (`Code`/`EEx`), touches the OS (`System`/`File`/`:os`), reaches the `Repo`,
  # or can exhaust the atom table (`String.to_atom/1`).
  #
  # NOTE: `Timex.today/0` is mapped to `Date.utc_today/0` (UTC). If any real flow
  # depends on organisation-timezone semantics for `Timex.today()`, revisit this
  # during the Phase 0 corpus audit before enabling.
  @mfa %{
    # String
    {:String, :length, 1} => &String.length/1,
    {:String, :upcase, 1} => &String.upcase/1,
    {:String, :downcase, 1} => &String.downcase/1,
    {:String, :trim, 1} => &String.trim/1,
    {:String, :trim, 2} => &String.trim/2,
    {:String, :trim_leading, 2} => &String.trim_leading/2,
    {:String, :replace_leading, 3} => &String.replace_leading/3,
    {:String, :replace, 3} => &String.replace/3,
    {:String, :replace, 4} => &String.replace/4,
    {:String, :slice, 2} => &String.slice/2,
    {:String, :slice, 3} => &String.slice/3,
    {:String, :split, 2} => &String.split/2,
    {:String, :split, 3} => &String.split/3,
    {:String, :to_integer, 1} => &String.to_integer/1,
    {:String, :to_float, 1} => &String.to_float/1,
    {:String, :starts_with?, 2} => &String.starts_with?/2,
    {:String, :ends_with?, 2} => &String.ends_with?/2,
    {:String, :contains?, 2} => &String.contains?/2,
    {:String, :graphemes, 1} => &String.graphemes/1,
    # Decimal
    {:Decimal, :round, 2} => &Decimal.round/2,
    {:Decimal, :from_float, 1} => &Decimal.from_float/1,
    {:Decimal, :mult, 2} => &Decimal.mult/2,
    {:Decimal, :div, 2} => &Decimal.div/2,
    # Enum / List / Map
    {:Enum, :count, 1} => &Enum.count/1,
    {:Enum, :at, 2} => &Enum.at/2,
    {:Enum, :join, 1} => &Enum.join/1,
    {:Enum, :join, 2} => &Enum.join/2,
    # higher-order Enum functions. Safe because the predicate is one of our own
    # closures, whose body still only runs allowlisted operations.
    {:Enum, :find, 2} => &Enum.find/2,
    {:Enum, :any?, 2} => &Enum.any?/2,
    {:Enum, :all?, 2} => &Enum.all?/2,
    {:Enum, :filter, 2} => &Enum.filter/2,
    {:Enum, :reject, 2} => &Enum.reject/2,
    {:Enum, :map, 2} => &Enum.map/2,
    {:Enum, :into, 2} => &Enum.into/2,
    {:Enum, :into, 3} => &Enum.into/3,
    {:Enum, :with_index, 1} => &Enum.with_index/1,
    {:Enum, :with_index, 2} => &Enum.with_index/2,
    {:Enum, :group_by, 2} => &Enum.group_by/2,
    {:Enum, :at, 3} => &Enum.at/3,
    {:Enum, :slice, 2} => &Enum.slice/2,
    {:Enum, :find, 3} => &Enum.find/3,
    {:Enum, :sort_by, 2} => &Enum.sort_by/2,
    {:Enum, :sum, 1} => &Enum.sum/1,
    {:Enum, :max, 2} => &Enum.max/2,
    {:Enum, :max_by, 2} => &Enum.max_by/2,
    {:Enum, :map_join, 3} => &Enum.map_join/3,
    {:Enum, :take, 2} => &Enum.take/2,
    {:Enum, :reverse, 1} => &Enum.reverse/1,
    {:Enum, :random, 1} => &Enum.random/1,
    {:Enum, :take_random, 2} => &Enum.take_random/2,
    {:List, :first, 1} => &List.first/1,
    {:List, :last, 1} => &List.last/1,
    {:List, :wrap, 1} => &List.wrap/1,
    {:Map, :get, 2} => &Map.get/2,
    {:Map, :get, 3} => &Map.get/3,
    {:MapSet, :new, 1} => &MapSet.new/1,
    {:MapSet, :member?, 2} => &MapSet.member?/2,
    # Integer / Float / URI / Jason
    {:Integer, :to_string, 1} => &Integer.to_string/1,
    {:Float, :parse, 1} => &Float.parse/1,
    {:URI, :encode, 1} => &URI.encode/1,
    {:Jason, :encode!, 1} => &Jason.encode!/1,
    {:Jason, :decode!, 1} => &Jason.decode!/1,
    # Date / Time / DateTime / NaiveDateTime
    {:Date, :utc_today, 0} => &Date.utc_today/0,
    {:Date, :to_string, 1} => &Date.to_string/1,
    {:Date, :diff, 2} => &Date.diff/2,
    {:Date, :add, 2} => &Date.add/2,
    {:Date, :compare, 2} => &Date.compare/2,
    {:Date, :days_in_month, 1} => &Date.days_in_month/1,
    {:Date, :from_iso8601!, 1} => &Date.from_iso8601!/1,
    {:Date, :to_iso8601, 1} => &Date.to_iso8601/1,
    {:Time, :diff, 3} => &Time.diff/3,
    {:Time, :from_iso8601!, 1} => &Time.from_iso8601!/1,
    {:DateTime, :utc_now, 0} => &DateTime.utc_now/0,
    {:DateTime, :diff, 2} => &DateTime.diff/2,
    {:DateTime, :diff, 3} => &DateTime.diff/3,
    {:DateTime, :after?, 2} => &DateTime.after?/2,
    {:DateTime, :to_unix, 1} => &DateTime.to_unix/1,
    {:DateTime, :from_naive!, 2} => &DateTime.from_naive!/2,
    {:DateTime, :now!, 1} => &DateTime.now!/1,
    {:NaiveDateTime, :diff, 3} => &NaiveDateTime.diff/3,
    {:NaiveDateTime, :compare, 2} => &NaiveDateTime.compare/2,
    {:NaiveDateTime, :from_iso8601!, 1} => &NaiveDateTime.from_iso8601!/1,
    {:Calendar, :strftime, 2} => &Calendar.strftime/2,
    {:DateTime, :to_date, 1} => &DateTime.to_date/1,
    {:DateTime, :to_string, 1} => &DateTime.to_string/1,
    {:DateTime, :to_iso8601, 1} => &DateTime.to_iso8601/1,
    {:DateTime, :add, 3} => &DateTime.add/3,
    {:DateTime, :from_iso8601, 1} => &DateTime.from_iso8601/1,
    {:DateTime, :shift_zone!, 2} => &DateTime.shift_zone!/2,
    {:NaiveDateTime, :new!, 2} => &NaiveDateTime.new!/2,
    {:DateTime, :new!, 3} => &DateTime.new!/3,
    # Timex (today/0 kept as UTC per the note above)
    {:Timex, :today, 0} => &Date.utc_today/0,
    {:Timex, :today, 1} => &Timex.today/1,
    {:Timex, :now, 0} => &Timex.now/0,
    {:Timex, :now, 1} => &Timex.now/1,
    {:Timex, :diff, 3} => &Timex.diff/3,
    {:Timex, :compare, 2} => &Timex.compare/2,
    {:Timex, :compare, 3} => &Timex.compare/3,
    {:Timex, :to_unix, 1} => &Timex.to_unix/1,
    {:Timex, :to_date, 1} => &Timex.to_date/1,
    {:Timex, :format!, 2} => &Timex.format!/2,
    {:Timex, :shift, 2} => &Timex.shift/2,
    {:Timex, :parse!, 2} => &Timex.parse!/2,
    {:Timex, :parse!, 3} => &Timex.parse!/3,
    {:Timex, :format!, 3} => &Timex.format!/3,
    {:Timex, :month_name, 1} => &Timex.month_name/1,
    {:Timex, :to_datetime, 2} => &Timex.to_datetime/2,
    {[:Timex, :Timezone], :convert, 2} => &Timex.Timezone.convert/2,
    # Regex — the sigil compiles author-authored patterns; runtime is bounded by
    # the isolated-process timeout (mitigates catastrophic-backtracking / ReDoS).
    {:Regex, :match?, 2} => &Regex.match?/2,
    {:Regex, :run, 2} => &Regex.run/2,
    {:Regex, :run, 3} => &Regex.run/3,
    {:Regex, :replace, 3} => &Regex.replace/3,
    {:Regex, :replace, 4} => &Regex.replace/4,
    {:Regex, :scan, 2} => &Regex.scan/2,
    # Explicit Kernel operator forms, for the pipe idiom `x |> Kernel.>(0)` where a
    # bare operator cannot appear. Identical to the allowlisted operators.
    {:Kernel, :+, 2} => &Kernel.+/2,
    {:Kernel, :>, 2} => &Kernel.>/2,
    # Glific flow helper. send_template/2 is PURE: it builds a JSON template
    # descriptor string and does NOT send anything (the flow engine sends later).
    # Each entry maps to the actual function the author named (the per-NGO
    # Clients.* modules currently just delegate to Glific.send_template/2, but we
    # call the real function so any future org-specific logic is honoured), keyed
    # by full alias path for the multi-segment modules.
    {:Glific, :send_template, 2} => &Glific.send_template/2,
    {[:Glific, :Clients, :PehlayAkshar], :send_template, 2} =>
      &Glific.Clients.PehlayAkshar.send_template/2,
    {[:Glific, :Clients, :DigitalGreen], :send_template, 2} =>
      &Glific.Clients.DigitalGreen.send_template/2,
    {[:Glific, :Clients, :ArogyaWorld], :template, 2} => &Glific.Clients.ArogyaWorld.template/2,
    {[:Glific, :Clients, :ArogyaWorld], :template, 1} => &Glific.Clients.ArogyaWorld.template/1,
    {[:Glific, :Clients, :PehlayAkshar], :template, 2} => &Glific.Clients.PehlayAkshar.template/2,
    {[:Glific, :Clients, :Tap], :template, 2} => &Glific.Clients.Tap.template/2,
    {[:Glific, :Clients, :Tap], :template, 1} => &Glific.Clients.Tap.template/1,
    {[:Glific, :Templates], :template, 2} => &Glific.Templates.template/2
  }

  # Operators / Kernel functions callable bare, as `{name, arity}`. Kept as plain
  # atoms rather than captures: `and`/`or`/`<>` are macros, so `&Kernel.and/2` is
  # not a capturable remote function. Dispatch is via `kernel_call/2` below.
  @kernel [
    {:+, 2},
    {:-, 2},
    {:*, 2},
    {:/, 2},
    {:-, 1},
    {:rem, 2},
    {:div, 2},
    {:abs, 1},
    {:round, 1},
    {:trunc, 1},
    {:elem, 2},
    {:length, 1},
    {:==, 2},
    {:!=, 2},
    {:>, 2},
    {:<, 2},
    {:>=, 2},
    {:<=, 2},
    {:<>, 2},
    {:not, 1},
    {:and, 2},
    {:or, 2},
    {:===, 2},
    {:!==, 2},
    {:!, 1},
    {:in, 2},
    {:to_string, 1},
    {:inspect, 1},
    {:is_number, 1},
    {:is_binary, 1},
    {:is_integer, 1},
    {:is_nil, 1},
    {:max, 2},
    {:min, 2},
    {:then, 2},
    {:.., 2},
    {:..//, 3},
    {:hd, 1},
    {:is_map, 1}
  ]

  # Literal atoms that are safe to use as *values* — time units (for Date/Time/
  # DateTime/Timex diff & shift), comparison/ordering results, and a couple of
  # formatter/result flags. This is a curated positive list: module-name atoms
  # (`:os`, `:crypto`, `:rand`, `:erlang`, ...) are deliberately excluded, so a
  # bare atom can never name a module. A `:mod.fun(...)` call has no eval_node
  # clause and still rejects, but that is not the only sink: a module atom in a
  # struct's `__struct__`/`calendar` field reaches `value.calendar.fun(...)`
  # dispatch inside allowlisted Date/Calendar/Timex calls. Map keys are the one
  # atom position the bare-atom value gate does not cover, so `validate_key`/
  # `eval_key` reject module-naming keys and `__struct__` to close that route.
  @safe_atoms [
    :microsecond,
    :millisecond,
    :second,
    :seconds,
    :minute,
    :minutes,
    :hour,
    :hours,
    :day,
    :days,
    :week,
    :weeks,
    :month,
    :months,
    :year,
    :years,
    :lt,
    :gt,
    :eq,
    :asc,
    :desc,
    :ok,
    :error,
    :strftime,
    # Regex.run/replace capture options
    :all,
    :first,
    :all_but_first
  ]

  # Resource limits. An interpreter prevents RCE, not resource exhaustion:
  # `2*2*2*...` builds bignums, and Glific runs a single BEAM node shared with
  # Oban and the web server.
  @max_nodes 300
  @max_output 10_000
  @timeout_ms 100
  @max_heap_words 200_000

  @expr_regex ~r/<%=(.*?)%>/s

  @typedoc "Bindings for `@var` lookups, string- or atom-keyed."
  @type binding :: %{optional(atom() | String.t()) => any()}

  @typedoc "A compiled template segment: literal text or a validated AST."
  @type segment :: {:text, String.t()} | {:expr, Macro.t()}

  @doc """
  Validate a template without evaluating it. Used at publish time so a bad
  expression is caught at authoring, not on a live contact's message.
  """
  @spec validate(String.t()) :: :ok | {:error, String.t()}
  def validate(template) when is_binary(template) do
    case compile(template) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc """
  Compile a template at publish time into segments of literal text and validated
  ASTs. Parsing happens HERE, once, on staff-authored input — never at runtime on
  a live contact's message. Cache the result alongside the flow revision.
  """
  @spec compile(String.t()) :: {:ok, [segment()]} | {:error, String.t()}
  def compile(template) when is_binary(template) do
    template
    |> segments()
    |> Enum.reduce_while({:ok, []}, fn
      {:text, text}, {:ok, acc} ->
        {:cont, {:ok, [{:text, text} | acc]}}

      {:expr, src}, {:ok, acc} ->
        case checked_ast(src, false) do
          {:ok, ast} -> {:cont, {:ok, [{:expr, ast} | acc]}}
          {:error, _} = err -> {:halt, err}
        end
    end)
    |> case do
      {:ok, segs} -> {:ok, Enum.reverse(segs)}
      err -> err
    end
  end

  @doc """
  Render a template compiled by `compile/1`. Performs NO parsing, so
  attacker-controlled data can never reach the parser. This is the runtime entry
  point once call sites pass bindings instead of pre-substituting.
  """
  @spec render([segment()], binding()) :: {:ok, String.t()} | {:error, String.t()}
  def render(compiled, bindings) when is_list(compiled) do
    compiled
    |> Enum.reduce_while({:ok, []}, fn
      {:text, text}, {:ok, acc} ->
        {:cont, {:ok, [text | acc]}}

      {:expr, ast}, {:ok, acc} ->
        case isolated(fn -> to_output(eval_node(ast, bindings)) end) do
          {:ok, output} -> {:cont, {:ok, [output | acc]}}
          {:error, _} = err -> {:halt, err}
        end
    end)
    |> case do
      {:ok, parts} -> finish(parts)
      err -> err
    end
  end

  @doc """
  Evaluate a template, substituting `<%= ... %>` with the interpreted result.
  Returns the rendered string. Any rejection degrades to an error tuple; the
  caller decides how to surface it.

  ## Examples

      iex> Glific.Flows.Expression.eval("<%= 4 + 4 %>")
      {:ok, "8"}

      iex> Glific.Flows.Expression.eval("You earned <%= rem(7, 3) %> points")
      {:ok, "You earned 1 points"}

      iex> match?({:error, _}, Glific.Flows.Expression.eval("<%= System.get_env() %>"))
      true
  """
  @spec eval(String.t(), binding()) :: {:ok, String.t()} | {:error, String.t()}
  def eval(template, bindings \\ %{}) when is_binary(template) do
    template
    |> segments()
    |> Enum.reduce_while({:ok, []}, fn
      {:text, text}, {:ok, acc} ->
        {:cont, {:ok, [text | acc]}}

      {:expr, src}, {:ok, acc} ->
        case eval_expr(src, bindings) do
          {:ok, output} -> {:cont, {:ok, [output | acc]}}
          {:error, _} = err -> {:halt, err}
        end
    end)
    |> case do
      {:ok, parts} -> finish(parts)
      {:error, _} = err -> err
    end
  end

  @spec finish([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  defp finish(parts) do
    out = parts |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()

    if byte_size(out) > @max_output,
      do: {:error, "expression output too large"},
      else: {:ok, out}
  end

  # -- template splitting ---------------------------------------------------
  # Everything outside <%= %> is literal. We never parse prose.

  @spec segments(String.t()) :: [segment()]
  defp segments(template) do
    @expr_regex
    |> Regex.split(template, include_captures: true, trim: false)
    |> Enum.map(fn part ->
      case Regex.run(@expr_regex, part) do
        [^part, inner] -> {:expr, inner}
        _ -> {:text, part}
      end
    end)
  end

  # -- validation -----------------------------------------------------------

  # `atoms_only?` encodes the parse-time trust level, and the distinction is
  # load-bearing:
  #
  #   true  -- runtime parsing of already-substituted content. No identifiers
  #            survive substitution, so this cannot reject a legitimate
  #            expression, and it stops a hostile `@aaa.bbb` from growing the
  #            atom table (which the BEAM never GCs) on every inbound message.
  #   false -- publish-time parsing of staff-authored templates. Needed because
  #            NGO custom fields (@contact.fields.enrollment_status) are novel
  #            identifiers. Safe because publishing is human-paced and
  #            authenticated, so atom growth is bounded by the number of
  #            published expressions.
  @spec parse(String.t(), boolean()) :: {:ok, Macro.t()} | {:error, String.t()}
  defp parse(src, atoms_only?) do
    case Code.string_to_quoted(src, existing_atoms_only: atoms_only?) do
      {:ok, ast} -> {:ok, ast}
      {:error, _} -> {:error, "invalid expression syntax"}
    end
  rescue
    _ -> {:error, "invalid expression syntax"}
  end

  @spec check_size(Macro.t()) :: :ok | {:error, String.t()}
  defp check_size(ast) do
    {_, n} = Macro.prewalk(ast, 0, fn node, acc -> {node, acc + 1} end)
    if n > @max_nodes, do: {:error, "expression too complex"}, else: :ok
  end

  # Structural validation that mirrors eval_node/2's accepted node shapes exactly by
  # recursing top-down — never classifying a sub-node in isolation. Because it is
  # the structural twin of eval_node/2, `validate/1` cannot green-light anything eval_node/2
  # would reject: the two stay in lock-step and there is no publish-vs-runtime
  # drift. It cannot see runtime-only failures (division by zero, field access on
  # a non-map, unbound variable), which remain eval_node/2's responsibility.
  @spec safe_shape(Macro.t()) :: :ok | {:error, String.t()}
  defp safe_shape(ast), do: validate_ast(ast)

  @spec validate_ast(Macro.t()) :: :ok | {:error, String.t()}
  defp validate_ast(n)
       when is_integer(n) or is_float(n) or is_binary(n) or is_boolean(n) or is_nil(n),
       do: :ok

  defp validate_ast(n) when is_atom(n) do
    if n in @safe_atoms,
      do: :ok,
      else: {:error, "bare atom #{Glific.SafeLog.safe_inspect(n)}"}
  end

  defp validate_ast(l) when is_list(l), do: validate_all(l)

  defp validate_ast({:@, _, [{name, _, nil}]}) when is_atom(name), do: :ok

  defp validate_ast({name, _, nil}) when is_atom(name), do: :ok

  # remote call: only literal-alias modules on the @mfa table
  defp validate_ast({{:., _, [{:__aliases__, _, [m]}, f]}, _, args}) when is_list(args) do
    if Map.has_key?(@mfa, {m, f, length(args)}),
      do: validate_all(args),
      else: {:error, "#{m}.#{f}/#{length(args)}"}
  end

  # multi-segment module call (twin of the eval_node clause above)
  defp validate_ast({{:., _, [{:__aliases__, _, segments}, f]}, _, args})
       when is_list(segments) and length(segments) > 1 and is_list(args) do
    if Map.has_key?(@mfa, {segments, f, length(args)}),
      do: validate_all(args),
      else: {:error, "#{Enum.join(segments, ".")}.#{f}/#{length(args)}"}
  end

  # field access: inner must itself be a valid data expression (a var, @var or a
  # nested field chain) -- never a bare atom or module.
  defp validate_ast({{:., _, [inner, f]}, _, []}) when is_atom(f), do: validate_ast(inner)

  # bracket access foo[key] -> Access.get/2 (twin of the eval_node clause). The
  # bare `Access` atom only ever comes from bracket syntax; an explicit
  # Access.get(...) uses the __aliases__ form above and is not allowlisted.
  # Container and key are validated as ordinary data expressions.
  defp validate_ast({{:., _, [Access, :get]}, _, [container, key]}),
    do: validate_all([container, key])

  # control-flow forms — twins of the eval_node clauses, same order
  defp validate_ast({:if, _, [condition, branches]}) when is_list(branches) do
    with :ok <- validate_ast(condition),
         :ok <- validate_ast(Keyword.get(branches, :do)) do
      validate_ast(Keyword.get(branches, :else))
    end
  end

  defp validate_ast({:cond, _, [[{:do, clauses}]]}), do: validate_cond(clauses)

  # with — twin of the eval_node clause. Validates each clause's pattern + rhs,
  # then the do body and any else clauses.
  defp validate_ast({:with, _, clauses}) when is_list(clauses), do: validate_with(clauses)

  # case value do pat -> body ... end — twin of the eval_node clause.
  defp validate_ast({:case, _, [value, [{:do, clauses}]]}) when is_list(clauses) do
    with :ok <- validate_ast(value), do: validate_case(clauses)
  end

  defp validate_ast({:&&, _, [a, b]}), do: validate_all([a, b])
  defp validate_ast({:||, _, [a, b]}), do: validate_all([a, b])

  defp validate_ast({:|>, _, [left, right]}), do: validate_ast(inject_pipe(left, right))

  defp validate_ast({:__block__, _, stmts}), do: validate_block(stmts)

  defp validate_ast({:<<>>, _, parts}), do: validate_interp(parts)

  # literal regex sigil (twin of the eval_node clause; before the operator clause)
  defp validate_ast({:sigil_r, _, [{:<<>>, _, [pattern]}, _flags]}) when is_binary(pattern),
    do: :ok

  # calendar sigils ~T/~D/~N
  defp validate_ast({sigil, _, [{:<<>>, _, [str]}, _]})
       when sigil in [:sigil_T, :sigil_D, :sigil_N] and is_binary(str),
       do: :ok

  # ~s(...) string sigil — its first arg is the interpolation <<>>, validated
  # exactly like an ordinary interpolated string (the modifiers carry no
  # safety-relevant options; ~s only ever yields a binary).
  defp validate_ast({:sigil_s, _, [{:<<>>, _, parts}, _mods]}), do: validate_interp(parts)

  # map literal — validate non-atom keys and all values
  defp validate_ast({:%{}, _, pairs}) when is_list(pairs) do
    Enum.reduce_while(pairs, :ok, fn {k, v}, :ok ->
      with :ok <- validate_key(k),
           :ok <- validate_ast(v) do
        {:cont, :ok}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # single-clause fn — params share the `with`/`case` pattern grammar (bare vars,
  # literals, tuples, lists, maps, pins). Arity capped to match make_fun/3 at
  # runtime, so validate/1 cannot green-light a closure that eval_node/2 rejects.
  defp validate_ast({:fn, _, [{:->, _, [params, body]}]}) when is_list(params) do
    if length(params) in [1, 2] do
      with :ok <- validate_patterns(params), do: validate_ast(body)
    else
      {:error, "unsupported fn arity"}
    end
  end

  defp validate_ast({:&, _, [n]}) when is_integer(n), do: :ok

  # Twin of make_capture/3: only &1/&2 placeholders are supported. A
  # function-reference capture (&String.upcase/1) has no placeholder and yields 0.
  defp validate_ast({:&, _, [inner]}) do
    if max_placeholder(inner, 0) in [1, 2],
      do: validate_ast(inner),
      else: {:error, "unsupported capture"}
  end

  # computed alias — a capitalised trailing name on a variable, e.g.
  # `@contact.fields.Grade`, parses as an alias whose first segment is the
  # `@contact.fields` AST node (not an atom). It is a field reference, not a
  # module, so reinterpret it as the field-access chain the author meant. A real
  # bare module has an all-atom segment list and falls through to the clause below.
  defp validate_ast({:__aliases__, meta, [inner | segments]}) when not is_atom(inner),
    do: validate_ast(alias_to_field_access(inner, segments, meta))

  # bare module name used as a value, e.g. `String` on its own instead of
  # `String.upcase(x)` (twin of the eval_node clause). Rejected like before, but
  # with an author-actionable message instead of the opaque "__aliases__/N".
  defp validate_ast({:__aliases__, _, segments}) when is_list(segments),
    do: {:error, alias_as_value_error(segments)}

  # operators / Kernel calls on the @kernel table
  defp validate_ast({op, _, args}) when is_atom(op) and is_list(args) do
    if {op, length(args)} in @kernel,
      do: validate_all(args),
      else: {:error, "#{op}/#{length(args)}"}
  end

  # keyword-list pair (twin of the eval_node clause) — validate only the value
  defp validate_ast({key, value}) when is_atom(key), do: validate_ast(value)

  # generic 2-tuple literal (3+ element tuples parse as {:{}, _, [...]}).
  defp validate_ast({a, b}), do: validate_all([a, b])

  defp validate_ast(node), do: {:error, "disallowed expression: #{safe_desc(node)}"}

  defp validate_cond(clauses) do
    Enum.reduce_while(clauses, :ok, fn
      {:->, _, [[condition], body]}, :ok ->
        case validate_all([condition, body]) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end

      other, :ok ->
        {:halt, {:error, "disallowed cond clause #{safe_desc(other)}"}}
    end)
  end

  # Clauses are `pat -> body`. A guard (`pat when g -> body`) wraps the pattern in
  # `{:when, _, ...}`, which is not in the pattern grammar and rejects — same
  # behavior as `with`.
  defp validate_case(clauses) do
    Enum.reduce_while(clauses, :ok, fn
      {:->, _, [[pattern], body]}, :ok ->
        with :ok <- validate_pattern(pattern),
             :ok <- validate_ast(body) do
          {:cont, :ok}
        else
          {:error, _} = err -> {:halt, err}
        end

      other, :ok ->
        {:halt, {:error, "disallowed case clause #{safe_desc(other)}"}}
    end)
  end

  # -- with validation (twin of eval_with/pattern matching) -----------------

  defp validate_with(clauses) do
    {steps, last} = Enum.split(clauses, -1)

    case last do
      [do_else] when is_list(do_else) ->
        if Keyword.keyword?(do_else) and Keyword.has_key?(do_else, :do),
          do: validate_with_body(steps, do_else),
          else: {:error, "malformed with"}

      _ ->
        {:error, "malformed with"}
    end
  end

  defp validate_with_body(steps, do_else) do
    with :ok <- validate_with_steps(steps),
         :ok <- validate_ast(Keyword.fetch!(do_else, :do)) do
      validate_with_else(Keyword.get(do_else, :else))
    end
  end

  defp validate_with_steps(steps) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      case validate_with_step(step) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_with_step({arrow, _, [pattern, expr]}) when arrow in [:<-, :=] do
    with :ok <- validate_pattern(pattern), do: validate_ast(expr)
  end

  defp validate_with_step(expr), do: validate_ast(expr)

  defp validate_with_else(nil), do: :ok

  defp validate_with_else(clauses) when is_list(clauses) do
    Enum.reduce_while(clauses, :ok, fn
      {:->, _, [[pattern], body]}, :ok ->
        with :ok <- validate_pattern(pattern),
             :ok <- validate_ast(body) do
          {:cont, :ok}
        else
          {:error, _} = err -> {:halt, err}
        end

      other, :ok ->
        {:halt, {:error, "disallowed with else clause #{safe_desc(other)}"}}
    end)
  end

  defp validate_with_else(_), do: {:error, "malformed with else"}

  # Pattern grammar — the structural twin of match_pattern/3, same order.
  defp validate_pattern({:_, _, ctx}) when is_atom(ctx), do: :ok
  defp validate_pattern({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: :ok
  defp validate_pattern({:^, _, [var]}), do: validate_ast(var)
  defp validate_pattern({:{}, _, elems}) when is_list(elems), do: validate_patterns(elems)

  defp validate_pattern({:%{}, _, pairs}) when is_list(pairs) do
    Enum.reduce_while(pairs, :ok, fn {k, v_pattern}, :ok ->
      with :ok <- validate_key(k),
           :ok <- validate_pattern(v_pattern) do
        {:cont, :ok}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_pattern(literal)
       when is_integer(literal) or is_float(literal) or is_binary(literal) or
              is_boolean(literal) or is_nil(literal),
       do: :ok

  defp validate_pattern(atom) when is_atom(atom) do
    if atom in @safe_atoms,
      do: :ok,
      else: {:error, "bare atom #{Glific.SafeLog.safe_inspect(atom)}"}
  end

  defp validate_pattern({p1, p2}), do: validate_patterns([p1, p2])
  defp validate_pattern(list) when is_list(list), do: validate_list_pattern(list)
  defp validate_pattern(pattern), do: {:error, "unsupported pattern: #{safe_desc(pattern)}"}

  defp validate_list_pattern([{:|, _, [head, tail]}]), do: validate_patterns([head, tail])

  defp validate_list_pattern([pattern | rest]) do
    with :ok <- validate_pattern(pattern), do: validate_list_pattern(rest)
  end

  defp validate_list_pattern([]), do: :ok

  defp validate_patterns(patterns) do
    Enum.reduce_while(patterns, :ok, fn pattern, :ok ->
      case validate_pattern(pattern) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_block(stmts) do
    Enum.reduce_while(stmts, :ok, fn
      {:=, _, [{var, _, nil}, expr]}, :ok when is_atom(var) ->
        case validate_ast(expr) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end

      stmt, :ok ->
        case validate_ast(stmt) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end
    end)
  end

  defp validate_interp(parts) do
    Enum.reduce_while(parts, :ok, fn
      s, :ok when is_binary(s) ->
        {:cont, :ok}

      {:"::", _, [inner, _]}, :ok ->
        case validate_ast(unwrap_to_string(inner)) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end

      other, :ok ->
        {:halt, {:error, "disallowed interpolation #{safe_desc(other)}"}}
    end)
  end

  @spec validate_all([Macro.t()]) :: :ok | {:error, String.t()}
  defp validate_all(nodes) do
    Enum.reduce_while(nodes, :ok, fn node, :ok ->
      case validate_ast(node) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # atom map keys are inert labels; any other key is a normal expression.
  # Keys are the one atom position not covered by the bare-atom value gate, so
  # they are the sole way a module-naming atom could enter the value domain
  # (lifted back out with `Enum.map(m, fn {k, _} -> k end)`). Two primitives
  # follow: `%{__struct__: mod}` forges a struct whose protocol dispatch
  # (`to_string`, `Jason.encode!`, `Enum.*`) runs on an attacker-chosen module,
  # and `%{calendar: mod}` makes allowlisted Date/Calendar/Timex calls dispatch
  # `value.calendar.fun(...)` on one. Neither is itself a read — a concrete leak
  # needs a gadget module whose function matches the sink — but both hand an
  # author arbitrary-module dispatch past the `@mfa` gate, so close them at the
  # source: reject module-naming keys, and reject `__struct__` outright.
  defp validate_key(:__struct__), do: {:error, "__struct__ key is not allowed"}

  defp validate_key(k) when is_atom(k) do
    if module_atom?(k),
      do: {:error, "module atom key #{Glific.SafeLog.safe_inspect(k)} is not allowed"},
      else: :ok
  end

  defp validate_key(k), do: validate_ast(k)

  # -- evaluation -----------------------------------------------------------

  # Phase 1 path: content has already been through MessageVarParser, so all
  # @vars are literals and `existing_atoms_only: true` is both safe and lossless.
  # `to_output/1` runs inside `isolated/1` so a non-stringable result (e.g. a tuple
  # returned by a `with` whose clauses did not match) degrades to an error tuple
  # instead of raising out of a function specced to return {:ok, _} | {:error, _}.
  @spec eval_expr(String.t(), binding()) :: {:ok, String.t()} | {:error, String.t()}
  defp eval_expr(src, bindings) do
    with {:ok, ast} <- checked_ast(src, true) do
      isolated(fn -> to_output(eval_node(ast, bindings)) end)
    end
  end

  # These checks run outside `isolated/1`, so a malformed AST shape they did not
  # anticipate must still fail closed instead of raising out of eval/compile.
  @spec checked_ast(String.t(), boolean()) :: {:ok, Macro.t()} | {:error, String.t()}
  defp checked_ast(src, atoms_only?) do
    with {:ok, ast} <- parse(src, atoms_only?),
         :ok <- check_size(ast),
         :ok <- safe_shape(ast) do
      {:ok, ast}
    end
  rescue
    exception ->
      {:error, "unsupported expression (#{Glific.SafeLog.safe_inspect(exception.__struct__)})"}
  end

  # Bounded: an interpreter prevents RCE, not runaway CPU/memory.
  @spec isolated((-> any())) :: {:ok, any()} | {:error, String.t()}
  defp isolated(fun) do
    parent = self()
    ref = make_ref()

    {pid, mon} =
      :erlang.spawn_opt(
        fn ->
          result =
            try do
              {:ok, fun.()}
            catch
              {:reject, why} -> {:error, why}
              _, _ -> {:error, "expression failed"}
            end

          send(parent, {ref, result})
        end,
        [:monitor, max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
      )

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        {:error, "expression exceeded resource limits"}
    after
      @timeout_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        {:error, "expression timed out"}
    end
  end

  # literals
  defp eval_node(n, _)
       when is_integer(n) or is_float(n) or is_binary(n) or is_boolean(n) or is_nil(n),
       do: n

  defp eval_node(n, _) when is_atom(n) do
    if n in @safe_atoms, do: n, else: reject("bare atom #{Glific.SafeLog.safe_inspect(n)}")
  end

  defp eval_node(l, bindings) when is_list(l), do: Enum.map(l, &eval_node(&1, bindings))

  # EEx assign: @results -> bindings lookup. Data, never code.
  defp eval_node({:@, _, [{name, _, nil}]}, bindings) when is_atom(name),
    do: fetch(bindings, name)

  # bare var
  defp eval_node({name, _, nil}, bindings) when is_atom(name), do: fetch(bindings, name)

  # remote call: module MUST be a literal alias on the table. This is the only
  # path to a module, so alias/import/computed modules cannot reach one.
  defp eval_node({{:., _, [{:__aliases__, _, [m]}, f]}, _, args}, bindings) when is_list(args) do
    key = {m, f, length(args)}

    case Map.fetch(@mfa, key) do
      {:ok, fun} -> apply(fun, Enum.map(args, &eval_node(&1, bindings)))
      :error -> reject("#{m}.#{f}/#{length(args)}")
    end
  end

  # multi-segment module (e.g. Glific.Clients.PehlayAkshar) -- keyed by the literal
  # alias path. We concat nothing and never consult Elixir's alias table, so the
  # path is exactly what the author typed; the @mfa lookup is still the only gate.
  defp eval_node({{:., _, [{:__aliases__, _, segments}, f]}, _, args}, bindings)
       when is_list(segments) and length(segments) > 1 and is_list(args) do
    key = {segments, f, length(args)}

    case Map.fetch(@mfa, key) do
      {:ok, fun} -> apply(fun, Enum.map(args, &eval_node(&1, bindings)))
      :error -> reject("#{Enum.join(segments, ".")}.#{f}/#{length(args)}")
    end
  end

  # bracket access foo[key] -> Access.get/2, restricted to plain maps (and nil).
  # Both container and key are interpreted through the allowlist first, so a
  # hostile key can only be one of our own safe values. Only the literal `Access`
  # atom from bracket syntax reaches here -- never a module the author can call.
  defp eval_node({{:., _, [Access, :get]}, _, [container, key]}, bindings) do
    case eval_node(container, bindings) do
      m when is_map(m) and not is_struct(m) -> Access.get(m, eval_node(key, bindings))
      nil -> nil
      _ -> reject("bracket access on non-map")
    end
  end

  # field access on plain maps only -- never structs, never modules
  defp eval_node({{:., _, [inner, key]}, _, []}, bindings) when is_atom(key) do
    case eval_node(inner, bindings) do
      m when is_map(m) and not is_struct(m) -> map_get(m, key)
      _ -> reject("field access on non-map")
    end
  end

  # -- control-flow special forms (branching only; still non-Turing-complete) --

  # if cond, do: x, else: y   (else optional)
  defp eval_node({:if, _, [condition, branches]}, bindings) when is_list(branches) do
    if truthy?(eval_node(condition, bindings)),
      do: eval_node(Keyword.get(branches, :do), bindings),
      else: eval_node(Keyword.get(branches, :else), bindings)
  end

  # cond do c -> body ... end
  defp eval_node({:cond, _, [[{:do, clauses}]]}, bindings), do: eval_cond(clauses, bindings)

  # with pat <- expr, ... do body [else pat -> body ...] end
  # Pattern-matching control flow. Each `pat <- expr` evaluates expr and matches;
  # a non-match short-circuits to the else clauses, or returns the unmatched value
  # when there is no else. Patterns only bind data (the sole sub-evaluation is a
  # pin `^x`, an allowlisted lookup), so this stays within the security boundary.
  defp eval_node({:with, _, clauses}, bindings) when is_list(clauses) do
    {steps, do_else} = split_with(clauses)
    eval_with(steps, Keyword.fetch!(do_else, :do), Keyword.get(do_else, :else), bindings)
  end

  # case value do pat -> body ... end
  defp eval_node({:case, _, [value_expr, [{:do, clauses}]]}, bindings) do
    eval_case(clauses, eval_node(value_expr, bindings), bindings)
  end

  # short-circuit && / ||
  defp eval_node({:&&, _, [a, b]}, bindings) do
    va = eval_node(a, bindings)
    if truthy?(va), do: eval_node(b, bindings), else: va
  end

  defp eval_node({:||, _, [a, b]}, bindings) do
    va = eval_node(a, bindings)
    if truthy?(va), do: va, else: eval_node(b, bindings)
  end

  # pipe: a |> f(b)  ==  f(a, b). We rewrite the AST and interpret it -- never eval.
  defp eval_node({:|>, _, [left, right]}, bindings),
    do: eval_node(inject_pipe(left, right), bindings)

  # multi-statement block; `x = expr` binds x for later statements in the block.
  defp eval_node({:__block__, _, stmts}, bindings), do: eval_block(stmts, bindings)

  # string interpolation "a #{x} b"
  defp eval_node({:<<>>, _, parts}, bindings) do
    parts |> Enum.map(&interp_part(&1, bindings)) |> IO.iodata_to_binary()
  end

  # ~r/.../ literal regex sigil (no interpolation — an interpolated pattern has a
  # multi-part <<>> and falls through to the catch-all). Must precede the generic
  # operator clause, which would otherwise match {:sigil_r, _, args}.
  defp eval_node({:sigil_r, _, [{:<<>>, _, [pattern]}, flags]}, _bindings)
       when is_binary(pattern),
       do: Regex.compile!(pattern, List.to_string(flags))

  # literal calendar sigils ~T/~D/~N
  defp eval_node({sigil, _, [{:<<>>, _, [str]}, _]}, _bindings)
       when sigil in [:sigil_T, :sigil_D, :sigil_N] and is_binary(str),
       do: calendar_sigil_value(sigil, str)

  # ~s(...) string sigil — evaluate its interpolation <<>> exactly like an
  # ordinary interpolated string.
  defp eval_node({:sigil_s, _, [{:<<>>, _, parts}, _mods]}, bindings),
    do: eval_node({:<<>>, [], parts}, bindings)

  # map literal %{k => v, ...}. Atom keys are inert labels; other keys and all
  # values are interpreted through the allowlist.
  defp eval_node({:%{}, _, pairs}, bindings) when is_list(pairs) do
    Map.new(pairs, fn {k, v} -> {eval_key(k, bindings), eval_node(v, bindings)} end)
  end

  # single-clause anonymous function with simple (non-pattern) params. Produces a
  # real closure whose body is still interpreted through eval_node, so nothing
  # outside the allowlist can run inside it. Used by Enum.find/map/reject/then.
  # See "Known limitations — anonymous functions" in the @moduledoc for the
  # partial-support gaps (multi-clause, arity, function-ref captures, the
  # validate/runtime arity drift, and node-cap blindness).
  defp eval_node({:fn, _, [{:->, _, [params, body]}]}, bindings) when is_list(params) do
    build_closure(params, body, bindings)
  end

  # capture placeholder &1, &2, ...
  defp eval_node({:&, _, [n]}, bindings) when is_integer(n),
    do: Map.fetch!(bindings, {:capture, n})

  # anonymous-shorthand capture &(&1 > 3) -> a closure (function-ref captures like
  # &String.upcase/1 have no placeholder, hit make_capture(0, ...) and reject).
  defp eval_node({:&, _, [inner]}, bindings),
    do: make_capture(max_placeholder(inner, 0), inner, bindings)

  # computed alias — a capitalised trailing field/result name on a variable, e.g.
  # `@contact.fields.Grade` (twin of the validate_ast clause). Reinterpreted as
  # the field-access chain the author meant, so it resolves like any other var.
  defp eval_node({:__aliases__, meta, [inner | segments]}, bindings) when not is_atom(inner),
    do: eval_node(alias_to_field_access(inner, segments, meta), bindings)

  # bare module name used as a value (e.g. `String` on its own, not
  # `String.upcase(x)`). Still fail-closed; only the message is friendlier.
  defp eval_node({:__aliases__, _, segments}, _bindings) when is_list(segments),
    do: reject(alias_as_value_error(segments))

  # allowed operators / Kernel calls
  defp eval_node({op, _, args}, bindings) when is_atom(op) and is_list(args) do
    if {op, length(args)} in @kernel,
      do: kernel_call(op, Enum.map(args, &eval_node(&1, bindings))),
      else: reject("#{op}/#{length(args)}")
  end

  # FAIL-CLOSED CATCH-ALL. alias, import, fn, &capture, spawn, apply/3,
  # __block__, sigils, computed modules all land here. No rule needed.
  # keyword-list pair, e.g. `days: 1` in Timex.shift(d, days: 1). The key is an
  # inert atom label (it can never name a module or be called); the value is
  # interpreted through the allowlist like anything else.
  defp eval_node({key, value}, bindings) when is_atom(key), do: {key, eval_node(value, bindings)}

  # generic 2-tuple literal — twin of the validate_ast clause.
  defp eval_node({a, b}, bindings), do: {eval_node(a, bindings), eval_node(b, bindings)}

  defp eval_node(node, _), do: reject(safe_desc(node))

  # Explicit dispatch. Args are already evaluated (strict), so using the
  # non-short-circuit :erlang BIFs for and/or/not matches our semantics.
  defp kernel_call(:+, [a, b]), do: a + b
  defp kernel_call(:-, [a, b]), do: a - b
  defp kernel_call(:-, [a]), do: -a
  defp kernel_call(:*, [a, b]), do: a * b
  defp kernel_call(:/, [_, 0]), do: reject("division by zero")
  defp kernel_call(:/, [_, +0.0]), do: reject("division by zero")
  defp kernel_call(:/, [a, b]), do: a / b
  defp kernel_call(:rem, [_, 0]), do: reject("division by zero")
  defp kernel_call(:rem, [a, b]), do: rem(a, b)
  defp kernel_call(:div, [_, 0]), do: reject("division by zero")
  defp kernel_call(:div, [a, b]), do: div(a, b)
  defp kernel_call(:abs, [a]), do: abs(a)
  defp kernel_call(:round, [a]), do: round(a)
  defp kernel_call(:trunc, [a]), do: trunc(a)
  defp kernel_call(:elem, [a, b]), do: elem(a, b)
  defp kernel_call(:length, [a]), do: length(a)
  defp kernel_call(:==, [a, b]), do: a == b
  defp kernel_call(:!=, [a, b]), do: a != b
  defp kernel_call(:>, [a, b]), do: a > b
  defp kernel_call(:<, [a, b]), do: a < b
  defp kernel_call(:>=, [a, b]), do: a >= b
  defp kernel_call(:<=, [a, b]), do: a <= b
  defp kernel_call(:<>, [a, b]) when is_binary(a) and is_binary(b), do: a <> b
  defp kernel_call(:<>, _), do: reject("<> requires strings")
  defp kernel_call(:not, [a]), do: :erlang.not(a)
  defp kernel_call(:and, [a, b]), do: :erlang.and(a, b)
  defp kernel_call(:or, [a, b]), do: :erlang.or(a, b)
  defp kernel_call(:===, [a, b]), do: a === b
  defp kernel_call(:!==, [a, b]), do: a !== b
  defp kernel_call(:!, [a]), do: not truthy?(a)
  defp kernel_call(:in, [a, b]) when is_list(b), do: Enum.member?(b, a)
  defp kernel_call(:in, _), do: reject("in requires a list")
  defp kernel_call(:to_string, [a]), do: to_string(a)
  # Whitelisted expression function — the result is flow output, not a log line.
  # credo:disable-for-next-line GlificCredo.Checks.NoRawInspect
  defp kernel_call(:inspect, [a]), do: inspect(a)
  defp kernel_call(:is_number, [a]), do: is_number(a)
  defp kernel_call(:is_binary, [a]), do: is_binary(a)
  defp kernel_call(:is_integer, [a]), do: is_integer(a)
  defp kernel_call(:is_nil, [a]), do: is_nil(a)
  defp kernel_call(:max, [a, b]), do: max(a, b)
  defp kernel_call(:min, [a, b]), do: min(a, b)
  defp kernel_call(:then, [value, fun]) when is_function(fun, 1), do: fun.(value)
  defp kernel_call(:then, _), do: reject("then requires a function")
  defp kernel_call(:.., [a, b]), do: Range.new(a, b)
  defp kernel_call(:..//, [a, b, c]), do: Range.new(a, b, c)
  defp kernel_call(:hd, [a]) when is_list(a) and a != [], do: hd(a)
  defp kernel_call(:hd, _), do: reject("hd requires a non-empty list")
  defp kernel_call(:is_map, [a]), do: is_map(a)
  defp kernel_call(op, args), do: reject("#{op}/#{length(args)}")

  # -- anonymous-function closures ------------------------------------------

  defp build_closure(params, body, bindings), do: make_fun(params, body, bindings)

  # Patterns are matched at call time via match_pattern/3 — the same data-only
  # matcher `with` / `case` use. A non-matching argument surfaces as {:error, _}
  # via reject/1; there is no FunctionClauseError escape hatch.
  defp make_fun([p1], body, bindings),
    do: fn a1 -> apply_fun([p1], [a1], body, bindings) end

  defp make_fun([p1, p2], body, bindings),
    do: fn a1, a2 -> apply_fun([p1, p2], [a1, a2], body, bindings) end

  defp make_fun(_params, _body, _bindings), do: reject("unsupported fn arity")

  defp apply_fun(patterns, args, body, bindings) do
    case match_all(patterns, args, bindings) do
      {:ok, bound} -> eval_node(body, bound)
      :nomatch -> reject("fn parameter did not match")
    end
  end

  defp match_all([], [], bindings), do: {:ok, bindings}

  defp match_all([pattern | rest_p], [arg | rest_a], bindings) do
    case match_pattern(pattern, arg, bindings) do
      {:ok, bound} -> match_all(rest_p, rest_a, bound)
      :nomatch -> :nomatch
    end
  end

  defp max_placeholder({:&, _, [n]}, acc) when is_integer(n), do: max(n, acc)

  defp max_placeholder({_, _, args}, acc) when is_list(args),
    do: Enum.reduce(args, acc, &max_placeholder/2)

  defp max_placeholder(list, acc) when is_list(list),
    do: Enum.reduce(list, acc, &max_placeholder/2)

  defp max_placeholder({a, b}, acc), do: max_placeholder(b, max_placeholder(a, acc))
  defp max_placeholder(_other, acc), do: acc

  defp make_capture(1, inner, bindings),
    do: fn a1 -> eval_node(inner, Map.put(bindings, {:capture, 1}, a1)) end

  defp make_capture(2, inner, bindings),
    do: fn a1, a2 ->
      eval_node(inner, bindings |> Map.put({:capture, 1}, a1) |> Map.put({:capture, 2}, a2))
    end

  defp make_capture(_arity, _inner, _bindings), do: reject("unsupported capture")

  defp calendar_sigil_value(:sigil_T, s), do: Time.from_iso8601!(s)
  defp calendar_sigil_value(:sigil_D, s), do: Date.from_iso8601!(s)
  defp calendar_sigil_value(:sigil_N, s), do: NaiveDateTime.from_iso8601!(s)

  # Runtime twin of validate_key/1 — the eval_node/2 boundary must fail closed on
  # its own, never relying on safe_shape/1 having run (see the moduledoc).
  defp eval_key(:__struct__, _bindings), do: reject("__struct__ key is not allowed")

  defp eval_key(k, _bindings) when is_atom(k) do
    if module_atom?(k),
      do: reject("module atom key #{Glific.SafeLog.safe_inspect(k)} is not allowed"),
      else: k
  end

  defp eval_key(k, bindings), do: eval_node(k, bindings)

  # An Elixir module atom serialises as "Elixir.<Name>". No legitimate flow
  # expression names a module as a map key; a smuggled one is the only route an
  # arbitrary module reaches a value position past the bare-atom value gate.
  @spec module_atom?(atom()) :: boolean()
  defp module_atom?(atom), do: match?("Elixir." <> _, Atom.to_string(atom))

  # -- control-flow helpers -------------------------------------------------

  defp truthy?(false), do: false
  defp truthy?(nil), do: false
  defp truthy?(_), do: true

  defp eval_cond([], _bindings), do: reject("no cond clause matched")

  defp eval_cond([{:->, _, [[condition], body]} | rest], bindings) do
    if truthy?(eval_node(condition, bindings)),
      do: eval_node(body, bindings),
      else: eval_cond(rest, bindings)
  end

  defp eval_cond([other | _], _bindings), do: reject("disallowed cond clause #{safe_desc(other)}")

  # -- case evaluation ------------------------------------------------------
  # Reuses match_pattern/3 (the same data-only matcher `with` uses).
  defp eval_case([], _value, _bindings), do: reject("no case clause matched")

  defp eval_case([{:->, _, [[pattern], body]} | rest], value, bindings) do
    case match_pattern(pattern, value, bindings) do
      {:ok, bound} -> eval_node(body, bound)
      :nomatch -> eval_case(rest, value, bindings)
    end
  end

  defp eval_case([other | _], _value, _bindings),
    do: reject("disallowed case clause #{safe_desc(other)}")

  # -- with evaluation & pattern matching -----------------------------------

  # Split the trailing `[do: ..., else: ...]` keyword list off the match steps.
  defp split_with(clauses) do
    {steps, last} = Enum.split(clauses, -1)

    case last do
      [do_else] when is_list(do_else) ->
        if Keyword.keyword?(do_else) and Keyword.has_key?(do_else, :do),
          do: {steps, do_else},
          else: reject("malformed with")

      _ ->
        reject("malformed with")
    end
  end

  defp eval_with([], body, _else_clauses, bindings), do: eval_node(body, bindings)

  defp eval_with([{:<-, _, [pattern, expr]} | rest], body, else_clauses, bindings) do
    value = eval_node(expr, bindings)

    case match_pattern(pattern, value, bindings) do
      {:ok, bound} -> eval_with(rest, body, else_clauses, bound)
      :nomatch -> with_else(value, else_clauses, bindings)
    end
  end

  defp eval_with([{:=, _, [pattern, expr]} | rest], body, else_clauses, bindings) do
    value = eval_node(expr, bindings)

    case match_pattern(pattern, value, bindings) do
      {:ok, bound} -> eval_with(rest, body, else_clauses, bound)
      :nomatch -> reject("no match of right hand side value in with")
    end
  end

  defp eval_with([expr | rest], body, else_clauses, bindings) do
    _ = eval_node(expr, bindings)
    eval_with(rest, body, else_clauses, bindings)
  end

  # No else: a non-match returns the unmatched value. With else: route the value
  # through the else clauses like a case.
  defp with_else(value, nil, _bindings), do: value

  defp with_else(value, clauses, bindings) when is_list(clauses),
    do: eval_with_else(clauses, value, bindings)

  defp eval_with_else([], _value, _bindings), do: reject("no with else clause matched")

  defp eval_with_else([{:->, _, [[pattern], body]} | rest], value, bindings) do
    case match_pattern(pattern, value, bindings) do
      {:ok, bound} -> eval_node(body, bound)
      :nomatch -> eval_with_else(rest, value, bindings)
    end
  end

  defp eval_with_else([other | _], _value, _bindings),
    do: reject("disallowed with else clause #{safe_desc(other)}")

  # Returns {:ok, bindings} with any variables bound, or :nomatch. Only binds
  # data; the sole sub-evaluation is a pin (^x), an allowlisted lookup. Order is
  # the structural twin of validate_pattern/1.
  @spec match_pattern(Macro.t(), any(), binding()) :: {:ok, binding()} | :nomatch
  defp match_pattern({:_, _, ctx}, _value, bindings) when is_atom(ctx), do: {:ok, bindings}

  defp match_pattern({name, _, ctx}, value, bindings) when is_atom(name) and is_atom(ctx),
    do: {:ok, Map.put(bindings, name, value)}

  defp match_pattern({:^, _, [var]}, value, bindings) do
    if eval_node(var, bindings) === value, do: {:ok, bindings}, else: :nomatch
  end

  defp match_pattern({:{}, _, elems}, value, bindings) when is_list(elems) do
    if is_tuple(value) and tuple_size(value) == length(elems),
      do: match_sequence(elems, Tuple.to_list(value), bindings),
      else: :nomatch
  end

  defp match_pattern({:%{}, _, pairs}, value, bindings) when is_list(pairs) and is_map(value) do
    Enum.reduce_while(pairs, {:ok, bindings}, fn {k, v_pattern}, {:ok, acc} ->
      case Map.fetch(value, eval_key(k, acc)) do
        {:ok, v} ->
          case match_pattern(v_pattern, v, acc) do
            {:ok, acc2} -> {:cont, {:ok, acc2}}
            :nomatch -> {:halt, :nomatch}
          end

        :error ->
          {:halt, :nomatch}
      end
    end)
  end

  defp match_pattern({:%{}, _, _}, _value, _bindings), do: :nomatch

  defp match_pattern(literal, value, bindings)
       when is_integer(literal) or is_float(literal) or is_binary(literal) or
              is_boolean(literal) or is_nil(literal) do
    if literal === value, do: {:ok, bindings}, else: :nomatch
  end

  defp match_pattern(atom, value, bindings) when is_atom(atom) do
    if atom in @safe_atoms and atom === value, do: {:ok, bindings}, else: :nomatch
  end

  defp match_pattern({p1, p2}, value, bindings) do
    case value do
      {v1, v2} -> match_sequence([p1, p2], [v1, v2], bindings)
      _ -> :nomatch
    end
  end

  defp match_pattern(patterns, value, bindings) when is_list(patterns),
    do: match_list(patterns, value, bindings)

  defp match_pattern(pattern, _value, _bindings),
    do: reject("unsupported pattern: #{safe_desc(pattern)}")

  defp match_sequence([], [], bindings), do: {:ok, bindings}

  defp match_sequence([pattern | patterns], [value | values], bindings) do
    case match_pattern(pattern, value, bindings) do
      {:ok, bound} -> match_sequence(patterns, values, bound)
      :nomatch -> :nomatch
    end
  end

  defp match_sequence(_patterns, _values, _bindings), do: :nomatch

  defp match_list([{:|, _, [head_pattern, tail_pattern]}], value, bindings) do
    case value do
      [v | vs] ->
        case match_pattern(head_pattern, v, bindings) do
          {:ok, bound} -> match_pattern(tail_pattern, vs, bound)
          :nomatch -> :nomatch
        end

      _ ->
        :nomatch
    end
  end

  defp match_list([], [], bindings), do: {:ok, bindings}

  defp match_list([pattern | patterns], value, bindings) do
    case value do
      [v | vs] ->
        case match_pattern(pattern, v, bindings) do
          {:ok, bound} -> match_list(patterns, vs, bound)
          :nomatch -> :nomatch
        end

      _ ->
        :nomatch
    end
  end

  defp match_list(_patterns, _value, _bindings), do: :nomatch

  defp inject_pipe(left, {call, meta, args}) when is_list(args), do: {call, meta, [left | args]}
  defp inject_pipe(left, {call, meta, nil}), do: {call, meta, [left]}

  defp eval_block(stmts, bindings) do
    {value, _binds} =
      Enum.reduce(stmts, {nil, bindings}, fn
        {:=, _, [{var, _, nil}, expr]}, {_last, binds} when is_atom(var) ->
          value = eval_node(expr, binds)
          {value, Map.put(binds, var, value)}

        stmt, {_last, binds} ->
          {eval_node(stmt, binds), binds}
      end)

    value
  end

  defp interp_part(s, _bindings) when is_binary(s), do: s

  defp interp_part({:"::", _, [inner, _]}, bindings),
    do: to_string(eval_node(unwrap_to_string(inner), bindings))

  defp unwrap_to_string({{:., _, [_mod, :to_string]}, _, [expr]}), do: expr
  defp unwrap_to_string(other), do: other

  # An unbound or nil variable evaluates to nil (falsy), matching flow semantics
  # where a missing @var is empty. This is what makes the common `@x || "default"`
  # idiom work instead of erroring.
  @spec fetch(binding(), atom()) :: any()
  defp fetch(b, name), do: map_get(b, name)

  # bindings arrive with string keys from MessageVarParser, atom keys elsewhere
  defp map_get(m, key) when is_map(m) do
    case Map.fetch(m, key) do
      {:ok, v} -> v
      :error -> Map.get(m, to_string(key))
    end
  end

  @spec reject(String.t()) :: no_return()
  defp reject(why), do: throw({:reject, why})

  defp to_output(%Date{} = d), do: Date.to_string(d)
  defp to_output(v) when is_binary(v), do: v
  defp to_output(v), do: to_string(v)

  @spec safe_desc(Macro.t()) :: String.t()
  defp safe_desc(node) do
    node |> Macro.to_string() |> String.slice(0, 60)
  rescue
    _ -> "unsupported construct"
  end

  # `segments` are usually atoms (`String`, `Foo.Bar`), but a computed alias such
  # as `@contact.fields.Grade` (a capitalised trailing name) carries a non-atom
  # first segment — an AST node, not something `to_string/1` can render. Stringify
  # each segment defensively so this never raises out of validate_ast/eval_node.
  @spec alias_as_value_error([Macro.t()]) :: String.t()
  defp alias_as_value_error(segments) do
    path = Enum.map_join(segments, ".", &alias_segment/1)
    "module #{path} used as a value; call it as #{path}.function(...)"
  end

  @spec alias_segment(Macro.t()) :: String.t()
  defp alias_segment(segment) when is_atom(segment), do: Atom.to_string(segment)
  defp alias_segment(segment), do: safe_desc(segment)

  # Fold a computed alias's segments onto its inner expression as nested field
  # access: `@contact.fields` + [:Grade] -> `@contact.fields.Grade`. The result is
  # an ordinary field-access node, gated exactly like any other (maps only, keys
  # are data), so this adds no reachability — it only stops a capitalised field
  # name from being misread as a module.
  @spec alias_to_field_access(Macro.t(), [atom()], keyword()) :: Macro.t()
  defp alias_to_field_access(inner, segments, meta) do
    Enum.reduce(segments, inner, fn segment, acc -> {{:., meta, [acc, segment]}, meta, []} end)
  end
end
