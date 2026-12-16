defmodule Glific.LlmCalls do
  @moduledoc """
  Records the Kaapi LLM calls made from flow nodes.
  """

  import Ecto.Query

  alias Glific.{
    Contacts.Contact,
    Contacts.TermSearch,
    Flows.Webhooks.FilesearchGpt,
    LlmCalls.LlmCall,
    Repo
  }

  @max_limit 25

  @doc "Create an LLM call record"
  @spec create_llm_call(map()) :: {:ok, LlmCall.t()} | {:error, Ecto.Changeset.t()}
  def create_llm_call(attrs) do
    %LlmCall{}
    |> LlmCall.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Update an LLM call record"
  @spec update_llm_call(LlmCall.t(), map()) :: {:ok, LlmCall.t()} | {:error, Ecto.Changeset.t()}
  def update_llm_call(llm_call, attrs) do
    llm_call
    |> LlmCall.changeset(attrs)
    |> Repo.update()
  end

  @doc "Mark a call that was never acknowledged by Kaapi as failed, unless its callback already completed it."
  @spec fail_pending_llm_call(LlmCall.t(), String.t()) ::
          {:ok, LlmCall.t() | nil} | {:error, :not_found | Ecto.Changeset.t()}
  def fail_pending_llm_call(llm_call, error) do
    LlmCall
    |> where([l], l.id == ^llm_call.id)
    |> complete_pending_llm_call(fn _ -> %{success: false, error: error} end)
  end

  # The row is locked so a callback and a dispatch failure (or two copies of one callback)
  # can't both complete it: whoever comes second sees it completed and leaves it alone.
  @spec complete_pending_llm_call(Ecto.Query.t(), (LlmCall.t() -> map())) ::
          {:ok, LlmCall.t() | nil} | {:error, :not_found | Ecto.Changeset.t()}
  defp complete_pending_llm_call(query, attrs_fun) do
    Repo.transaction(fn ->
      case query |> lock("FOR UPDATE") |> Repo.one() do
        nil ->
          Repo.rollback(:not_found)

        %LlmCall{success: nil} = llm_call ->
          case update_llm_call(llm_call, attrs_fun.(llm_call)) do
            {:ok, updated} -> updated
            {:error, changeset} -> Repo.rollback(changeset)
          end

        _completed ->
          nil
      end
    end)
  end

  @doc """
  Complete the LLM call row inserted at send from the raw Kaapi callback `result` and its parsed
  `response`. A callback without an `llm_call_id` is ignored, as is a duplicate callback for an
  already completed row; one that matches no row is logged.
  """
  @spec update_llm_call_from_callback(non_neg_integer(), map(), map()) ::
          {:ok, LlmCall.t() | nil} | {:error, Ecto.Changeset.t()}
  def update_llm_call_from_callback(organization_id, result, %{"llm_call_id" => id} = response)
      when not is_nil(id) do
    LlmCall
    |> where([l], l.id == ^id and l.organization_id == ^organization_id)
    |> where([l], l.contact_id == ^response["contact_id"])
    |> complete_pending_llm_call(&callback_attrs(result, &1))
    |> case do
      {:error, :not_found} ->
        Glific.log_error(
          "LLM call callback matched no row: org_id=#{organization_id} llm_call_id=#{id} contact_id=#{response["contact_id"]}"
        )

        {:ok, nil}

      completed ->
        completed
    end
  end

  def update_llm_call_from_callback(_organization_id, _result, _response), do: {:ok, nil}

  @spec callback_attrs(map(), LlmCall.t()) :: map()
  defp callback_attrs(result, llm_call) do
    llm_response = get_in(result, ["data", "response"]) || %{}
    guardrail = guardrail_metadata(result)
    output = text_output(llm_response["output"])
    input = llm_call.input_from_user || guardrail.input_from_user

    %{
      success: result["success"],
      error: result["error"],
      provider_response_id: llm_response["provider_response_id"],
      conversation_id: llm_response["conversation_id"] || llm_call.conversation_id,
      provider: llm_response["provider"],
      model: llm_response["model"],
      input_from_user: input,
      input_to_llm: guardrail.input_to_llm || input,
      output_from_llm: guardrail.output_from_llm || output,
      output_to_user: guardrail.output_to_user || output,
      input_guardrail: guardrail.input_guardrail,
      output_guardrail: guardrail.output_guardrail,
      input_guardrail_triggered: triggered?(guardrail.input_guardrail),
      output_guardrail_triggered: triggered?(guardrail.output_guardrail),
      tokens: get_in(result, ["data", "usage"]),
      latency: latency(llm_call.inserted_at)
    }
  end

  @spec triggered?(list() | nil) :: boolean()
  defp triggered?(validators) when is_list(validators),
    do: Enum.any?(validators, &(&1["outcome"] == "FAIL"))

  defp triggered?(_validators), do: false

  @spec latency(DateTime.t()) :: non_neg_integer()
  defp latency(sent_at), do: DateTime.diff(DateTime.utc_now(), sent_at, :millisecond)

  @doc """
  The monitor's threads for an assistant, most recently active first: calls grouped by
  `conversation_id`, each with its latest 25 calls oldest first. A thread is listed when any of
  its calls matches the filter, and then shows all its calls. A call with no conversation id is a
  thread of its own.
  """
  @spec list_llm_call_threads(map()) :: [map()]
  def list_llm_call_threads(args) do
    matching_keys =
      args
      |> filtered_query()
      |> select([l], fragment("coalesce(?, ?::text)", l.conversation_id, l.id))

    query =
      args
      |> visible_query()
      |> where(
        [l],
        fragment("coalesce(?, ?::text)", l.conversation_id, l.id) in subquery(matching_keys)
      )

    threads =
      query
      |> group_by([l], fragment("coalesce(?, ?::text)", l.conversation_id, l.id))
      |> select([l], %{
        key: fragment("coalesce(?, ?::text)", l.conversation_id, l.id),
        conversation_id: max(l.conversation_id),
        last_message_at: max(l.inserted_at),
        messages_count: count(l.id),
        guardrail_triggered_count:
          filter(count(l.id), l.input_guardrail_triggered or l.output_guardrail_triggered),
        latency_avg: fragment("round(avg(?))::integer", l.latency)
      })
      |> order_by([l],
        desc: max(l.inserted_at),
        desc: fragment("coalesce(?, ?::text)", l.conversation_id, l.id)
      )
      |> paginate(args)
      |> Repo.all()

    keys = Enum.map(threads, & &1.key)

    latest_calls =
      query
      |> where([l], fragment("coalesce(?, ?::text)", l.conversation_id, l.id) in ^keys)
      |> windows([l],
        thread: [
          partition_by: fragment("coalesce(?, ?::text)", l.conversation_id, l.id),
          order_by: [desc: l.inserted_at, desc: l.id]
        ]
      )
      |> select([l], %{id: l.id, rank: over(row_number(), :thread)})

    messages =
      LlmCall
      |> join(:inner, [l], r in subquery(latest_calls),
        on: r.id == l.id and r.rank <= ^@max_limit
      )
      |> order_by([l], asc: l.inserted_at, asc: l.id)
      |> preload([:contact, :assistant_config_version])
      |> Repo.all()
      |> Enum.group_by(&(&1.conversation_id || to_string(&1.id)))

    Enum.map(threads, fn thread ->
      calls = Map.get(messages, thread.key, [])

      thread
      |> Map.delete(:key)
      |> Map.merge(%{
        messages: calls,
        contact: calls |> List.first() |> then(&(&1 && &1.contact)),
        assistant_config_version:
          calls |> List.last() |> then(&(&1 && &1.assistant_config_version))
      })
    end)
  end

  @doc "The monitor's calls for an assistant, newest first."
  @spec list_llm_calls(map()) :: [LlmCall.t()]
  def list_llm_calls(args) do
    args
    |> filtered_query()
    |> order_by([l], desc: l.inserted_at, desc: l.id)
    |> paginate(args)
    |> Repo.all()
  end

  @doc "The monitor's stat cards for an assistant, over the calls that got a callback."
  @spec llm_call_stats(map()) :: map()
  def llm_call_stats(args) do
    args
    |> filtered_query()
    |> where([l], not is_nil(l.success))
    |> select([l], %{
      incoming_count: filter(count(l.id), not is_nil(l.input_from_user)),
      outgoing_count: filter(count(l.id), not is_nil(l.output_to_user)),
      input_guardrail_triggered_count: filter(count(l.id), l.input_guardrail_triggered),
      output_guardrail_triggered_count: filter(count(l.id), l.output_guardrail_triggered),
      unique_contacts_count: count(l.contact_id, :distinct),
      latency_p90:
        fragment("round(percentile_cont(0.9) WITHIN GROUP (ORDER BY ?))::integer", l.latency)
    })
    |> Repo.one()
  end

  @doc "Status of a call: `:success`, `:error`, `:no_response`, or nil while it is still pending."
  @spec status(LlmCall.t()) :: :success | :error | :no_response | nil
  def status(%LlmCall{success: true}), do: :success
  def status(%LlmCall{success: false}), do: :error

  def status(%LlmCall{inserted_at: inserted_at}) do
    if DateTime.compare(inserted_at, no_response_cutoff()) == :gt, do: nil, else: :no_response
  end

  # A call with no callback is pending until the node's wait time is up, then "No response".
  # A node with a custom wait longer than the default shows "No response" early.
  @spec no_response_cutoff() :: DateTime.t()
  defp no_response_cutoff,
    do: DateTime.add(DateTime.utc_now(), -FilesearchGpt.wait_time_default(), :second)

  @spec visible_query(map()) :: Ecto.Query.t()
  defp visible_query(%{organization_id: organization_id, assistant_id: assistant_id}) do
    cutoff = no_response_cutoff()

    LlmCall
    |> where([l], l.organization_id == ^organization_id and l.assistant_id == ^assistant_id)
    |> where([l], not is_nil(l.success) or l.inserted_at <= ^cutoff)
  end

  @spec filtered_query(map()) :: Ecto.Query.t()
  defp filtered_query(args),
    do: args |> visible_query() |> filter_with(Map.get(args, :filter) || %{})

  @spec filter_with(Ecto.Query.t(), map()) :: Ecto.Query.t()
  defp filter_with(query, filter) do
    query = Repo.filter_with(query, filter)

    Enum.reduce(filter, query, fn
      {:term, term}, query when term not in [nil, ""] ->
        # Phones match by substring only among this monitor's contacts: TermSearch matches a
        # phone whole because a substring match over every contact in the organization is slow.
        contact_ids =
          from(c in Contact,
            where: c.organization_id == ^Repo.get_organization_id(),
            where: c.id in subquery(select(query, [l], l.contact_id)),
            where:
              ^dynamic(
                [c],
                ^TermSearch.match(term, Repo.get_current_user()) or ^partial_phone(term)
              ),
            select: c.id
          )

        where(query, [l], l.contact_id in subquery(contact_ids))

      {:guardrail_triggered, true}, query ->
        where(query, [l], l.input_guardrail_triggered or l.output_guardrail_triggered)

      {:has_error, true}, query ->
        where(query, [l], l.success == false or is_nil(l.success))

      _, query ->
        query
    end)
  end

  @spec partial_phone(String.t()) :: Ecto.Query.dynamic_expr()
  defp partial_phone(term) do
    digits = String.replace(term, ~r/\D/, "")

    if digits != "" and term =~ ~r/^[\d\s()+-]+$/,
      do: dynamic([c], like(c.phone, ^"%#{digits}%")),
      else: dynamic(false)
  end

  @spec paginate(Ecto.Query.t(), map()) :: Ecto.Query.t()
  defp paginate(query, args) do
    opts =
      (args[:opts] || %{})
      |> Map.update(:limit, @max_limit, &min(&1, @max_limit))

    Repo.limit_offset(query, opts)
  end

  @doc "Extract the four text stages and validator lists from a Kaapi callback's guardrail metadata; every value is nil when Kaapi sent none."
  @spec guardrail_metadata(map()) :: %{
          input_from_user: String.t() | nil,
          input_to_llm: String.t() | nil,
          output_from_llm: String.t() | nil,
          output_to_user: String.t() | nil,
          input_guardrail: list() | nil,
          output_guardrail: list() | nil
        }
  def guardrail_metadata(result) do
    input_guardrail = get_in(result, ["metadata", "input_guardrail"]) || %{}
    output_guardrail = get_in(result, ["metadata", "output_guardrail"]) || %{}

    %{
      input_from_user: input_guardrail["input_from_user"],
      input_to_llm: input_guardrail["input_to_llm"],
      output_from_llm: output_guardrail["output_from_llm"],
      output_to_user: output_guardrail["output_to_user"],
      input_guardrail: input_guardrail["validators"],
      output_guardrail: output_guardrail["validators"]
    }
  end

  @spec text_output(map() | nil) :: String.t() | nil
  defp text_output(%{"type" => "text", "content" => %{"value" => value}}), do: value
  defp text_output(_output), do: nil
end
