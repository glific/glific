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
      |> Repo.update_all(
        set: [
          deprecated_at: DateTime.utc_now(),
          deprecation_reason: reason,
          updated_at: now()
        ]
      )

    ids
  end

  @doc """
  Clears the deprecation of the assistant's versions stamped with `reason`, leaving any other
  reason in place.
  """
  @spec clear_reason(non_neg_integer(), String.t()) :: non_neg_integer()
  def clear_reason(assistant_id, reason) do
    AssistantConfigVersion
    |> where([v], v.assistant_id == ^assistant_id and v.deprecation_reason == ^reason)
    |> clear()
  end

  @doc "Clears the deprecation of the given versions."
  @spec clear_ids([non_neg_integer()]) :: non_neg_integer()
  def clear_ids(ids) do
    AssistantConfigVersion
    |> where([v], v.id in ^ids)
    |> clear()
  end

  @spec clear(Ecto.Queryable.t()) :: non_neg_integer()
  defp clear(query) do
    {count, _} =
      Repo.update_all(query,
        set: [deprecated_at: nil, deprecation_reason: nil, updated_at: now()]
      )

    count
  end

  @spec now() :: DateTime.t()
  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)
end
