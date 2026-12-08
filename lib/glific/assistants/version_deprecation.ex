defmodule Glific.Assistants.VersionDeprecation do
  @moduledoc """
  Stamps and clears `deprecated_at` / `deprecation_reason` on assistant config versions.
  """

  import Ecto.Query

  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Repo

  @doc """
  Deprecates every not-yet-deprecated version of the assistant on `model`, drafts included,
  and returns the ids it stamped.
  """
  @spec deprecate_model(non_neg_integer(), String.t(), String.t()) :: [non_neg_integer()]
  def deprecate_model(assistant_id, model, reason) do
    {_count, ids} =
      AssistantConfigVersion
      |> where([v], v.assistant_id == ^assistant_id and v.model == ^model)
      |> where([v], is_nil(v.deprecated_at))
      |> select([v], v.id)
      |> Repo.update_all(set: [deprecated_at: DateTime.utc_now(), deprecation_reason: reason])

    ids
  end

  @doc "Clears the deprecation of the given versions of the assistant."
  @spec clear_ids(non_neg_integer(), [non_neg_integer()]) :: non_neg_integer()
  def clear_ids(assistant_id, ids) do
    AssistantConfigVersion
    |> where([v], v.assistant_id == ^assistant_id and v.id in ^ids)
    |> clear()
  end

  @spec clear(Ecto.Queryable.t()) :: non_neg_integer()
  defp clear(query) do
    {count, _} =
      Repo.update_all(query, set: [deprecated_at: nil, deprecation_reason: nil])

    count
  end
end
