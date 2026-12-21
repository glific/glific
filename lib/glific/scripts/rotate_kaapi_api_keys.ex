defmodule Glific.Scripts.RotateKaapiApiKeys do
  @moduledoc """
  Creates a new Kaapi API key for each organization with active Kaapi credentials and stores it
  in the organization's `kaapi` credential.

      iex> Glific.Scripts.RotateKaapiApiKeys.run(2)
      iex> Glific.Scripts.RotateKaapiApiKeys.run_all(except: [2])
  """

  import Ecto.Query
  require Logger

  alias Glific.{
    Partners,
    Partners.Credential,
    Partners.Organization,
    Partners.Provider,
    Repo,
    ThirdParty.Kaapi,
    ThirdParty.Kaapi.ApiClient
  }

  @type result :: {:ok, map()} | {:error, String.t()}

  @doc """
  Rotates the Kaapi API key of every organization with active Kaapi credentials.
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
      with {:ok, secrets} <- Kaapi.fetch_kaapi_creds(organization_id),
           {:ok, project_user} <- verify_api_key(secrets["api_key"]) do
        rotate_api_key(organization_id, project_user)
      end
      |> format_result()

    log_result(organization_id, result)
    result
  end

  @doc """
  Returns ids of active organizations with active Kaapi credentials.
  """
  @spec organization_ids() :: [non_neg_integer()]
  def organization_ids do
    from(credential in Credential,
      join: provider in Provider,
      on: provider.id == credential.provider_id,
      join: organization in Organization,
      on: organization.id == credential.organization_id,
      where: provider.shortcode == "kaapi",
      where: credential.is_active == true,
      where: organization.is_active == true,
      order_by: credential.organization_id,
      select: credential.organization_id
    )
    |> Repo.all(skip_organization_id: true)
  end

  @spec rotate_api_key(non_neg_integer(), map()) :: result()
  defp rotate_api_key(
         organization_id,
         %{project_id: project_id, user_id: user_id} = project_user
       ) do
    with {:ok, api_key} <- create_api_key(project_id, user_id),
         {:ok, ^project_user} <- verify_api_key(api_key),
         {:ok, _credential} <- save_api_key(organization_id, api_key) do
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

      {:ok, _body} ->
        {:error, "unexpected verify response"}

      error ->
        error
    end
  end

  defp verify_api_key(_api_key), do: {:error, "no Kaapi api_key stored"}

  @spec create_api_key(non_neg_integer(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, any()}
  defp create_api_key(project_id, user_id) do
    case ApiClient.create_api_key(project_id, user_id) do
      {:ok, %{data: %{key: api_key}}} -> {:ok, api_key}
      {:ok, _body} -> {:error, "unexpected create response"}
      error -> error
    end
  end

  @spec save_api_key(non_neg_integer(), String.t()) :: {:ok, Credential.t()} | {:error, any()}
  defp save_api_key(organization_id, api_key) do
    with {:ok, credential} <-
           Partners.get_credential(%{organization_id: organization_id, shortcode: "kaapi"}),
         {:ok, credential} <-
           credential
           |> Credential.changeset(%{secrets: Map.put(credential.secrets, "api_key", api_key)})
           |> Repo.update() do
      organization = Partners.get_organization!(organization_id)
      Partners.remove_organization_cache(organization.id, organization.shortcode)
      {:ok, credential}
    end
  end

  @spec format_result(any()) :: result()
  defp format_result({:ok, project_user}), do: {:ok, project_user}
  defp format_result({:error, %{status: status}}), do: {:error, "Kaapi HTTP #{status}"}
  defp format_result({:error, reason}) when is_binary(reason), do: {:error, reason}
  defp format_result(other), do: {:error, Glific.SafeLog.safe_inspect(other)}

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
