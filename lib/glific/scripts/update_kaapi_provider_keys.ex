defmodule Glific.Scripts.UpdateKaapiProviderKeys do
  @moduledoc """
  Pushes the Google (`GEMINI_API_KEY`) and OpenAI (`OPEN_AI_KEY`) API keys from the env to the
  Kaapi project of each organization with active Kaapi credentials.

      iex> Glific.Scripts.UpdateKaapiProviderKeys.run(2)
      iex> Glific.Scripts.UpdateKaapiProviderKeys.run_all(except: [2])
  """

  import Ecto.Query
  require Logger

  alias Glific.{
    Partners.Credential,
    Partners.Provider,
    Repo,
    ThirdParty.Kaapi
  }

  @type result :: :ok | {:error, String.t()}

  @doc """
  Updates the Google and OpenAI keys in Kaapi for every organization with active Kaapi credentials.
  """
  @spec run_all(Keyword.t()) :: %{
          updated: non_neg_integer(),
          failed: [%{organization_id: non_neg_integer(), reason: String.t()}]
        }
  def run_all(opts \\ []) do
    opts = Keyword.validate!(opts, except: [], sleep_ms: 200)

    organization_ids()
    |> Enum.reject(&(&1 in opts[:except]))
    |> Enum.reduce(%{updated: 0, failed: []}, fn organization_id, acc ->
      result = run_safely(organization_id)
      Process.sleep(opts[:sleep_ms])
      tally(acc, organization_id, result)
    end)
  end

  @doc """
  Updates the Google and OpenAI keys in Kaapi for one organization.
  """
  @spec run(non_neg_integer()) :: result()
  def run(organization_id) do
    Repo.put_organization_id(organization_id)

    result =
      [
        Kaapi.update_google_api_key(organization_id),
        Kaapi.update_openai_api_key(organization_id)
      ]
      |> Enum.flat_map(fn
        {:ok, _message} -> []
        {:error, reason} -> [reason]
      end)
      |> case do
        [] -> :ok
        reasons -> {:error, Enum.join(reasons, "; ")}
      end

    log_result(organization_id, result)
    result
  end

  @doc """
  Returns ids of organizations with active Kaapi credentials.
  """
  @spec organization_ids() :: [non_neg_integer()]
  def organization_ids do
    from(credential in Credential,
      join: provider in Provider,
      on: provider.id == credential.provider_id,
      where: provider.shortcode == "kaapi",
      where: credential.is_active == true,
      order_by: credential.organization_id,
      select: credential.organization_id
    )
    |> Repo.all(skip_organization_id: true)
  end

  @spec run_safely(non_neg_integer()) :: result()
  defp run_safely(organization_id) do
    run(organization_id)
  rescue
    error ->
      Glific.log_exception(%RuntimeError{
        message:
          "UpdateKaapiProviderKeys org=#{organization_id} raised: " <>
            Exception.format(:error, error, __STACKTRACE__)
      })

      {:error, Exception.message(error)}
  end

  @spec log_result(non_neg_integer(), result()) :: :ok
  defp log_result(organization_id, :ok),
    do: Logger.info("UpdateKaapiProviderKeys org=#{organization_id} updated google and openai")

  defp log_result(organization_id, {:error, reason}),
    do: Logger.warning("UpdateKaapiProviderKeys org=#{organization_id} failed: #{reason}")

  @spec tally(map(), non_neg_integer(), result()) :: map()
  defp tally(acc, _organization_id, :ok), do: Map.update!(acc, :updated, &(&1 + 1))

  defp tally(acc, organization_id, {:error, reason}),
    do: Map.update!(acc, :failed, &(&1 ++ [%{organization_id: organization_id, reason: reason}]))
end
