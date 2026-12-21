defmodule Glific.Scripts.RotateKaapiApiKeys do
  @moduledoc """
  Creates a new Kaapi API key for each organization with Kaapi credentials, stores it in the
  organization's `kaapi` credential and revokes the old key.

      iex> Glific.Scripts.RotateKaapiApiKeys.run(2)
      iex> Glific.Scripts.RotateKaapiApiKeys.run_all(except: [2])
  """

  import Ecto.Query
  require Logger

  alias Glific.{
    Partners,
    Partners.Credential,
    Partners.Provider,
    Repo,
    ThirdParty.Kaapi.ApiClient
  }

  @type result :: {:ok, map()} | {:error, String.t()}

  @doc """
  Rotates the Kaapi API key of every organization with Kaapi credentials.
  """
  @spec run_all(Keyword.t()) :: %{
          rotated: non_neg_integer(),
          failed: [%{organization_id: non_neg_integer(), reason: String.t()}]
        }
  def run_all(opts \\ []) do
    opts = Keyword.validate!(opts, except: [], sleep_ms: 300)
    sleep_ms = opts[:sleep_ms]

    organization_ids()
    |> Enum.reject(&(&1 in opts[:except]))
    |> Enum.reduce(%{rotated: 0, failed: []}, fn organization_id, acc ->
      result = run_safely(organization_id)
      Process.sleep(sleep_ms)
      tally(acc, organization_id, result)
    end)
  end

  @doc """
  Rotates the Kaapi API key of one organization.
  """
  @spec run(non_neg_integer()) :: result()
  def run(organization_id) do
    Repo.put_organization_id(organization_id)

    result =
      with {:ok, credential} <-
             Partners.get_credential(%{organization_id: organization_id, shortcode: "kaapi"}),
           {:ok, project_user} <- verify_api_key(credential.secrets["api_key"]) do
        rotate_api_key(credential, project_user)
      end
      |> format_result()

    log_result(organization_id, result)
    result
  end

  @doc """
  Returns ids of organizations with Kaapi credentials.
  """
  @spec organization_ids() :: [non_neg_integer()]
  def organization_ids do
    from(credential in Credential,
      join: provider in Provider,
      on: provider.id == credential.provider_id,
      where: provider.shortcode == "kaapi",
      order_by: credential.organization_id,
      select: credential.organization_id
    )
    |> Repo.all(skip_organization_id: true)
  end

  @spec rotate_api_key(Credential.t(), map()) :: result()
  defp rotate_api_key(credential, %{project_id: project_id, user_id: user_id} = project_user) do
    old_api_key = credential.secrets["api_key"]

    with {:ok, %{id: new_key_id, key: api_key}} <- create_api_key(project_id, user_id),
         {:ok, ^project_user} <- verify_api_key(api_key),
         {:ok, _credential} <-
           Partners.update_credential(credential, %{
             secrets: Map.put(credential.secrets, "api_key", api_key)
           }),
         :ok <- revoke_api_key(old_api_key, new_key_id, api_key) do
      {:ok, project_user}
    else
      {:ok, %{project_id: _, user_id: _}} -> {:error, "new key belongs to a different project"}
      error -> error
    end
  end

  @spec verify_api_key(String.t() | nil) :: {:ok, map()} | {:error, any()}
  defp verify_api_key(api_key) when is_binary(api_key) and api_key != "" do
    case ApiClient.verify_api_key(api_key) do
      {:ok, %{data: %{project_id: project_id, user_id: user_id}}} ->
        {:ok, %{project_id: project_id, user_id: user_id}}

      {:ok, body} ->
        {:error, "unexpected verify response: #{Glific.SafeLog.safe_inspect(body)}"}

      error ->
        error
    end
  end

  defp verify_api_key(_api_key), do: {:error, "no Kaapi api_key stored"}

  @spec create_api_key(non_neg_integer(), non_neg_integer()) ::
          {:ok, %{id: String.t(), key: String.t()}} | {:error, any()}
  defp create_api_key(project_id, user_id) do
    case ApiClient.create_api_key(project_id, user_id) do
      {:ok, %{data: %{id: key_id, key: api_key}}} ->
        {:ok, %{id: key_id, key: api_key}}

      {:ok, body} ->
        {:error, "unexpected create response, fields: #{inspect(response_fields(body))}"}

      error ->
        error
    end
  end

  @spec revoke_api_key(String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  defp revoke_api_key(old_api_key, new_key_id, api_key) do
    old_secret = String.replace_prefix(old_api_key, "ApiKey ", "")

    with {:ok, %{data: api_keys}} when is_list(api_keys) <- ApiClient.list_api_keys(api_key),
         %{id: old_key_id} <- find_api_key(api_keys, old_secret, new_key_id),
         {:ok, _body} <- ApiClient.delete_api_key(old_key_id, api_key) do
      :ok
    else
      nil ->
        {:error, "new key saved, old key not found in project keys"}

      {:ok, body} ->
        {:error, "new key saved, unexpected list response: #{inspect(response_fields(body))}"}

      error ->
        {:error, "new key saved, old key not revoked: #{format_error(error)}"}
    end
  end

  @spec find_api_key(list(map()), String.t(), String.t()) :: map() | nil
  defp find_api_key(api_keys, old_secret, new_key_id) do
    Enum.find(api_keys, fn api_key ->
      api_key[:id] != new_key_id and is_binary(api_key[:key_prefix]) and
        api_key[:key_prefix] != "" and String.starts_with?(old_secret, api_key[:key_prefix])
    end)
  end

  @spec response_fields(any()) :: any()
  defp response_fields(%{data: data}) when is_map(data), do: %{data: Map.keys(data)}
  defp response_fields(body) when is_map(body), do: Map.keys(body)
  defp response_fields(_body), do: :not_a_map

  @spec format_result(any()) :: result()
  defp format_result({:ok, project_user}), do: {:ok, project_user}

  defp format_result({:error, _reason} = error), do: {:error, format_error(error)}
  defp format_result(other), do: {:error, Glific.SafeLog.safe_inspect(other)}

  @spec format_error(any()) :: String.t()
  defp format_error({:error, %{status: status, body: body}}),
    do: "Kaapi HTTP #{status}: #{Glific.SafeLog.safe_inspect(body)}"

  defp format_error({:error, reason}) when is_binary(reason), do: reason
  defp format_error(other), do: Glific.SafeLog.safe_inspect(other)

  @spec run_safely(non_neg_integer()) :: result()
  defp run_safely(organization_id) do
    run(organization_id)
  rescue
    error ->
      Glific.log_exception(%RuntimeError{
        message:
          "RotateKaapiApiKeys org=#{organization_id} raised: " <>
            Exception.format(:error, error, __STACKTRACE__)
      })

      {:error, Exception.message(error)}
  end

  @spec log_result(non_neg_integer(), result()) :: :ok
  defp log_result(organization_id, {:ok, project_user}) do
    Logger.info(
      "RotateKaapiApiKeys org=#{organization_id} rotated project_id=#{project_user.project_id} user_id=#{project_user.user_id}"
    )
  end

  defp log_result(organization_id, {:error, reason}),
    do: Logger.warning("RotateKaapiApiKeys org=#{organization_id} failed: #{reason}")

  @spec tally(map(), non_neg_integer(), result()) :: map()
  defp tally(acc, _organization_id, {:ok, _project_user}),
    do: Map.update!(acc, :rotated, &(&1 + 1))

  defp tally(acc, organization_id, {:error, reason}),
    do: Map.update!(acc, :failed, &(&1 ++ [%{organization_id: organization_id, reason: reason}]))
end
