defmodule Glific.Providers.Gupshup.PartnerAPI do
  @moduledoc """
  A module to handle fetching tier related information like quality rating and app rating using partner API
  """

  alias Glific.Seeds.SeedsMigration

  alias Glific.{
    Caches,
    Partners,
    Partners.Saas,
    Repo,
    Vault
  }

  use Tesla
  use Publicist
  require Logger

  alias Glific.SafeLog
  alias Plug.Conn.Query
  alias Tesla.Multipart

  defmodule Error do
    @moduledoc """
    Custom Error module for Gupshup partner api failures
    """
    defexception [:message, :reason]

    @spec message(%__MODULE__{}) :: String.t()
    def message(%Error{} = error) do
      "#{error.message} reason: #{error.reason}"
    end
  end

  plug(Tesla.Middleware.FormUrlencoded,
    encode: &Query.encode/1
  )

  @partner_url "https://partner.gupshup.io/partner/account"
  @app_url "https://partner.gupshup.io/partner/app/"
  # Gupshup file manager host used to download WhatsApp media by media id.
  # Final URL: <@filemanager_url><app_id>/wa/media/<media_id>?download=true
  # Returns the raw media bytes directly (one-step, no decryption).
  @filemanager_url "https://filemanager.gupshup.io/wa/"
  @library_templates_recv_timeout 30_000

  @modes [
    "ENQUEUED",
    "FAILED",
    "READ",
    "SENT",
    "DELIVERED",
    "OTHERS",
    "DELETE",
    "MESSAGE",
    "TEMPLATE"
  ]

  @wallet_name "Wallet_274896"

  @doc """
  Fetches Partner token and App Access token to get tier information
  for an organization with input app id
  """
  @spec get_quality_rating(non_neg_integer()) :: {:error, any} | {:ok, map()}
  def get_quality_rating(org_id) do
    (app_url!(org_id) <> "/ratings")
    |> get_request(org_id: org_id)
    |> case do
      {:ok, res} ->
        {:ok,
         %{
           current_limit: res["currentLimit"],
           event: res["event"],
           event_time: res["eventTime"],
           previous_limit: res["oldLimit"]
         }}

      error ->
        {:error, "Error while getting the ratings. #{Glific.SafeLog.safe_inspect(error)}"}
    end
  end

  @doc """
  Downloads WhatsApp Flow media (PhotoPicker / DocumentPicker uploads) by its
  WhatsApp media id, returning the raw binary content.

  The media id comes from a flow response, e.g.
  `%{"id" => 913256141793852, "file_name" => "x.jpg", "mime_type" => "image/jpeg"}`.

  Calls `GET <filemanager_url><app_id>/wa/media/<media_id>?download=true` with the
  partner app token, which returns the raw bytes directly (no second fetch, no
  decryption needed).

  The request is never retried: Gupshup allows only 20 *failed* media requests per
  app per hour and, once that is crossed, blocks every media request for the app
  until the next hour window — so a retried failure costs the whole app's downloads.
  """
  @spec download_flow_media(non_neg_integer(), String.t() | non_neg_integer()) ::
          {:ok, binary()} | {:error, String.t()}
  def download_flow_media(org_id, media_id) do
    with {:ok, app_id} <- app_id(org_id) do
      Tesla.client([])
      |> Tesla.get("#{@filemanager_url}#{app_id}/wa/media/#{media_id}?download=true",
        headers: headers(:app_token, org_id: org_id)
      )
      |> case do
        {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
          {:ok, body}

        err ->
          {:error, "flow media download failed for id #{media_id}: #{SafeLog.safe_inspect(err)}"}
      end
    end
  end

  @doc """
   Get Gupshup media handle id based on giving org id and the URL. media_name is used as a label for the resource
  """
  @spec get_media_handle_id(non_neg_integer, binary, String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def get_media_handle_id(org_id, url, media_name) do
    with {:ok, path} <- get_resource_local_path(url, media_name) do
      try do
        upload_media(org_id, url, path)
      after
        File.rm(path)
      end
    end
  end

  @spec upload_media(non_neg_integer, String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp upload_media(org_id, url, path) do
    data =
      Multipart.new()
      |> Multipart.add_file(path, name: "file")
      |> Multipart.add_field("file_type", MIME.from_path(url))

    (app_url!(org_id) <> "/upload/media")
    |> post_request(data, org_id: org_id)
    |> case do
      {:ok, %{"status" => "success", "handleId" => %{"message" => handle_id}} = _res} ->
        {:ok, handle_id}

      {:ok, response} ->
        Logger.error(
          "Unexpected template media upload response: #{SafeLog.safe_inspect(response)}"
        )

        {:error, "Could not upload the template media: #{media_upload_error(response)}"}

      {:error, error} ->
        {:error, "Could not upload the template media: #{media_upload_error(error)}"}
    end
  end

  @spec media_upload_error(any()) :: String.t()
  defp media_upload_error(%{"message" => message}) when is_binary(message), do: message

  defp media_upload_error(%Tesla.Env{status: status, body: body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"message" => message}} when is_binary(message) -> message
      _ -> "status #{status}"
    end
  end

  defp media_upload_error(%Tesla.Env{status: status}), do: "status #{status}"
  defp media_upload_error(%{}), do: "unexpected response from Gupshup"
  defp media_upload_error(error), do: SafeLog.safe_inspect(error)

  @doc """
    Transfer balance from ISV partner to app
  """
  @spec recharge_partner(String.t(), float()) :: tuple()
  def recharge_partner(customer_id, amount) do
    post_request(
      @partner_url <> "/api/wallet/balance/transfer",
      %{
        walletName: @wallet_name,
        customerId: customer_id,
        amount: amount
      },
      token_type: :partner_token
    )
  end

  @doc """
  Fetch Gupshup app details by orgId, Gupshup app name or Gupshup app ID
  """
  @spec fetch_gupshup_app_details(non_neg_integer() | Keyword.t()) :: map() | String.t()
  def fetch_gupshup_app_details(org_id) when is_number(org_id) do
    organization = Partners.organization(org_id)
    gupshup_secrets = organization.services["bsp"].secrets
    gupshup_app_name = gupshup_secrets["app_name"]
    fetch_app_details_by_app_name(gupshup_app_name)
  end

  def fetch_gupshup_app_details(app_name: app_name), do: fetch_app_details_by_app_name(app_name)
  def fetch_gupshup_app_details(app_id: app_id), do: fetch_app_details_by_app_id(app_id)

  @doc """
  Enable template messaging for an app.
  """
  @spec enable_template_messaging(non_neg_integer()) :: tuple()
  def enable_template_messaging(org_id) do
    url = app_url!(org_id) <> "/appPreference"
    data = %{"isHSMEnabled" => "true"}
    put_request(url, data, org_id: org_id)
  end

  @doc """
  Remove hsm template from the WABA.
  """
  @spec delete_hsm_template(non_neg_integer, binary) :: tuple()
  def delete_hsm_template(org_id, element_name) do
    (app_url!(org_id) <> "/template/" <> element_name)
    |> delete_request(org_id: org_id)
    |> case do
      {:ok, %{"status" => "success"} = res} ->
        {:ok, res}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Edit pre approved template
  """
  @spec edit_approved_template(non_neg_integer(), String.t(), map) :: tuple()
  def edit_approved_template(org_id, bsp_id, params) do
    (app_url!(org_id) <> "/templates/" <> bsp_id)
    |> put_request(params, org_id: org_id)
  end

  @doc """
  Sending HSM template to contact
  """
  @spec send_template(non_neg_integer(), map()) :: Tesla.Env.result() | {:error, String.t()}
  def send_template(org_id, payload) do
    req_headers = headers(:app_token, org_id: org_id)

    (app_url!(org_id) <> "/template/msg")
    |> post(payload, headers: req_headers)
  end

  @doc """
  Remove hsm template from the WABA.
  """
  @spec apply_for_template(non_neg_integer(), map) :: tuple()
  def apply_for_template(org_id, payload) do
    payload = Map.put(payload, :appId, app_id!(org_id))

    (app_url!(org_id) <> "/templates")
    |> post_request(payload,
      org_id: org_id
    )
    |> case do
      {:ok, response} ->
        {:ok, response}

      {:error, %Tesla.Env{status: status, body: body}} when status in 400..499 ->
        decoded_body = Jason.decode!(body)
        {:error, decoded_body["message"]}

      unmatched_response ->
        Logger.error("#{Glific.SafeLog.safe_inspect(unmatched_response)}")
        {:error, "Something went wrong, not able to submit the template for approval."}
    end
  end

  @doc """
  Setting Business Profile Details.
  Following parameters can be updated in the given form:
  %{
  addLine1: "123",
  addLine2: "panvel",
  city: "mumbai",
  state: "maharashtra",
  pinCode: 123,
  country: "india",
  vertical: "saloon",
  website1: "123.com",
  website2: "123.com",
  desc: "see desc",
  profileEmail: "123@gmail.com"}
  """
  @spec set_business_profile(integer(), map()) :: tuple()
  def set_business_profile(org_id, params \\ %{}) do
    url = app_url!(org_id) <> "/business/profile"

    body_params =
      Enum.reduce(params, %{}, fn {key, value}, acc ->
        if value == nil, do: acc, else: Map.put(acc, key, value)
      end)

    put_request(url, body_params, org_id: org_id)
  end

  @doc """
  Downloads the resource from the given url to a unique temporary file and returns its path
  """
  @spec get_resource_local_path(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def get_resource_local_path(resource_url, media_name) do
    [{Tesla.Middleware.FollowRedirects, max_redirects: 5}]
    |> Tesla.client()
    |> Tesla.get(Glific.encode_url_path(resource_url))
    |> case do
      {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
        path = local_media_path(resource_url, media_name)
        :ok = File.write!(path, body)
        {:ok, path}

      {:ok, %Tesla.Env{status: status}} ->
        {:error, "Could not download the template media, status #{status}"}

      {:error, err} ->
        {:error, "Could not download the template media: #{SafeLog.safe_inspect(err)}"}
    end
  end

  @doc """
  gets daily app usage b/w two dates
  """
  @spec get_app_usage(non_neg_integer(), String.t(), String.t()) ::
          {:error, String.t()} | {:ok, list(map())}
  def get_app_usage(org_id, from_date, to_date) do
    url = app_url!(org_id) <> "/usage?from=" <> from_date <> "&to=" <> to_date

    case get_request(url, org_id: org_id) do
      {:ok, %{"partnerAppUsageList" => result}} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Gets the remaining Gupshup balance
  """
  @spec get_balance(non_neg_integer()) :: {:ok, map()} | {:error, String.t()}
  def get_balance(org_id) do
    with {:ok, app_url} <- app_url(org_id),
         {:ok, resp} <-
           get_request(
             app_url <> "/wallet/balance",
             org_id: org_id
           ) do
      {:ok, %{"balance" => resp["walletResponse"]["currentBalance"]}}
    end
  end

  @doc """
  Call one-time configuration related Gupshup apis post credential updates
  """
  @spec apply_gupshup_settings(non_neg_integer()) :: :ok
  def apply_gupshup_settings(org_id) do
    try do
      {:ok, _} = SeedsMigration.submit_otp_template_for_org(org_id)
      {:ok, _} = enable_template_messaging(org_id)
      {:ok, _} = set_subscription(org_id)
      :ok
    rescue
      error ->
        Glific.log_exception(%Error{
          message: "Error occurred while applying gupshup settings",
          reason: error
        })

        :ok
    end

    # Outside the try above, so a failed earlier step (e.g. an OTP template that already exists on a
    # credential re-save) doesn't skip it.
    set_whatsapp_forms_subscription(org_id)
    :ok
  end

  @doc """
  Subscribes the organization's app to WhatsApp Form replies, which Gupshup sends only on this V3 webhook.
  """
  @spec set_whatsapp_forms_subscription(non_neg_integer()) :: :ok | {:error, String.t()}
  def set_whatsapp_forms_subscription(org_id) do
    case set_subscription(org_id, nil, ["FLOW_MESSAGE"], 3, "whatsapp_forms_webhook") do
      {:ok, _response} ->
        :ok

      {:error, %Tesla.Env{status: 400, body: body}} when is_binary(body) ->
        if String.contains?(body, "Duplicate component tag"),
          do: :ok,
          else: report_whatsapp_forms_subscription_failure(org_id, body)

      {:error, error} ->
        report_whatsapp_forms_subscription_failure(org_id, error)
    end
  rescue
    error -> report_whatsapp_forms_subscription_failure(org_id, error)
  end

  @spec report_whatsapp_forms_subscription_failure(non_neg_integer(), any()) ::
          {:error, String.t()}
  defp report_whatsapp_forms_subscription_failure(org_id, reason) do
    Glific.log_error(
      "Failed to set the WhatsApp Forms webhook subscription for org #{org_id}: " <>
        Glific.SafeLog.safe_inspect(reason)
    )
  end

  @doc """
  Fetch HSM templates using partner token (Gupshup partner API)
  """
  @spec get_templates(non_neg_integer()) :: {:ok, any()} | {:error, String.t()}
  def get_templates(org_id) do
    with {:ok, %{partner_app_token: token}} <- get_partner_app_token(org_id) do
      url = app_url!(org_id) <> "/templates"
      headers = [{"Authorization", token}]
      get(url, headers: headers)
    end
  end

  @doc """
  Fetches Meta's pre-approved WhatsApp template library from Gupshup's
  Partner API (`GET <app_url>/template/metalibrary`) — read-only, no query
  filters; the UI searches/filters the cached result client-side instead.
  """
  @spec get_library_templates(non_neg_integer()) :: {:ok, map()} | {:error, String.t()}
  def get_library_templates(org_id) do
    (app_url!(org_id) <> "/template/metalibrary")
    |> get_request(org_id: org_id, adapter: [recv_timeout: @library_templates_recv_timeout])
  end

  @global_organization_id 0
  @doc """
  Returns the cached partner token, logging in to Gupshup when none is cached.
  """
  @spec get_partner_token :: {:ok, map()} | {:error, any}
  def get_partner_token do
    # disabling the cache refresh because by default whenever
    # we fetch the info from cache it refreshes the TTL
    {:ok, partner_token} =
      Caches.get(@global_organization_id, "partner_token", refresh_cache: false)

    if partner_token,
      do: {:ok, %{partner_token: partner_token}},
      else: fetch_partner_token()
  end

  @spec fetch_partner_token :: {:ok, map()} | {:error, any}
  defp fetch_partner_token do
    url = @partner_url <> "/login"
    credentials = Saas.isv_credentials()
    client_secret = Application.get_env(:glific, :gupshup_partner_client_secret)

    case client_secret do
      secret when secret in [nil, ""] ->
        Glific.log_exception(%Error{
          message: "Partner token fetch failed",
          reason: "Gupshup partner client secret is missing"
        })

        {:error, "Could not fetch the partner token"}

      _ ->
        request_params = %{"email" => credentials["email"], "password" => client_secret}

        post(url, request_params, headers: [])
        |> case do
          {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
            res = Jason.decode!(body)

            {:ok, token} =
              Caches.set(@global_organization_id, "partner_token", res["token"],
                ttl: :timer.hours(22)
              )

            {:ok, %{partner_token: token}}

          {_status, response} ->
            Glific.log_exception(%Error{message: "Partner token fetch failed", reason: response})
            {:error, "Could not fetch the partner token"}
        end
    end
  end

  @doc """
  Returns the organization's app `Authorization` value: cached, else a minted universal app token, else its stored app token.
  """
  @spec get_partner_app_token(non_neg_integer) ::
          {:error, String.t()} | {:ok, %{partner_app_token: String.t()}}
  def get_partner_app_token(org_id) do
    case fetch_cached_token(org_id, "partner_app_token", fn -> fetch_partner_app_token(org_id) end) do
      {:ok, partner_app_token} ->
        {:ok, %{partner_app_token: partner_app_token}}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, "Could not fetch the partner app token: #{SafeLog.safe_inspect(reason)}"}
    end
  end

  # Caches.fetch runs one loader per key while concurrent cold-cache callers wait for it, so a
  # burst of requests mints one token instead of exhausting Gupshup's rate limit and token cap.
  @spec fetch_cached_token(non_neg_integer, String.t(), (-> {:ok, String.t()} | {:error, any()})) ::
          {:ok, String.t()} | {:error, any()}
  defp fetch_cached_token(org_id, key, load_fn) do
    case Caches.fetch(org_id, key, fn _key ->
           with {:ok, token} <- load_fn.(), do: {:ignore, token}
         end) do
      {status, token} when status in [:ok, :ignore] and is_binary(token) -> {:ok, token}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  @spec fetch_partner_app_token(non_neg_integer) :: {:ok, String.t()} | {:error, String.t()}
  defp fetch_partner_app_token(org_id) do
    # The cache loader runs in a Cachex process that has no organization in its process state.
    Repo.put_organization_id(org_id)

    with :none <- stored_universal_app_token(org_id) do
      case mint_universal_app_token(org_id) do
        {:ok, authorization} ->
          store_universal_app_token(org_id, authorization)

        {:error, :universal_token_not_configured} ->
          stored_partner_app_token(org_id, :timer.hours(22))

        {:error, reason} ->
          Glific.log_error(
            "Universal app token mint failed for org #{org_id}, using the stored app token: " <>
              SafeLog.safe_inspect(reason)
          )

          # Short TTL so a transient mint failure is retried soon instead of pinning the legacy token.
          stored_partner_app_token(org_id, :timer.minutes(5))
      end
    end
  end

  # A universal app token lives 24h. Gupshup allows 10 app token mints a minute, so each org
  # renews at a random point in its last hours instead of every org that minted together (e.g.
  # after a deploy) renewing in the same minute.
  @app_token_min_ttl :timer.hours(20)
  @app_token_max_ttl :timer.hours(23)

  @spec app_token_ttl :: pos_integer()
  defp app_token_ttl,
    do: @app_token_min_ttl + :rand.uniform(@app_token_max_ttl - @app_token_min_ttl)

  # Restarts clear the cache; reusing the stored token avoids a mint per org on every deploy,
  # which would hit Gupshup's mint rate limit and its cap of 3 active app tokens per app.
  @spec stored_universal_app_token(non_neg_integer) :: {:ok, String.t()} | :none
  defp stored_universal_app_token(org_id) do
    with {:ok,
          %{
            secrets: %{
              "universal_app_token" => token,
              "universal_app_token_refresh_at" => refresh_at
            }
          }}
         when is_binary(token) and is_integer(refresh_at) <-
           Partners.get_credential(%{organization_id: org_id, shortcode: "gupshup"}),
         ttl when ttl > 0 <- refresh_at - System.system_time(:millisecond) do
      Caches.set(org_id, "partner_app_token", token, ttl: ttl)
    else
      _ -> :none
    end
  end

  @spec store_universal_app_token(non_neg_integer, String.t()) :: {:ok, String.t()}
  defp store_universal_app_token(org_id, authorization) do
    ttl = app_token_ttl()
    refresh_at = System.system_time(:millisecond) + ttl

    with {:error, reason} <-
           Partners.put_gupshup_universal_app_token(org_id, authorization, refresh_at) do
      Glific.log_error(
        "Could not store the universal app token for org #{org_id}: " <>
          SafeLog.safe_inspect(reason)
      )
    end

    Caches.set(org_id, "partner_app_token", authorization, ttl: ttl)
  end

  @doc """
  Mints a universal app token for the organization's Gupshup app, returned as a `Bearer` value.
  """
  @spec mint_universal_app_token(non_neg_integer) :: {:ok, String.t()} | {:error, any()}
  def mint_universal_app_token(org_id) do
    with {:ok, universal_token} <- get_universal_token(),
         {:ok, app_url} <- app_url(org_id) do
      (app_url <> "/token")
      |> post(%{"name" => token_name()},
        headers: [{"Authorization", "Bearer " <> universal_token}]
      )
      |> case do
        {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
          decode_minted_token(body, "Bearer ")

        {:ok, %Tesla.Env{status: 401} = response} ->
          clear_universal_token()
          {:error, response}

        error ->
          {:error, error}
      end
    end
  end

  # Gupshup caps a universal token at 60 days on its own clock, so stay a day under that.
  @universal_token_lifetime :timer.hours(24 * 59)
  @universal_token_renew_before :timer.hours(48)

  @doc """
  Returns the partner universal token from the cache, else the one stored in the SaaS credentials, else a newly minted one.
  """
  @spec get_universal_token :: {:ok, String.t()} | {:error, any()}
  def get_universal_token do
    fetch_cached_token(@global_organization_id, "universal_token", &load_universal_token/0)
  end

  @spec load_universal_token :: {:ok, String.t()} | {:error, any()}
  defp load_universal_token do
    partner_id = Application.get_env(:glific, :gupshup_partner_id)
    client_secret = Application.get_env(:glific, :gupshup_partner_client_secret)

    if partner_id in [nil, ""] or client_secret in [nil, ""] do
      {:error, :universal_token_not_configured}
    else
      # Restarts clear the cache; reusing the stored token keeps each environment at one
      # active universal token instead of orphaning one per restart against Gupshup's cap of 3.
      with :none <- stored_universal_token(), do: mint_universal_token(partner_id, client_secret)
    end
  end

  @spec stored_universal_token :: {:ok, String.t()} | :none
  defp stored_universal_token do
    with %{"universal_token" => encrypted_token, "universal_token_expires_at" => expires_at}
         when is_binary(encrypted_token) and is_integer(expires_at) <- Saas.isv_credentials(),
         ttl when ttl > 0 <-
           expires_at - @universal_token_renew_before - System.system_time(:millisecond),
         {:ok, token} <- decrypt_universal_token(encrypted_token) do
      Caches.set(@global_organization_id, "universal_token", token, ttl: ttl)
    else
      _ -> :none
    end
  end

  # isv_credentials is a plain map column, so the token is encrypted with the same vault that
  # protects organization credential secrets.
  @spec encrypt_universal_token(String.t()) :: {:ok, String.t()} | {:error, any()}
  defp encrypt_universal_token(token) do
    with {:ok, ciphertext} <- Vault.encrypt(token), do: {:ok, Base.encode64(ciphertext)}
  end

  @spec decrypt_universal_token(String.t()) :: {:ok, String.t()} | :error
  defp decrypt_universal_token(encrypted_token) do
    with {:ok, ciphertext} <- Base.decode64(encrypted_token),
         {:ok, token} <- Vault.decrypt(ciphertext) do
      {:ok, token}
    else
      _ -> :error
    end
  rescue
    # Cloak raises instead of returning an error on ciphertext too short to carry its tag.
    _ -> :error
  end

  @spec mint_universal_token(String.t(), String.t()) :: {:ok, String.t()} | {:error, any()}
  defp mint_universal_token(partner_id, client_secret) do
    expires_at = System.system_time(:millisecond) + @universal_token_lifetime

    request_params = %{
      "email" => Saas.isv_credentials()["email"],
      "clientSecret" => client_secret,
      "name" => token_name(),
      "expiry" => expires_at
    }

    "https://partner.gupshup.io/partner/#{partner_id}/auth/token"
    |> post(request_params, headers: [])
    |> case do
      {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
        with {:ok, token} <- decode_minted_token(body, ""),
             {:ok, encrypted_token} <- encrypt_universal_token(token),
             {:ok, _saas} <-
               Saas.update_isv_credentials(
                 &Map.merge(&1, %{
                   "universal_token" => encrypted_token,
                   "universal_token_expires_at" => expires_at
                 })
               ) do
          Caches.set(@global_organization_id, "universal_token", token,
            ttl: @universal_token_lifetime - @universal_token_renew_before
          )
        end

      error ->
        {:error, error}
    end
  end

  @spec clear_universal_token :: any()
  defp clear_universal_token do
    Caches.remove(@global_organization_id, ["universal_token"])

    Saas.update_isv_credentials(&Map.drop(&1, ["universal_token", "universal_token_expires_at"]))
  end

  @spec decode_minted_token(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp decode_minted_token(body, prefix) do
    case Jason.decode(body) do
      {:ok, %{"token" => token}} when is_binary(token) and token != "" -> {:ok, prefix <> token}
      _ -> {:error, "Token missing in Gupshup mint response"}
    end
  end

  # Gupshup rejects a name already used by an active token, so every mint gets a fresh one.
  @spec token_name :: String.t()
  defp token_name, do: "glific-#{System.system_time(:millisecond)}"

  @spec stored_partner_app_token(non_neg_integer, non_neg_integer) ::
          {:ok, String.t()} | {:error, String.t()}
  defp stored_partner_app_token(org_id, ttl) do
    case Partners.organization(org_id).services["bsp"] do
      %{secrets: %{"app_token" => app_token}} when is_binary(app_token) and app_token != "" ->
        Caches.set(org_id, "partner_app_token", app_token, ttl: ttl)
        {:ok, app_token}

      _ ->
        Glific.log_exception(%Error{
          message: "Gupshup app token not found",
          reason: "organization_id: #{org_id}"
        })

        {:error, "Gupshup app token not found"}
    end
  end

  @doc """
  Fetches the organization's partner app token from Gupshup using the partner token.
  """
  @spec request_partner_app_token(non_neg_integer) :: {:ok, String.t()} | {:error, String.t()}
  def request_partner_app_token(org_id) do
    (app_url!(org_id) <> "/token")
    |> get_request(token_type: :partner_token)
    |> case do
      {:ok, %{"token" => %{"token" => app_token}}} when is_binary(app_token) ->
        {:ok, app_token}

      {:ok, _response} ->
        {:error, "Partner app token missing in Gupshup response"}

      {:error, error} ->
        {:error, "Could not fetch the partner app token #{Glific.SafeLog.safe_inspect(error)}"}
    end
  end

  @doc """
  Builds and returns the request headers for the given authentication type.
  """
  @spec headers(atom(), Keyword.t()) :: list()
  def headers(:app_token, opts) do
    org_id = Keyword.get(opts, :org_id)

    case get_partner_app_token(org_id) do
      {:ok, %{partner_app_token: partner_app_token}} ->
        [{"token", partner_app_token}, {"Authorization", partner_app_token}]

      error ->
        # in case we cant find the app token, log an error, but return a empty list so we proceed
        Logger.error("Could not fetch partner app token: #{Glific.SafeLog.safe_inspect(error)}")
        []
    end
  end

  def headers(:partner_token, _opts) do
    get_partner_token()
    |> case do
      {:ok, %{partner_token: partner_token}} ->
        [
          {"token", partner_token},
          {"Authorization", partner_token}
        ]

      _ ->
        []
    end
  end

  @spec post_request(String.t(), map(), Keyword.t()) :: tuple()
  defp post_request(url, data, opts) do
    req_headers =
      headers(Keyword.get(opts, :token_type, :app_token), opts)

    post(url, data, headers: req_headers)
    |> case do
      {:ok, %Tesla.Env{status: status, body: body} = resp} when status in 200..299 ->
        case Jason.decode(body) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _} -> {:error, resp}
        end

      {:ok, resp} ->
        {:error, resp}

      err ->
        {:error, err}
    end
  end

  @spec put_request(String.t(), map(), Keyword.t()) :: tuple()
  defp put_request(url, data, opts) do
    req_headers = headers(Keyword.get(opts, :token_type, :app_token), opts)

    put(url, data, headers: req_headers)
    |> case do
      {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
        {:ok, Jason.decode!(body)}

      err ->
        {:error, "#{Glific.SafeLog.safe_inspect(err)}"}
    end
  end

  @spec get_request(String.t(), Keyword.t()) :: tuple()
  defp get_request(url, opts) do
    req_headers = headers(Keyword.get(opts, :token_type, :app_token), opts)

    request_opts =
      case Keyword.get(opts, :adapter, []) do
        [] -> [headers: req_headers]
        adapter_opts -> [headers: req_headers, opts: [adapter: adapter_opts]]
      end

    get(url, request_opts)
    |> case do
      {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
        {:ok, Jason.decode!(body)}

      {:error, :timeout} ->
        {:error, "Gupshup partner API request timed out, please try again"}

      err ->
        {:error, "#{Glific.SafeLog.safe_inspect(err)}"}
    end
  end

  @spec delete_request(String.t(), Keyword.t()) :: tuple()
  defp delete_request(url, opts) do
    req_headers = headers(Keyword.get(opts, :token_type, :app_token), opts)

    delete(url, headers: req_headers)
    |> case do
      {:ok, %Tesla.Env{status: status, body: body}} when status in 200..299 ->
        {:ok, Jason.decode!(body)}

      err ->
        {:error, "#{Glific.SafeLog.safe_inspect(err)}"}
    end
  end

  @doc """
    Fetch App ID
  """
  @spec app_id(non_neg_integer()) :: {:ok, String.t()} | {:error, String.t()}
  def app_id(org_id) do
    organization = Partners.organization(org_id)
    bsp_service = organization.services["bsp"]

    cond do
      is_nil(bsp_service) ->
        {:error, "Gupshup is not active"}

      bsp_service.secrets["app_id"] in [nil, ""] ->
        {:error, "App Id not found"}

      true ->
        {:ok, bsp_service.secrets["app_id"]}
    end
  end

  @doc """
  Creates a webhook in gupshup

  - org_id - Unique organization Id
  - callback_url - Webhook callback url, defaults to auto generated url wrto org shortcode
  - modes - Different modes we want to listen to, check `@modes` for defaults
  - version - Payload format, by default its v2 (gupshup format)
  """
  @spec set_subscription(
          non_neg_integer(),
          String.t() | nil,
          list(String.t()),
          non_neg_integer(),
          String.t() | nil
        ) ::
          tuple()
  def set_subscription(org_id, callback_url \\ nil, modes \\ [], version \\ 2, tag \\ nil)
      when is_list(modes) do
    url = app_url!(org_id) <> "/subscription"
    organization = Partners.organization(org_id)

    # sometimes callback url can be ngrok or other test urls, in that
    # case we can pass in the function
    callback_url =
      if is_nil(callback_url) do
        Glific.api_callback_base(organization.shortcode) <> "/gupshup"
      else
        callback_url
      end

    # modes can be passed in params,
    # if we want to add a newly introduced event other than
    # the defaults

    tag =
      if is_nil(tag),
        do: "webhook_#{organization.shortcode}",
        else: "#{tag}_#{organization.shortcode}"

    modes =
      if modes == [] do
        @modes
      else
        Enum.map_join(modes, ",", &String.upcase/1)
      end

    data = %{
      "modes" => modes,
      "tag" => tag,
      "url" => callback_url,
      "version" => version
    }

    post_request(url, data, org_id: org_id)
  end

  @spec app_id!(non_neg_integer()) :: String.t()
  defp app_id!(org_id) do
    {:ok, app_id} = app_id(org_id)
    app_id
  end

  @doc """
  Returns the complete application URL for the given organization.
  """
  @spec app_url!(non_neg_integer()) :: String.t()
  def app_url!(org_id), do: @app_url <> app_id!(org_id)

  @spec app_url(non_neg_integer()) :: {:ok, String.t()} | {:error, String.t()}
  defp app_url(org_id) do
    with {:ok, app_id} <- app_id(org_id) do
      {:ok, @app_url <> app_id}
    end
  end

  @spec local_media_path(String.t(), String.t()) :: String.t()
  defp local_media_path(resource_url, media_name) do
    file_format =
      MIME.from_path(resource_url)
      |> String.split("/")
      |> List.last()

    Path.join(
      System.tmp_dir!(),
      "template-asset-#{media_name}-#{Ecto.UUID.generate()}.#{file_format}"
    )
  end

  @spec fetch_app_details_by_app_name(String.t()) :: map() | String.t()
  defp fetch_app_details_by_app_name(app_name) do
    with {:ok, %{"partnerAppsList" => list}} <-
           get_request(@partner_url <> "/api/partnerApps", token_type: :partner_token),
         [app | _] <- Enum.filter(list, fn app -> app["name"] == app_name end) do
      app
    else
      {:error, error} ->
        Glific.log_exception(%Error{
          message: "Fetching app details for app #{app_name} failed",
          reason: error
        })

        "Fetching app details failed, please double check App name and API key are correct"

      _ ->
        "Invalid Gupshup App"
    end
  end

  @spec fetch_app_details_by_app_id(String.t()) :: map() | String.t()
  defp fetch_app_details_by_app_id(app_id) do
    url = @app_url <> app_id <> "/details"

    url
    |> get_request(token_type: :partner_token)
    |> case do
      {:ok, %{"appDetails" => app_details}} ->
        app_details

      {:error, error} ->
        Glific.log_exception(%Error{
          message: "Fetching app details for app #{app_id} failed",
          reason: error
        })

        "Fetching app details failed, please double check App name, App ID and API key are correct"
    end
  end
end
