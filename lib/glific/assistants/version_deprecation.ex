defmodule Glific.Assistants.VersionDeprecation do
  @moduledoc """
  Stamps and clears `deprecated_at` / `deprecation_reason` on assistant config versions.
  """

  import Ecto.Query

  alias Glific.Assistants
  alias Glific.Assistants.Assistant
  alias Glific.Assistants.AssistantConfigVersion
  alias Glific.Repo

  @doc """
  Deprecates every not-yet-deprecated version of the assistant on `model`, drafts included, and
  returns the ids it stamped. The assistant's live version is never stamped: the check and the
  stamp run under the lock `Assistants.set_live_version/2` takes, so an activation cannot slip
  between them.
  """
  @spec deprecate_model(non_neg_integer(), String.t(), String.t()) :: [non_neg_integer()]
  def deprecate_model(assistant_id, model, reason) do
    {:ok, ids} =
      Repo.transaction(fn ->
        Assistants.lock_assistant(assistant_id)

        live_id =
          Repo.one(
            from(a in Assistant, where: a.id == ^assistant_id, select: a.active_config_version_id)
          )

        {_count, ids} =
          AssistantConfigVersion
          |> where([v], v.assistant_id == ^assistant_id and v.model == ^model)
          |> where([v], is_nil(v.deprecated_at) and v.id != ^(live_id || 0))
          |> select([v], v.id)
          |> Repo.update_all(set: [deprecated_at: DateTime.utc_now(), deprecation_reason: reason])

        ids
      end)

    ids
  end

  @doc """
  Clears the deprecation of the given versions of the assistant, only those stamped with
  `reason`, so an edited id list cannot clear another run's stamps or another assistant's.
  """
  @spec clear_ids(non_neg_integer(), [non_neg_integer()], String.t()) :: non_neg_integer()
  def clear_ids(assistant_id, ids, reason) do
    AssistantConfigVersion
    |> where([v], v.assistant_id == ^assistant_id and v.id in ^ids)
    |> where([v], v.deprecation_reason == ^reason)
    |> clear()
  end

  @spec clear(Ecto.Queryable.t()) :: non_neg_integer()
  defp clear(query) do
    {count, _} =
      Repo.update_all(query, set: [deprecated_at: nil, deprecation_reason: nil])

    count
  end
end
