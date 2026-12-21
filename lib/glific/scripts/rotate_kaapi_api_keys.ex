defmodule Glific.Scripts.RotateKaapiApiKeys do
  @moduledoc """
  Issues a new Kaapi API key for each organization with active Kaapi credentials and stores it
  in the organization's `kaapi` credential.

  The organization's current key is verified to find its Kaapi project and user. That user must
  be the organization's own Kaapi user, `<shortcode>_user.<hex>@kaapi.org`, linked to the project;
  otherwise the organization is skipped. A new key is created for that user with the superuser
  key (`KAAPI_API_KEY`), verified, and only then saved. Old keys keep working on Kaapi until they
  are deleted there.

  ## Run from IEx (`gigalixir remote_console`)

      # check every current key and print its Kaapi project, changes nothing
      iex> Glific.Scripts.RotateKaapiApiKeys.run_all(dry_run: true)

      # a single organization first
      iex> Glific.Scripts.RotateKaapiApiKeys.run(2)
      {:ok, %{project_id: 12, user_id: 7, email: "shortcode_user.1a2b@kaapi.org"}}

      # then everyone else
      iex> Glific.Scripts.RotateKaapiApiKeys.run_all(except: [2])
      %{rotated: 120, failed: []}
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
    except = Keyword.get(opts, :except, [])
    sleep_ms = Keyword.get(opts, :sleep_ms, 300)

    organization_ids()
    |> Enum.reject(&(&1 in except))
    |> Enum.reduce(%{rotated: 0, failed: []}, fn organization_id, acc ->
      result = run_safely(organization_id, opts)
      Process.sleep(sleep_ms)
      tally(acc, organization_id, result)
    end)
  end

  @doc """
  Rotates the Kaapi API key of one organization; `dry_run: true` only verifies the current key.
  """
  @spec run(non_neg_integer(), Keyword.t()) :: result()
  def run(organization_id, opts \\ []) do
    Repo.put_organization_id(organization_id)

    result =
      with {:ok, secrets} <- Kaapi.fetch_kaapi_creds(organization_id),
           {:ok, owner} <- key_owner(secrets["api_key"]),
           {:ok, owner} <- check_organization_user(organization_id, owner) do
        if Keyword.get(opts, :dry_run, false),
          do: {:ok, owner},
          else: rotate(organization_id, owner)
      end
      |> normalize()

    log_result(organization_id, result, opts)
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

  @spec rotate(non_neg_integer(), map()) :: result()
  defp rotate(organization_id, %{project_id: project_id, user_id: user_id} = owner) do
    with {:ok, %{data: %{key: new_key}}} <- ApiClient.create_api_key(project_id, user_id),
         {:ok, %{project_id: ^project_id, user_id: ^user_id}} <- key_owner(new_key),
         {:ok, _credential} <- save_key(organization_id, new_key) do
      {:ok, owner}
    else
      {:ok, %{project_id: _, user_id: _}} -> {:error, "new key belongs to a different project"}
      error -> error
    end
  end

  @spec key_owner(String.t() | nil) :: {:ok, map()} | {:error, any()}
  defp key_owner(api_key) when is_binary(api_key) and api_key != "" do
    case ApiClient.verify_api_key(api_key) do
      {:ok, %{data: %{project_id: project_id, user_id: user_id}}} ->
        {:ok, %{project_id: project_id, user_id: user_id}}

      {:ok, _body} ->
        {:error, "unexpected verify response"}

      error ->
        error
    end
  end

  defp key_owner(_api_key), do: {:error, "no Kaapi api_key stored"}

  @spec check_organization_user(non_neg_integer(), map()) :: {:ok, map()} | {:error, any()}
  defp check_organization_user(
         organization_id,
         %{project_id: project_id, user_id: user_id} = owner
       ) do
    shortcode = Partners.get_organization!(organization_id).shortcode
    pattern = ~r/^#{Regex.escape(shortcode)}_user\.[0-9a-f]+@kaapi\.org$/i

    with {:ok, %{data: users}} when is_list(users) <- ApiClient.list_project_users(project_id) do
      case Enum.filter(users, &(is_binary(&1[:email]) and Regex.match?(pattern, &1[:email]))) do
        [%{user_id: ^user_id, email: email}] ->
          {:ok, Map.put(owner, :email, email)}

        [%{user_id: other_id, email: email}] ->
          {:error,
           "current key belongs to user #{user_id}, not the org user #{email} (#{other_id})"}

        [] ->
          {:error, "no #{shortcode}_user.<hex>@kaapi.org user linked to project #{project_id}"}

        matches ->
          {:error, "#{length(matches)} #{shortcode}_user users linked to project #{project_id}"}
      end
    else
      {:ok, _body} -> {:error, "unexpected user-projects response"}
      error -> error
    end
  end

  @spec save_key(non_neg_integer(), String.t()) :: {:ok, Credential.t()} | {:error, any()}
  defp save_key(organization_id, new_key) do
    with {:ok, credential} <-
           Partners.get_credential(%{organization_id: organization_id, shortcode: "kaapi"}),
         {:ok, credential} <-
           credential
           |> Credential.changeset(%{secrets: Map.put(credential.secrets, "api_key", new_key)})
           |> Repo.update() do
      organization = Partners.get_organization!(organization_id)
      Partners.remove_organization_cache(organization.id, organization.shortcode)
      {:ok, credential}
    end
  end

  @spec normalize(any()) :: result()
  defp normalize({:ok, owner}), do: {:ok, owner}
  defp normalize({:error, %{status: status}}), do: {:error, "Kaapi HTTP #{status}"}
  defp normalize({:error, reason}) when is_binary(reason), do: {:error, reason}
  defp normalize(other), do: {:error, Glific.SafeLog.safe_inspect(other)}

  @spec run_safely(non_neg_integer(), Keyword.t()) :: result()
  defp run_safely(organization_id, opts) do
    run(organization_id, opts)
  rescue
    error ->
      Glific.log_exception(%RuntimeError{
        message:
          "RotateKaapiApiKeys org=#{organization_id} raised: " <>
            Exception.format(:error, error, __STACKTRACE__)
      })

      {:error, Exception.message(error)}
  end

  @spec log_result(non_neg_integer(), result(), Keyword.t()) :: :ok
  defp log_result(organization_id, {:ok, owner}, opts) do
    action = if Keyword.get(opts, :dry_run, false), do: "verified", else: "rotated"

    Logger.info(
      "RotateKaapiApiKeys org=#{organization_id} #{action} project_id=#{owner.project_id} user_id=#{owner.user_id} email=#{owner.email}"
    )
  end

  defp log_result(organization_id, {:error, reason}, _opts),
    do: Logger.warning("RotateKaapiApiKeys org=#{organization_id} failed: #{reason}")

  @spec tally(map(), non_neg_integer(), result()) :: map()
  defp tally(acc, _organization_id, {:ok, _owner}), do: Map.update!(acc, :rotated, &(&1 + 1))

  defp tally(acc, organization_id, {:error, reason}),
    do: Map.update!(acc, :failed, &(&1 ++ [%{organization_id: organization_id, reason: reason}]))
end
