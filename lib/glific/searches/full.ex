defmodule Glific.Search.Full do
  @moduledoc """
  Glific interface to Postgres's full text search
  """

  import Ecto.Query

  alias Glific.{
    Contacts.TermSearch,
    Flows.FlowLabel,
    Groups.ContactGroup,
    Repo,
    Searches,
    Users.User
  }

  @doc """
  Simple wrapper function which calls a helper function after normalizing
  and sanitizing the input. The two functions combined serve to augment
  the query with the link to the full text index
  """
  @spec run(Ecto.Query.t(), String.t(), map(), User.t() | nil) :: Ecto.Query.t()
  def run(query, term, args, user) do
    query
    |> run_helper(
      term |> normalize(),
      args,
      user
    )
  end

  @spec run_include_groups(Ecto.Queryable.t(), map()) :: Ecto.Queryable.t()
  defp run_include_groups(query, group_ids) when is_list(group_ids) and group_ids != [] do
    group_ids =
      Enum.map(group_ids, fn group_id ->
        {:ok, group_id} = Glific.parse_maybe_integer(group_id)
        group_id
      end)

    query
    |> join(:inner, [m: m], cg in ContactGroup, as: :cg, on: cg.contact_id == m.contact_id)
    |> where([cg: cg], cg.group_id in ^group_ids)
  end

  defp run_include_groups(query, _args), do: query

  @spec run_include_labels(Ecto.Queryable.t(), map()) :: Ecto.Queryable.t()
  defp run_include_labels(query, label_ids) when is_list(label_ids) and label_ids != [] do
    flow_labels =
      FlowLabel
      |> where([f], f.id in ^label_ids)
      |> select([f], f.name)
      |> Repo.all()

    flow_labels
    |> Enum.reduce(query, fn flow_label, query ->
      where(query, [m: m], ilike(m.flow_label, ^"%#{flow_label}%"))
    end)
  end

  defp run_include_labels(query, _args), do: query

  @spec run_helper(Ecto.Queryable.t(), String.t() | nil, map(), User.t() | nil) ::
          Ecto.Query.t()
  defp run_helper(query, term, args, user) do
    case Searches.classify_term(term) do
      {:ok, trimmed} ->
        query
        |> where(
          ^dynamic(
            [m: m, c: c],
            ilike(m.body, ^"%#{trimmed}%") or ^TermSearch.match(trimmed, user)
          )
        )
        |> apply_filters(args.filter)

      :too_short ->
        where(query, false)

      :empty ->
        apply_filters(query, args.filter)
    end
  end

  @spec apply_filters(Ecto.Queryable.t(), map()) :: Ecto.Queryable.t()
  defp apply_filters(query, filter) when is_nil(filter), do: query

  defp apply_filters(query, filter) do
    Enum.reduce(filter, query, fn
      {:include_groups, group_ids}, query ->
        query |> run_include_groups(group_ids)

      {:include_labels, label_ids}, query ->
        query |> run_include_labels(label_ids)

      {:channel, channel}, query ->
        query |> where([m: m], m.channel == ^channel)

      {:date_range, dates}, query ->
        query |> run_date_range(dates[:from], dates[:to])

      {:date_expression, dates}, query ->
        query |> run_date_expression(dates[:from_expression], dates[:to_expression])

      {_key, _value}, query ->
        query
    end)
  end

  @spec normalize(String.t()) :: String.t()
  defp normalize(term) when term != "" and term != nil do
    term
    |> String.downcase()
    |> String.replace(~r/[\n|\t]/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp normalize(term), do: term

  # Filter based on date expression
  # #2077
  @spec run_date_expression(Ecto.Queryable.t(), String.t(), String.t()) :: Ecto.Queryable.t()
  defp run_date_expression(query, from_expression, to_expression) do
    from = get_date(from_expression)
    to = get_date(to_expression)

    run_date_range(query, from, to)
  end

  @spec get_date(String.t() | nil) :: DateTime.t() | nil
  defp get_date(expression) when expression == "" or is_nil(expression), do: nil

  defp get_date(expression) do
    {status, date} =
      expression
      |> Glific.execute_eex()
      |> Date.from_iso8601()

    if status == :ok,
      do: date,
      else: nil
  end

  @spec end_of_day(DateTime.t()) :: DateTime.t()
  defp end_of_day(date),
    do:
      date
      |> Timex.to_datetime()
      |> Timex.end_of_day()

  @doc """
  Filter the query based on a date range. If both from and to are nil, it returns the original query.
  """
  @spec run_date_range(Ecto.Queryable.t(), DateTime.t() | nil, DateTime.t() | nil) ::
          Ecto.Queryable.t()
  def run_date_range(query, nil, nil), do: query

  def run_date_range(query, nil, to) do
    query
    |> where([m: m], m.inserted_at <= ^end_of_day(to))
  end

  def run_date_range(query, from, nil) do
    query
    |> where([m: m], m.inserted_at >= ^Timex.to_datetime(from))
  end

  def run_date_range(query, from, to) do
    query
    |> where(
      [m: m],
      m.inserted_at >= ^Timex.to_datetime(from) and
        m.inserted_at <= ^end_of_day(to)
    )
  end
end
