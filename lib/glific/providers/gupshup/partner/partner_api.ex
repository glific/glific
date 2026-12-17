defmodule Glific.Providers.Gupshup.PartnerAPI do
  @moduledoc """
  A module to handle fetching tier related information like quality rating and app rating using partner API
  """

  alias Glific.Seeds.SeedsMigration

  alias Glific.{
    Caches,
    Partners,
    Partners.Saas,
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
      reason_str =
        if is_exception(error.reason),
          do: Exception.message(error.reason),
          else: Glific.SafeLog.safe_inspect(error.reason)

      "#{error.message} reason: #{reason_str}"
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
  @page_size 100
  @max_pages 100
  @max_retry_after_seconds 10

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
    # If we remove cache in tests, it will be flaky since some tests need to be mocked
    #  token fetch api due to parallel cache clearing
    if Application.get_env(:glific, :environment) != :test do
      Glific.Caches.remove(org_id, ["partner_app_token"])
    end

    apply_otp_template_step(org_id)
    apply_settings_step(org_id, "enable template messaging", &enable_template_messaging/1)
    apply_settings_step(org_id, "set subscription", &set_subscription/1)
    set_whatsapp_forms_subscription(org_id)
    :ok
  end

  @spec apply_otp_template_step(non_neg_integer()) :: :ok | {:error, String.t()}
  defp apply_otp_template_step(org_id) do
    case SeedsMigration.submit_otp_template_for_org(org_id) do
      {:ok, _} ->
        :ok

      {:error, [_, reason]} when is_binary(reason) ->
        if String.contains?(reason, "Template Already exists"),
          do: :ok,
          else: log_settings_step_failure(org_id, "submit OTP template", reason)

      {:error, error} ->
        log_settings_step_failure(org_id, "submit OTP template", error)
    end
  end

  @spec apply_settings_step(
          non_neg_integer(),
          String.t(),
          (non_neg_integer() -> {:ok, any()} | {:error, any()})
        ) :: :ok | {:error, String.t()}
  defp apply_settings_step(org_id, step_name, step_fn) do
    case step_fn.(org_id) do
      {:ok, _} -> :ok
      {:error, error} -> log_settings_step_failure(org_id, step_name, error)
    end
  end

  @spec log_settings_step_failure(non_neg_integer(), String.t(), any()) :: {:error, String.t()}
  defp log_settings_step_failure(org_id, step_name, reason) do
    Glific.log_error(
      "Failed to #{step_name} for org #{org_id}: " <> SafeLog.safe_inspect(reason)
    )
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
  Fetch every HSM template of the organization's app, page by page; fails if any page fails
  """
  @spec get_templates(non_neg_integer()) :: {:ok, list(map())} | {:error, String.t()}
  def get_templates(org_id) do
    with {:ok, authorization} <- app_authorization(org_id) do
      url = app_url!(org_id) <> "/template/list"
      fetch_template_pages(url, [{"Authorization", authorization}], 1, [])
    end
  end

  @spec fetch_template_pages(String.t(), list(), pos_integer(), list()) ::
          {:ok, list(map())} | {:error, String.t()}
  defp fetch_template_pages(_url, _headers, page_no, _pages) when page_no > @max_pages,
    do: {:error, "Template list has more than #{@max_pages} pages"}

  defp fetch_template_pages(url, headers, page_no, pages) do
    with {:ok, templates} <- fetch_template_page(url, headers, page_no, true) do
      pages = [templates | pages]

      if length(templates) < @page_size do
        # Pages are ordered by last modified time, so a template edited mid-sync can repeat
        all_templates =
          pages
          |> Enum.reverse()
          |> List.flatten()
          |> Enum.uniq_by(& &1["id"])

        {:ok, all_templates}
      else
        fetch_template_pages(url, headers, page_no + 1, pages)
      end
    end
  end

  @spec fetch_template_page(String.t(), list(), pos_integer(), boolean()) ::
          {:ok, list(map())} | {:error, String.t()}
  defp fetch_template_page(url, headers, page_no, retry?) do
    url
    |> get(headers: headers, query: [pageNo: page_no, pageSize: @page_size])
    |> case do
      {:ok, %Tesla.Env{status: 200, body: body}} ->
        decode_templates(body, page_no)

      {:ok, %Tesla.Env{status: 429} = env} when retry? ->
        env
        |> retry_after_seconds()
        |> :timer.seconds()
        |> Process.sleep()

        fetch_template_page(url, headers, page_no, false)

      error ->
        {:error,
         "Fetching templates page #{page_no} failed: #{Glific.SafeLog.safe_inspect(error)}"}
    end
  end

  @spec decode_templates(String.t(), pos_integer()) :: {:ok, list(map())} | {:error, String.t()}
  defp decode_templates(body, page_no) do
    case Jason.decode(body) do
      {:ok, %{"templates" => templates}} when is_list(templates) -> {:ok, templates}
      _ -> {:error, "Invalid templates response for page #{page_no}"}
    end
  end

  @spec retry_after_seconds(Tesla.Env.t()) :: non_neg_integer()
  defp retry_after_seconds(%Tesla.Env{headers: headers}) do
    Enum.find_value(headers, 1, fn {name, value} ->
      with "x-rate-limit-retry-after-seconds" <- String.downcase(name),
           {seconds, _} <- Integer.parse(value) do
        seconds
        |> max(0)
        |> min(@max_retry_after_seconds)
      else
        _ -> nil
      end
    end)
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
  Returns the token for the organization's app-level APIs: the partner universal token, else its stored partner app token.
  """
  @spec get_app_token(non_neg_integer) ::
          {:error, String.t()}
          | {:ok, %{universal_token: String.t()}}
          | {:ok, %{partner_app_token: String.t()}}
  def get_app_token(org_id) do
    case get_universal_token() do
      {:ok, universal_token} -> {:ok, %{universal_token: universal_token}}
      {:error, _reason} -> cached_partner_app_token(org_id)
    end
  end

  @doc """
  Returns the `Authorization` header value for the organization's app-level APIs.
  """
  @spec app_authorization(non_neg_integer) :: {:ok, String.t()} | {:error, String.t()}
  def app_authorization(org_id) do
    case get_app_token(org_id) do
      {:ok, %{universal_token: universal_token}} -> {:ok, "Bearer " <> universal_token}
      {:ok, %{partner_app_token: partner_app_token}} -> {:ok, partner_app_token}
      error -> error
    end
  end

  @spec cached_partner_app_token(non_neg_integer) ::
          {:error, String.t()} | {:ok, %{partner_app_token: String.t()}}
  defp cached_partner_app_token(org_id) do
    {:ok, partner_app_token} = Caches.get(org_id, "partner_app_token", refresh_cache: false)

    if partner_app_token,
      do: {:ok, %{partner_app_token: partner_app_token}},
      else: stored_partner_app_token(org_id)
  end

  # A day-long token limits exposure if it leaks, and one orphaned by a failed revoke frees its
  # slot in Gupshup's cap of 3 within a day. Gupshup rejects an expiry under 24h by its own clock,
  # so an hour of margin covers request latency and clock skew.
  @universal_token_lifetime :timer.hours(25)
  @universal_token_renew_before :timer.hours(7)
  # Gupshup allows 3 universal token mints a minute, so a failed mint is retried after a pause
  # instead of on every request.
  @universal_token_retry_after :timer.minutes(15)

  @doc """
  Returns the partner universal token from the cache, else the one stored in the SaaS credentials, else a newly minted one.
  """
  @spec get_universal_token :: {:ok, String.t()} | {:error, any()}
  def get_universal_token do
    # Caches.fetch runs one loader while concurrent cold-cache callers wait for it, so a burst of
    # requests mints one token instead of exhausting Gupshup's rate limit and token cap.
    case Caches.fetch(@global_organization_id, "universal_token", fn _key ->
           with {:ok, value, ttl} <- load_universal_token(), do: {:commit, value, ttl: ttl}
         end) do
      {:commit, token, _options} when is_binary(token) -> {:ok, token}
      {:ok, token} when is_binary(token) -> {:ok, token}
      {:error, reason} -> {:error, reason}
      _unavailable -> {:error, :universal_token_unavailable}
    end
  end

  @spec load_universal_token :: {:ok, String.t() | :unavailable, pos_integer} | {:error, any()}
  defp load_universal_token do
    partner_id = Application.get_env(:glific, :gupshup_partner_id)
    client_secret = Application.get_env(:glific, :gupshup_partner_client_secret)

    if partner_id in [nil, ""] or client_secret in [nil, ""] do
      {:error, :universal_token_not_configured}
    else
      # Restarts clear the cache; reusing the stored token keeps each environment at one
      # active universal token instead of orphaning one per restart against Gupshup's cap of 3.
      case stored_universal_token() do
        {:ok, token, expires_at} ->
          case expires_at - @universal_token_renew_before - System.system_time(:millisecond) do
            ttl when ttl > 0 -> {:ok, token, ttl}
            _ -> refresh_universal_token(partner_id, client_secret, {token, expires_at})
          end

        :none ->
          refresh_universal_token(partner_id, client_secret, nil)
      end
    end
  end

  @spec stored_universal_token :: {:ok, String.t(), integer()} | :none
  defp stored_universal_token do
    with %{"universal_token" => encrypted_token, "universal_token_expires_at" => expires_at}
         when is_binary(encrypted_token) and is_integer(expires_at) <- Saas.isv_credentials(),
         true <- expires_at > System.system_time(:millisecond),
         {:ok, token} <- decrypt_universal_token(encrypted_token) do
      {:ok, token, expires_at}
    else
      _ -> :none
    end
  end

  @spec refresh_universal_token(String.t(), String.t(), {String.t(), integer()} | nil) ::
          {:ok, String.t() | :unavailable, pos_integer}
  defp refresh_universal_token(partner_id, client_secret, current) do
    case mint_universal_token(partner_id, client_secret) do
      {:ok, token, ttl} ->
        revoke_replaced_universal_token(partner_id, token, current)
        {:ok, token, ttl}

      {:error, reason} ->
        Glific.log_error("Gupshup universal token mint failed: " <> SafeLog.safe_inspect(reason))
        retry_universal_token_later(current)
    end
  end

  # A token still inside its renewal window remains valid, so it keeps serving until a retry
  # succeeds; with no usable token callers fall back to the stored app token meanwhile.
  @spec retry_universal_token_later({String.t(), integer()} | nil) ::
          {:ok, String.t() | :unavailable, pos_integer}
  defp retry_universal_token_later(nil), do: {:ok, :unavailable, @universal_token_retry_after}

  defp retry_universal_token_later({token, expires_at}) do
    remaining = expires_at - System.system_time(:millisecond)
    {:ok, token, max(min(@universal_token_retry_after, remaining), 1)}
  end

  # Staging and production share the partner admin's cap of 3 active universal tokens, so the
  # replaced token is revoked instead of holding a slot until it expires.
  @spec revoke_replaced_universal_token(String.t(), String.t(), {String.t(), integer()} | nil) ::
          :ok | :error
  defp revoke_replaced_universal_token(_partner_id, _token, nil), do: :ok

  defp revoke_replaced_universal_token(partner_id, token, {replaced_token, _expires_at}) do
    partner_auth_request("#{partner_id}/auth/revoke",
      form: %{"token" => replaced_token},
      auth: {:bearer, token}
    )
    |> case do
      {:ok, %Req.Response{status: status}} when status in 200..299 or status == 410 ->
        :ok

      error ->
        Glific.log_error(
          "Could not revoke the replaced Gupshup universal token: " <>
            SafeLog.safe_inspect(error)
        )

        :error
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

  @spec mint_universal_token(String.t(), String.t()) ::
          {:ok, String.t(), pos_integer} | {:error, any()}
  defp mint_universal_token(partner_id, client_secret) do
    expires_at = System.system_time(:millisecond) + @universal_token_lifetime

    request_params = %{
      "email" => Saas.isv_credentials()["email"],
      "clientSecret" => client_secret,
      # Gupshup rejects a name already used by an active token, so every mint gets a fresh one.
      "name" => "glific-#{System.system_time(:millisecond)}",
      "expiry" => expires_at
    }

    with {:ok, %Req.Response{status: status, body: body}} when status in 200..299 <-
           partner_auth_request("#{partner_id}/auth/token", form: request_params),
         {:ok, token} <- decode_minted_token(body),
         {:ok, encrypted_token} <- encrypt_universal_token(token),
         {:ok, _saas} <-
           Saas.update_isv_credentials(%{
             "universal_token" => encrypted_token,
             "universal_token_expires_at" => expires_at
           }) do
      {:ok, token, @universal_token_lifetime - @universal_token_renew_before}
    else
      {:ok, %Req.Response{} = response} -> {:error, response}
      {:error, _reason} = error -> error
    end
  end

  @spec partner_auth_request(String.t(), Keyword.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  defp partner_auth_request(path, options) do
    options = [url: "https://partner.gupshup.io/partner/" <> path] ++ options

    case Application.get_env(:glific, :gupshup_partner_req_plug) do
      nil -> Req.post(options)
      plug -> Req.post([plug: plug] ++ options)
    end
  end

  @spec decode_minted_token(any()) :: {:ok, String.t()} | {:error, String.t()}
  defp decode_minted_token(%{"token" => token}) when is_binary(token) and token != "",
    do: {:ok, token}

  defp decode_minted_token(_body), do: {:error, "Token missing in Gupshup mint response"}

  @spec stored_partner_app_token(non_neg_integer) ::
          {:error, String.t()} | {:ok, %{partner_app_token: String.t()}}
  defp stored_partner_app_token(org_id) do
    case Partners.organization(org_id).services["bsp"] do
      %{secrets: %{"app_token" => app_token}} when is_binary(app_token) and app_token != "" ->
        Caches.set(org_id, "partner_app_token", app_token, ttl: :timer.hours(22))
        {:ok, %{partner_app_token: app_token}}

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

    case get_app_token(org_id) do
      # Gupshup rejects a universal token (401) when it is also sent in the `token` header.
      {:ok, %{universal_token: universal_token}} ->
        [{"Authorization", "Bearer " <> universal_token}]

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
    case find_partner_app(app_name, 1) do
      {:ok, nil} ->
        "Invalid Gupshup App"

      {:ok, app} ->
        app

      {:error, error} ->
        Glific.log_exception(%Error{
          message: "Fetching app details for app #{app_name} failed",
          reason: error
        })

        "Fetching app details failed, please double check App name and API key are correct"
    end
  end

  @spec find_partner_app(String.t(), pos_integer()) :: {:ok, map() | nil} | {:error, any()}
  defp find_partner_app(app_name, page) do
    query = URI.encode_query(page: page, pageSize: @page_size, searchTerm: app_name)

    (@partner_url <> "/api/partnerApps?" <> query)
    |> get_request(token_type: :partner_token)
    |> case do
      {:ok, %{"partnerAppsList" => apps} = response} ->
        app = Enum.find(apps, &(&1["name"] == app_name))

        # searchTerm matches substrings, so the exact name can sit on a later page
        if is_nil(app) and more_pages?(response, page),
          do: find_partner_app(app_name, page + 1),
          else: {:ok, app}

      {:ok, _response} ->
        {:ok, nil}

      error ->
        error
    end
  end

  @spec more_pages?(map(), pos_integer()) :: boolean()
  defp more_pages?(%{"totalPages" => total_pages}, page) when is_integer(total_pages),
    do: page < total_pages

  defp more_pages?(_response, _page), do: false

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
