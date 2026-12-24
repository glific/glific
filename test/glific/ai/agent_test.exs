defmodule Glific.AI.AgentTest do
  use Glific.DataCase

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias FunWithFlags.Store.Cache

  alias Glific.{
    AI.Agent,
    AI.Conversation,
    AI.Event,
    AI.Message,
    AI.Tools,
    FakeProvider,
    Fixtures,
    Repo
  }

  defp set_limits(limits) do
    original = Application.get_env(:glific, Agent, [])
    Application.put_env(:glific, Agent, Keyword.merge(original, limits))
    on_exit(fn -> Application.put_env(:glific, Agent, original) end)
  end

  defp ask(question, user, conversation \\ nil) do
    conversation =
      conversation ||
        %Conversation{}
        |> Conversation.changeset(%{user_id: user.id, organization_id: user.organization_id})
        |> Repo.insert!()

    request =
      %Message{}
      |> Message.changeset(%{
        conversation_id: conversation.id,
        user_id: user.id,
        organization_id: user.organization_id,
        skill: "knowledge",
        status: :running
      })
      |> Repo.insert!()

    %Event{}
    |> Event.changeset(%{
      message_id: request.id,
      conversation_id: conversation.id,
      organization_id: user.organization_id,
      step: 1,
      type: :user,
      content: question
    })
    |> Repo.insert!()

    {conversation, request}
  end

  setup do
    original = Application.get_env(:glific, Glific.AI, [])
    Application.put_env(:glific, Glific.AI, Keyword.merge(original, FakeProvider.start()))

    on_exit(fn ->
      FakeProvider.stop()
      Application.put_env(:glific, Glific.AI, original)
    end)

    # AI.generate/3 checks the flag on every call, and FunWithFlags state is
    # global, so set it here rather than inheriting whatever ran before.
    FunWithFlags.enable(:glific_ai_enabled, for_actor: %{organization_id: 1})

    # The flag row is rolled back with the transaction, but its ETS cache is not,
    # so a later test that expects the flag off would read a stale true. Only the
    # cache is flushed here: `on_exit` runs after the sandbox connection is
    # checked in, so it cannot touch the database.
    on_exit(fn ->
      Sandbox.checkout(Glific.Repo)
      FunWithFlags.disable(:glific_ai_enabled, for_actor: %{organization_id: 1})
      Cache.flush()
    end)

    Fixtures.flow_fixture(%{organization_id: 1, name: "Registration flow"})
    %{user: Fixtures.user_fixture(%{organization_id: 1})}
  end

  defp last_request, do: FakeProvider.seen() |> List.last() |> Jason.decode!()

  test "the model can read data before answering, and every step is recorded", %{user: user} do
    FakeProvider.script([
      FakeProvider.tool_use("list_flows", %{"name" => "Reg"}),
      FakeProvider.answer("You have one flow called Registration flow.")
    ])

    {_conversation, request} = ask("what flows do I have?", user)

    assert {:ok, answer, _meta} = Agent.run(request, user, skill: "knowledge")
    assert answer =~ "Registration flow"

    assert [
             {1, :user, _},
             {2, :tool_call, "list_flows"},
             {3, :tool_result, nil},
             {4, :assistant, _}
           ] =
             Event
             |> where([e], e.message_id == ^request.id)
             |> order_by([e], asc: e.step)
             |> select([e], {e.step, e.type, e.content})
             |> Repo.all()

    # The tool actually ran: its output is on the tool_result event.
    result = Repo.one(from(e in Event, where: e.type == :tool_result, select: e.data))
    assert result["output"] =~ "Registration flow"
  end

  test "several tools asked for at once all run, with unique ordered steps", %{user: user} do
    FakeProvider.script([
      FakeProvider.tool_uses([
        {"list_flows", %{}},
        {"list_templates", %{}},
        {"list_reference", %{"kind" => "tags"}}
      ]),
      FakeProvider.answer("Here is what I found.")
    ])

    {_conversation, request} = ask("tell me everything", user)

    assert {:ok, _, _meta} = Agent.run(request, user, skill: "knowledge")

    events =
      Event
      |> where([e], e.message_id == ^request.id)
      |> order_by([e], asc: e.step)
      |> select([e], {e.step, e.type, e.content})
      |> Repo.all()

    # 1 question + three tool round trips (two events each) + the answer.
    assert [
             {1, :user, _},
             {2, :tool_call, "list_flows"},
             {3, :tool_result, nil},
             {4, :tool_call, "list_templates"},
             {5, :tool_result, nil},
             {6, :tool_call, "list_reference"},
             {7, :tool_result, nil},
             {8, :assistant, "Here is what I found."}
           ] = events

    steps = Enum.map(events, &elem(&1, 0))
    assert steps == Enum.uniq(steps)
  end

  test "an empty completion is a failure, not a blank answer", %{user: user} do
    FakeProvider.script([FakeProvider.answer("")])

    {_conversation, request} = ask("why did my flow stop?", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
    assert reason =~ "could not put together an answer"

    request = Repo.reload!(request)
    assert request.status == :failed
  end

  test "a completion that is only an empty object is also a failure", %{user: user} do
    FakeProvider.script([FakeProvider.answer("{}")])

    {_conversation, request} = ask("pull all flows", user)

    assert {:error, _reason} = Agent.run(request, user, skill: "knowledge")
    assert Repo.reload!(request).status == :failed
  end

  test "a search followed by a blank completion fails rather than answering with links alone",
       %{user: user} do
    Glific.Docs.warm()

    for blank <- ["", "{}", "[]", "null"] do
      FakeProvider.script([
        FakeProvider.tool_use("search_documentation", %{"query" => "google sheet not syncing"}),
        FakeProvider.answer(blank)
      ])

      {_conversation, request} = ask("why is my sheet not syncing?", user)

      assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
      assert reason =~ "could not put together an answer"
      assert Repo.reload!(request).status == :failed
    end
  end

  test "the pages a search returned are linked under the answer", %{user: user} do
    Glific.Docs.warm()

    FakeProvider.script([
      FakeProvider.tool_use("search_documentation", %{"query" => "google sheet not syncing"}),
      FakeProvider.answer("Check the sync status on the sheet.")
    ])

    {_conversation, request} = ask("why is my sheet not syncing?", user)

    assert {:ok, answer, _meta} = Agent.run(request, user, skill: "knowledge")

    assert answer =~ "Check the sync status on the sheet."

    links =
      ~r/📖 \[([^\]]+)\]\((https?:[^)]+)\)/
      |> Regex.scan(answer)
      |> Enum.map(fn [_whole, title, url] -> {title, url} end)

    searched =
      Event
      |> where([e], e.message_id == ^request.id and e.type == :tool_result)
      |> Repo.one()
      |> Map.fetch!(:data)
      |> Map.fetch!("output")
      |> Jason.decode!()

    expected =
      searched
      |> Enum.flat_map(fn section ->
        case Glific.Docs.source(section["section"]) do
          nil -> []
          url -> [{section["title"], url}]
        end
      end)
      |> Enum.uniq_by(fn {_title, url} -> url end)
      |> Enum.take(length(links))

    assert links != []
    assert links == expected

    stored =
      Event
      |> where([e], e.message_id == ^request.id and e.type == :assistant)
      |> Repo.one()

    assert stored.content == answer
  end

  test "an answer with no documentation search carries no links", %{user: user} do
    FakeProvider.script([FakeProvider.answer("Glific questions are what I can help with.")])

    {_conversation, request} = ask("what is the weather?", user)

    assert {:ok, answer, _meta} = Agent.run(request, user, skill: "knowledge")
    refute answer =~ "📖"
  end

  test "cost and outcome are recorded on the request", %{user: user} do
    FakeProvider.script([FakeProvider.answer("a short answer")])

    {_conversation, request} = ask("hello", user)
    assert {:ok, _, _meta} = Agent.run(request, user, skill: "knowledge")

    request = Repo.reload!(request)
    assert request.status == :succeeded
    assert request.input_tokens == 10
    assert request.output_tokens == 5
    # Cost comes from req_llm's own per-model pricing, so assert it was recorded
    # rather than pinning a number that changes when pricing does.
    assert Decimal.gt?(request.cost, 0)
    assert request.model
  end

  test "a follow-up carries the earlier exchange", %{user: user} do
    FakeProvider.script([FakeProvider.answer("An HSM is a template message.")])

    {conversation, first} = ask("what is an HSM?", user)
    assert {:ok, _, _meta} = Agent.run(first, user, skill: "knowledge")

    FakeProvider.script([FakeProvider.answer("You send one from a flow.")])
    {_, second} = ask("how do I send one?", user, conversation)
    assert {:ok, _, _meta} = Agent.run(second, user, skill: "knowledge")

    sent = last_request()

    # Anthropic carries the system prompt out of band, so it is not a message.
    assert is_binary(sent["system"])

    assert Enum.map(sent["messages"], & &1["role"]) == ["user", "assistant", "user"]

    assert Enum.map(sent["messages"], & &1["content"]) == [
             "what is an HSM?",
             "An HSM is a template message.",
             "how do I send one?"
           ]
  end

  test "an odd step ceiling stops the run instead of spinning", %{user: user} do
    set_limits(max_run_steps: 5, max_run_duration_ms: 5_000)

    FakeProvider.always(
      FakeProvider.tool_uses([
        {"list_flows", %{}},
        {"list_templates", %{}},
        {"list_reference", %{"kind" => "tags"}}
      ])
    )

    {_conversation, request} = ask("tell me everything", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
    assert reason =~ "limit of 5 steps"
  end

  test "a turn cannot spend more steps than the budget has left", %{user: user} do
    # Two steps per call and a budget of four, so only two of the three asked
    # for may run. Without a reservation the whole turn would start and spend
    # six.
    set_limits(max_run_steps: 4)

    FakeProvider.always(
      FakeProvider.tool_uses([
        {"list_flows", %{}},
        {"list_templates", %{}},
        {"list_reference", %{"kind" => "tags"}}
      ])
    )

    {_conversation, request} = ask("tell me everything", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
    assert reason =~ "limit of 4 steps"

    spent =
      Event
      |> where([e], e.message_id == ^request.id and e.type in [:tool_call, :tool_result])
      |> Repo.aggregate(:count)

    assert spent == 4
  end

  test "a tool whose task dies is recorded, and not reported as a timeout", %{user: user} do
    FakeProvider.script([
      FakeProvider.tool_use("list_flows", %{}),
      FakeProvider.answer("done")
    ])

    {_conversation, request} = ask("what flows do I have?", user)

    assert {:ok, _, _meta} = Agent.run(request, user, skill: "knowledge")

    # Every call has a terminal result, whatever happened to the task that ran
    # it, so the trail never shows a call with no outcome.
    calls =
      Event
      |> where([e], e.message_id == ^request.id and e.type == :tool_call)
      |> select([e], e.tool_call_id)
      |> Repo.all()

    results =
      Event
      |> where([e], e.message_id == ^request.id and e.type == :tool_result)
      |> select([e], e.tool_call_id)
      |> Repo.all()

    assert Enum.sort(calls) == Enum.sort(results)
  end

  test "a model that keeps calling tools is stopped by the step limit", %{user: user} do
    FakeProvider.always(FakeProvider.tool_use("list_flows"))
    set_limits(max_run_steps: 6)

    {_conversation, request} = ask("loop forever", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
    assert reason =~ "limit of 6 steps"

    request = Repo.reload!(request)
    assert request.status == :failed
    assert request.error =~ "6 steps"

    # Exactly the budget that was set: two events per tool call, three calls.
    spent =
      Event
      |> where([e], e.message_id == ^request.id and e.type in [:tool_call, :tool_result])
      |> Repo.aggregate(:count)

    assert spent == 6
  end

  test "a run is stopped by the cost ceiling", %{user: user} do
    FakeProvider.always(FakeProvider.tool_use("list_flows"))
    # A real call costs fractions of a cent, so the ceiling is set below one call
    # rather than inventing an implausible price.
    set_limits(max_run_cost_usd: "0.00001", max_run_steps: 50)

    {_conversation, request} = ask("expensive question", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
    assert reason =~ "cost ceiling"

    assert Repo.reload!(request).status == :failed
  end

  test "a reply with no text is a failed run, not a blank answer", %{user: user} do
    FakeProvider.script([
      Map.merge(FakeProvider.answer(""), %{"content" => [], "stop_reason" => "max_tokens"})
    ])

    {_conversation, request} = ask("a question", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")
    assert reason =~ "no answer"
    assert Repo.reload!(request).status == :failed
  end

  test "a provider failure is recorded, with the question still on record", %{user: user} do
    FakeProvider.stop()

    {_conversation, request} = ask("a question", user)

    assert {:error, reason} = Agent.run(request, user, skill: "knowledge")

    # The adapter never passes provider detail outward, so the recorded reason is
    # the generic one; what actually failed is logged instead.
    assert reason == "The AI provider could not complete the request"

    request = Repo.reload!(request)
    assert request.status == :failed
    assert request.error == "The AI provider could not complete the request"

    assert [%Event{type: :user, content: "a question"}] =
             Event |> where([e], e.message_id == ^request.id) |> Repo.all()
  end

  test "a tool error is handed to the model rather than ending the run", %{user: user} do
    FakeProvider.script([
      FakeProvider.tool_use("get_flow", %{"flow_id" => 999_999}),
      FakeProvider.answer("There is no flow with that id.")
    ])

    {_conversation, request} = ask("describe flow 999999", user)

    assert {:ok, answer, _meta} = Agent.run(request, user, skill: "knowledge")
    assert answer =~ "no flow"

    result = Repo.one(from(e in Event, where: e.type == :tool_result, select: e.data))
    assert result["output"] =~ "No flow with id 999999"
    assert Repo.reload!(request).status == :succeeded
  end

  test "every tool the agent offers is one the gateway can run" do
    for spec <- Tools.all(), do: assert({:ok, {_module, ^spec}} = Tools.fetch(spec.name))
  end
end
