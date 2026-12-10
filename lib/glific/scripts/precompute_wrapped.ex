defmodule Glific.Scripts.PrecomputeWrapped do
  @moduledoc """
  Computes every active organization's Glific Wrapped for a year and stores it, so the app only
  reads it. Run once a year at deploy, from 2 December, when the year (1 January to
  30 November) is final and its last daily rollup and BigQuery export have caught up.

  BigQuery is billed to each organization, so a complete result is never recomputed unless
  asked for.

  ## Run from IEx (`gigalixir remote_console`)

      iex> Glific.Scripts.PrecomputeWrapped.run_all(2026)
      %{stored: 118, skipped: 0, incomplete: [12, 40], failed: []}

      # incomplete: BigQuery failed, so only the stats were stored. Running again retries
      # just those, and the failed ones.
      iex> Glific.Scripts.PrecomputeWrapped.run_all(2026)
      %{stored: 2, skipped: 118, incomplete: [], failed: []}

      # a single organization; `force: true` recomputes a complete result
      iex> Glific.Scripts.PrecomputeWrapped.run(organization_id, 2026, force: true)
      :stored
  """

  alias Glific.{Partners, Repo, RepoReplica, SafeLog, Wrapped}

  @type result :: :stored | :incomplete | :skipped | {:error, String.t()}

  @doc """
  Computes and stores the year's Wrapped for every active organization.
  """
  @spec run_all(non_neg_integer, Keyword.t()) :: map()
  def run_all(year, opts \\ []) do
    []
    |> Partners.active_organizations()
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(%{stored: 0, skipped: 0, incomplete: [], failed: []}, fn organization_id,
                                                                            summary ->
      case run(organization_id, year, opts) do
        :stored -> Map.update!(summary, :stored, &(&1 + 1))
        :skipped -> Map.update!(summary, :skipped, &(&1 + 1))
        :incomplete -> Map.update!(summary, :incomplete, &(&1 ++ [organization_id]))
        {:error, reason} -> Map.update!(summary, :failed, &(&1 ++ [{organization_id, reason}]))
      end
    end)
  end

  @doc """
  Computes and stores one organization's Wrapped, unless a complete one is already stored.
  """
  @spec run(non_neg_integer, non_neg_integer, Keyword.t()) :: result
  def run(organization_id, year, opts \\ []) do
    Repo.put_process_state(organization_id)
    RepoReplica.put_process_state(organization_id)

    if complete?(organization_id, year) and not Keyword.get(opts, :force, false) do
      :skipped
    else
      case Wrapped.store(organization_id, year) do
        {:ok, %{complete: true}} -> :stored
        {:ok, _partial} -> :incomplete
        {:error, reason} -> {:error, SafeLog.safe_inspect(reason)}
      end
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  @spec complete?(non_neg_integer, non_neg_integer) :: boolean
  defp complete?(organization_id, year) do
    case Wrapped.get(organization_id, year) do
      %{complete: true} -> true
      _missing_or_partial -> false
    end
  end
end
