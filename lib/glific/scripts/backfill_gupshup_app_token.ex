defmodule Glific.Scripts.BackfillGupshupAppToken do
  @moduledoc """
  Fetches each active Gupshup organization's partner app token once and stores it in the
  Gupshup credential secrets as `"app_token"`, which `PartnerAPI.get_app_token/1`
  falls back to when no universal token is available.

  ## Run from IEx (`gigalixir remote_console`)

      iex> Glific.Scripts.BackfillGupshupAppToken.run_all()
      %{stored: 120, skipped: 0, failed: []}

      # organizations still without a token
      iex> Glific.Scripts.BackfillGupshupAppToken.missing()
      []

      # a single organization; `force: true` replaces an existing token
      iex> Glific.Scripts.BackfillGupshupAppToken.run(organization_id, force: true)
      :stored

  Idempotent: organizations that already have a token are skipped unless `force: true`.
  """

  import Ecto.Query
  require Logger

  alias Glific.{
    Partners,
    Partners.Credential,
    Partners.Organization,
    Partners.Provider,
    Providers.Gupshup.PartnerAPI,
    Repo
  }

  @type result :: :stored | :skipped | {:error, String.t()}

  @doc """
  Stores the app token for every active Gupshup organization.
  """
  @spec run_all(Keyword.t()) ::
          %{
            stored: non_neg_integer(),
            skipped: non_neg_integer(),
            failed: [%{organization_id: non_neg_integer(), reason: String.t()}]
          }
          | {:error, String.t()}
  def run_all(opts \\ []) do
    sleep_ms = Keyword.get(opts, :sleep_ms, 200)

    # One login up front: a failed login isn't cached, so each org would retry it and exceed
    # Gupshup's 10/min login limit.
    case PartnerAPI.get_partner_token() do
      {:ok, %{partner_token: partner_token}} when is_binary(partner_token) ->
        gupshup_credentials()
        |> Enum.reduce(%{stored: 0, skipped: 0, failed: []}, fn credential, acc ->
          result = run_safely(credential.organization_id, opts)
          log_result(credential.organization_id, result)
          Process.sleep(sleep_ms)
          tally(acc, credential.organization_id, result)
        end)

      _ ->
        {:error, "Gupshup partner login failed"}
    end
  end

  @doc """
  Stores the app token for one organization.
  """
  @spec run(non_neg_integer(), Keyword.t()) :: result()
  def run(organization_id, opts \\ []) do
    Repo.put_organization_id(organization_id)

    with {:ok, credential} <-
           Partners.get_credential(%{organization_id: organization_id, shortcode: "gupshup"}),
         :ok <- check_app_id(credential),
         :fetch <- fetch_or_skip(credential, Keyword.get(opts, :force, false)),
         {:ok, app_token} <- PartnerAPI.request_partner_app_token(organization_id),
         {:ok, _credential} <- Partners.put_gupshup_app_token(organization_id, app_token) do
      :stored
    else
      :skipped -> :skipped
      {:error, reason} -> {:error, Glific.SafeLog.safe_inspect(reason)}
    end
  end

  @doc """
  Returns ids of active Gupshup organizations without a stored app token.
  """
  @spec missing() :: [non_neg_integer()]
  def missing do
    gupshup_credentials()
    |> Enum.reject(&app_token?/1)
    |> Enum.map(& &1.organization_id)
  end

  @spec run_safely(non_neg_integer(), Keyword.t()) :: result()
  defp run_safely(organization_id, opts) do
    run(organization_id, opts)
  rescue
    error ->
      # log_exception skips exceptions without a binary :message, e.g. Jason.DecodeError.
      Glific.log_exception(%RuntimeError{
        message:
          "BackfillGupshupAppToken org=#{organization_id} raised: " <>
            Exception.format(:error, error, __STACKTRACE__)
      })

      {:error, Exception.message(error)}
  end

  @spec gupshup_credentials() :: [Credential.t()]
  defp gupshup_credentials do
    from(credential in Credential,
      join: provider in Provider,
      on: provider.id == credential.provider_id,
      join: organization in Organization,
      on: organization.id == credential.organization_id,
      where: provider.shortcode == "gupshup",
      where: credential.is_active == true,
      where: organization.is_active == true,
      where: organization.bsp_id == provider.id,
      order_by: credential.organization_id
    )
    |> Repo.all(skip_organization_id: true)
  end

  @spec check_app_id(Credential.t()) :: :ok | {:error, String.t()}
  defp check_app_id(%Credential{secrets: %{"app_id" => app_id}})
       when app_id not in [nil, "", "NA"],
       do: :ok

  defp check_app_id(_credential), do: {:error, "App id not set"}

  @spec fetch_or_skip(Credential.t(), boolean()) :: :fetch | :skipped
  defp fetch_or_skip(credential, force) do
    if app_token?(credential) and not force, do: :skipped, else: :fetch
  end

  @spec app_token?(Credential.t()) :: boolean()
  defp app_token?(%Credential{secrets: %{"app_token" => app_token}})
       when is_binary(app_token) and app_token != "",
       do: true

  defp app_token?(_credential), do: false

  @spec log_result(non_neg_integer(), result()) :: :ok
  defp log_result(organization_id, {:error, reason}),
    do: Logger.warning("BackfillGupshupAppToken org=#{organization_id} failed: #{reason}")

  defp log_result(organization_id, result),
    do: Logger.info("BackfillGupshupAppToken org=#{organization_id} #{result}")

  @spec tally(map(), non_neg_integer(), result()) :: map()
  defp tally(acc, _organization_id, :stored), do: Map.update!(acc, :stored, &(&1 + 1))
  defp tally(acc, _organization_id, :skipped), do: Map.update!(acc, :skipped, &(&1 + 1))

  defp tally(acc, organization_id, {:error, reason}),
    do: Map.update!(acc, :failed, &(&1 ++ [%{organization_id: organization_id, reason: reason}]))
end
