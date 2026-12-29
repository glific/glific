defmodule Glific.PostHog do
  @moduledoc """
  Wrapper around the posthog package for product analytics.

  `distinct_id` is set once per process (request) via `put_distinct_id/1`,
  mirroring the `Logger.metadata` / `Repo.put_organization_id` pattern.
  """

  require Logger

  @doc """
  Sets the PostHog distinct_id for the current process.
  """
  @spec put_distinct_id(String.t()) :: any()
  def put_distinct_id(id), do: Process.put(:posthog_distinct_id, id)

  @doc """
  Captures a PostHog event asynchronously when POSTHOG_API_KEY is configured.
  """
  @spec capture(String.t(), map()) :: :ok
  def capture(event, properties \\ %{}) do
    distinct_id = Process.get(:posthog_distinct_id) || fallback_distinct_id(properties)
    api_key = Application.get_env(:posthog, :api_key)

    if distinct_id && is_binary(api_key) && api_key != "" do
      params = Map.put(properties, :distinct_id, distinct_id)

      Task.start(fn ->
        case Posthog.capture(event, params) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("PostHog capture failed for #{event}: #{inspect(reason)}")
        end
      end)
    end

    :ok
  end

  @spec fallback_distinct_id(map()) :: String.t() | nil
  defp fallback_distinct_id(%{organization_id: org_id}), do: "org_#{org_id}"
  defp fallback_distinct_id(_properties), do: nil
end
