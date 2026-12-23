defmodule Glific.Providers.Maytapi.ApiClient do
  @moduledoc """
  Https API client to interact with Maytapi
  """

  alias Glific.{Contacts, Partners, SafeLog}

  @maytapi_url "https://api.maytapi.com/api"

  use Tesla

  @spec headers(String.t()) :: list()
  defp headers(token),
    do: [
      {"accept", "application/json"},
      {"Content-Type", "application/json"},
      {"x-maytapi-key", token}
    ]

  # getGroups on a phone in many/large groups routinely takes longer than the
  # Hackney default 5s recv_timeout, so the GET would time out before Maytapi
  # responded. Bump the read timeout to match the write path's intent.
  @get_recv_timeout 30_000

  @doc """
  Making Tesla get call and adding api key in header. `path` is a
  `Tesla.Middleware.PathParams`-templated route (e.g. `/:product_id/:phone_id/getGroups`)
  so AppSignal groups all calls to this endpoint under one entry instead of one per
  product_id/phone_id combination.
  """
  @spec maytapi_get(String.t(), keyword(), String.t()) :: Tesla.Env.result()
  def maytapi_get(path, path_params, token),
    do:
      :read
      |> client()
      |> Tesla.get(path,
        headers: headers(token),
        opts: [adapter: [recv_timeout: @get_recv_timeout], path_params: path_params]
      )
      |> log_on_failure(path, path_params)

  # Group operations (createGroup, group/add, group/remove)
  # trigger real WhatsApp actions on the device and can take well over the
  # Hackney default 5s recv_timeout. Bump the read timeout so these don't
  # time out before Maytapi responds.
  @post_recv_timeout 60_000

  # Maytapi's code for "the WhatsApp instance's lib isn't loaded yet" — a
  # transient state for a few seconds after a restart/reconnect. Maytapi returns
  # it as HTTP 200 with `success: false`, so the Tesla retry below inspects the
  # body (not just the status) to catch and retry it.
  @instance_not_ready_code "W05"

  # Shown to the user when Maytapi fails with something we don't have a specific
  # message for. The raw detail is always logged separately.
  @generic_error "WhatsApp couldn't complete this action right now. Please try again in a moment."

  @not_connected_error "This WhatsApp number isn't connected right now. Check its status or reconnect it, then try again."
  @create_group_error "Couldn't create the WhatsApp group. This usually means WhatsApp is temporarily blocking group creation from this number (a WhatsApp/Meta-side restriction). Try another linked number, or try again in a little while."
  @cannot_add_error "Couldn't add this number to the WhatsApp group. The number may be invalid or may not allow being added to groups."
  @phone_jid_domains ["c.us", "s.whatsapp.net"]

  @doc """
  Making Tesla post call and adding api key in header. `path` is a
  `Tesla.Middleware.PathParams`-templated route, same as `maytapi_get/3`.
  """
  @spec maytapi_post(String.t(), keyword(), any(), String.t()) :: Tesla.Env.result()
  def maytapi_post(path, path_params, payload, token) do
    client(:write)
    |> Tesla.post(path, payload,
      headers: headers(token),
      opts: [adapter: [recv_timeout: @post_recv_timeout], path_params: path_params]
    )
    |> log_on_failure(path, path_params)
  end

  @doc false
  @spec fetch_credentials(non_neg_integer) :: nil | {:ok, any} | {:error, any}
  def fetch_credentials(organization_id) do
    organization = Partners.organization(organization_id)

    organization.services["maytapi"]
    |> case do
      nil ->
        {:error, "Maytapi is not active"}

      credentials ->
        merged_credentials = Map.merge(credentials.secrets, credentials.keys)
        {:ok, merged_credentials}
    end
  end

  @doc """
  Fetches group using Maytapi API and sync it in Glific

  ## Examples

      iex> list_wa_groups()
      [%Group{}, ...]

  """
  @spec list_wa_groups(non_neg_integer(), non_neg_integer()) :: Tesla.Env.result()
  def list_wa_groups(org_id, phone_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      maytapi_get(
        "/:product_id/:phone_id/getGroups",
        [product_id: product_id, phone_id: phone_id],
        token
      )
    end
  end

  @doc """
  Fetches the phones linked to the org's Maytapi account. Returns the decoded
  list of phone maps (`{:ok, [%{"id" => ..., "status" => ..., ...}, ...]}`) or
  `{:error, message}`.
  """
  @spec list_wa_managed_phones(non_neg_integer()) :: {:ok, [map()]} | {:error, String.t()}
  def list_wa_managed_phones(org_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      "/:product_id/listPhones"
      |> maytapi_get([product_id: product_id], token)
      |> handle_maytapi_response(:list_phones)
    end
  end

  @doc """
  Fetches the current screen for a phone. When the phone is on the WhatsApp login
  screen (status `qr-screen`), this is the QR image to rescan — the surface we
  expose so admins can reconnect a disconnected phone from Glific.

  Maytapi returns the screen as raw PNG bytes, so this returns `{:ok, data_url}`
  (a `data:image/png;base64,...` string the frontend can render) or
  `{:error, message}`; the raw HTTP/Tesla layer is handled here.
  """
  @spec fetch_phone_screen(non_neg_integer(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  def fetch_phone_screen(org_id, phone_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      "/:product_id/:phone_id/screen"
      |> maytapi_get([product_id: product_id, phone_id: phone_id], token)
      |> handle_screen_response()
    end
  end

  @doc """
  Logs a phone out of its WhatsApp session so Maytapi shows a fresh QR to relink.
  Returns `:ok` or `{:error, message}`.
  """
  @spec logout_phone(non_neg_integer(), non_neg_integer()) :: :ok | {:error, String.t()}
  def logout_phone(org_id, phone_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      # logout takes no parameters. This client has no JSON middleware (see
      # `client/1`), so bodies are always pre-encoded strings — send an empty one.
      "/:product_id/:phone_id/logout"
      |> maytapi_post([product_id: product_id, phone_id: phone_id], "{}", token)
      |> handle_maytapi_response()
    end
  end

  # On success the `screen` endpoint returns the raw PNG bytes of the phone's
  # current screen (the QR image when it's on the login screen). On failure it
  # returns a JSON error body (still HTTP 200). So only a body that is actually a
  # PNG is Base64-encoded into a data-url; anything else is treated as an error
  # (`screen_error/1`) rather than handed back as a bogus QR image.
  @spec handle_screen_response(Tesla.Env.result()) :: {:ok, String.t()} | {:error, String.t()}
  defp handle_screen_response({:ok, %Tesla.Env{status: status, body: body}})
       when status in 200..299 do
    if png?(body) do
      {:ok, "data:image/png;base64," <> Base.encode64(body)}
    else
      screen_error(body)
    end
  end

  defp handle_screen_response({:ok, %Tesla.Env{body: body}}) do
    Glific.log_error("Maytapi screen non-2xx response: #{SafeLog.safe_inspect(body)}")
    {:error, @generic_error}
  end

  defp handle_screen_response({:error, reason}) do
    Glific.log_error("Maytapi screen request error: #{SafeLog.safe_inspect(reason)}")
    {:error, @generic_error}
  end

  @spec png?(any()) :: boolean()
  defp png?(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: true
  defp png?(_), do: false

  # A 200 that isn't a PNG is Maytapi's JSON error shape — surface its message.
  @spec screen_error(binary()) :: {:error, String.t()}
  defp screen_error(body) do
    case Jason.decode(body) do
      {:ok, %{"message" => message}} when is_binary(message) -> {:error, message}
      _ -> {:error, @generic_error}
    end
  end

  @doc """
  Fetches one message from Maytapi by the id `sendMessage` returned or its WhatsApp message id
  """
  @spec get_message(non_neg_integer(), non_neg_integer(), String.t()) ::
          {:ok, map()} | {:error, String.t() | {:rejected, String.t()}}
  def get_message(org_id, phone_id, msg_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      "/:product_id/:phone_id/getMessage/:msg_id"
      |> maytapi_get(
        [product_id: secrets["product_id"], phone_id: phone_id, msg_id: msg_id],
        secrets["token"]
      )
      |> handle_maytapi_response(:get_message)
    end
  end

  @doc """
  Sending message to contact
  """
  @spec send_message(non_neg_integer(), map(), non_neg_integer()) :: Tesla.Env.result()
  def send_message(org_id, payload, phone_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      Glific.Metrics.increment("Sent WAGroup msg")

      maytapi_post(
        "/:product_id/:phone_id/sendMessage",
        [product_id: product_id, phone_id: phone_id],
        Jason.encode!(payload),
        token
      )
    end
  end

  @doc """
  Removes a member from given whatsapp group. Returns `:ok` or `{:error, message}`.
  """
  @spec remove_group_member(non_neg_integer(), map(), non_neg_integer()) ::
          :ok | {:error, String.t()}
  def remove_group_member(org_id, payload, phone_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      "/:product_id/:phone_id/group/remove"
      |> maytapi_post([product_id: product_id, phone_id: phone_id], Jason.encode!(payload), token)
      |> handle_maytapi_response()
    end
  end

  @doc """
  Adds members to the given WhatsApp group. Same payload shape as
  `remove_group_member/3`: a `number` array of plain phone numbers. Returns `:ok`
  or `{:error, message}`.

  `payload` shape:
      %{conversation_id: "120363...@g.us", number: ["91xxxxxxxxxx", ...]}
  """
  @spec add_group_member(non_neg_integer(), map(), non_neg_integer()) ::
          :ok | {:error, String.t()}
  def add_group_member(org_id, payload, phone_id) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      "/:product_id/:phone_id/group/add"
      |> maytapi_post([product_id: product_id, phone_id: phone_id], Jason.encode!(payload), token)
      |> handle_maytapi_response({:add_group_member, requested_numbers(payload)})
    end
  end

  @doc """
  Sets the maytapi webhook for the org
  """
  @spec set_webhook(non_neg_integer(), map()) :: Tesla.Env.result()
  def set_webhook(org_id, payload) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      maytapi_post(
        "/:product_id/setWebhook",
        [product_id: product_id],
        Jason.encode!(payload),
        token
      )
    end
  end

  @doc """
  Creates a new WhatsApp group from one of the org's managed phones and returns
  the new group's `bsp_id` plus the participant/admin lists Maytapi echoes back.

  `payload` shape (per Maytapi docs):
      %{name: "Group name", numbers: ["91xxxxxxxxxx", ...]}

  The calling `phone_id` becomes the group creator/admin on WhatsApp.
  """
  @spec create_group(non_neg_integer(), non_neg_integer(), map()) ::
          {:ok, %{bsp_id: String.t(), participants: [String.t()], admins: [String.t()]}}
          | {:error, String.t()}
  def create_group(org_id, phone_id, payload) do
    with {:ok, secrets} <- fetch_credentials(org_id) do
      product_id = secrets["product_id"]
      token = secrets["token"]

      "/:product_id/:phone_id/createGroup"
      |> maytapi_post([product_id: product_id, phone_id: phone_id], Jason.encode!(payload), token)
      |> handle_maytapi_response(:create)
    end
  end

  # Handles any Maytapi response. Maytapi answers HTTP 200 even on failure, with
  # `%{"success" => false, "message" => "...", "code" => "..."}`, so a 2xx status
  # alone is not enough — we decode the body and check `success`. The `:create`
  # clause extracts the new group's data; the `:list_phones` clause returns the
  # JSON array of phones; the default clause just reports `:ok`.
  # Non-2xx / transport / unexpected → `{:error, message}`.
  @spec handle_maytapi_response(
          Tesla.Env.result(),
          :create
          | :default
          | :list_phones
          | :get_message
          | {:add_group_member, [String.t()]}
        ) ::
          :ok | {:ok, map()} | {:ok, [map()]} | {:error, String.t() | {:rejected, String.t()}}
  defp handle_maytapi_response(response, type \\ :default)

  defp handle_maytapi_response({:ok, %Tesla.Env{status: status, body: body}}, :create)
       when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{"success" => true, "data" => %{"id" => id} = data}} when is_binary(id) ->
        {:ok,
         %{bsp_id: id, participants: data["participants"] || [], admins: data["admins"] || []}}

      {:ok, decoded} ->
        {:error, create_group_error(decoded)}

      _ ->
        {:error, @create_group_error}
    end
  end

  # listPhones returns a JSON array of phones on success. Errors come back as
  # Maytapi's usual {"success": false, "message": ...} shape (surface the message).
  defp handle_maytapi_response({:ok, %Tesla.Env{status: status, body: body}}, :list_phones)
       when status in 200..299 do
    case Jason.decode(body) do
      {:ok, phones} when is_list(phones) ->
        {:ok, phones}

      {:ok, %{"success" => false, "message" => message}} when is_binary(message) ->
        {:error, message}

      _ ->
        {:error, @generic_error}
    end
  end

  defp handle_maytapi_response({:ok, %Tesla.Env{status: status, body: body}}, :get_message)
       when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{"success" => true, "data" => %{"message" => message}}} when is_map(message) ->
        {:ok, message}

      # tagged apart from transport failures so callers can tell a final answer from a blip
      {:ok, %{"success" => false} = failure} ->
        {:error, {:rejected, user_facing_error(failure)}}

      _ ->
        {:error, @generic_error}
    end
  end

  defp handle_maytapi_response(
         {:ok, %Tesla.Env{status: status, body: body}},
         {:add_group_member, requested_numbers}
       )
       when status in 200..299 and is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"success" => false} = failure} ->
        {:error, user_facing_error(failure)}

      {:ok, %{"success" => true, "data" => true}} when requested_numbers != [] ->
        :ok

      {:ok, %{"success" => true, "data" => data} = decoded} when is_map(data) ->
        handle_group_add_data(data, decoded, requested_numbers)

      {:ok, decoded} ->
        unexpected_group_add_response(decoded)

      {:error, _reason} ->
        unexpected_group_add_response(body)
    end
  end

  defp handle_maytapi_response(
         {:ok, %Tesla.Env{status: status, body: body}},
         {:add_group_member, _requested_numbers}
       )
       when status in 200..299 do
    unexpected_group_add_response(body)
  end

  defp handle_maytapi_response({:ok, %Tesla.Env{status: status, body: body}}, _type)
       when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{"success" => true}} -> :ok
      {:ok, %{"success" => false} = failure} -> {:error, user_facing_error(failure)}
      _ -> {:error, @generic_error}
    end
  end

  defp handle_maytapi_response({:ok, %Tesla.Env{body: body}}, _type) do
    Glific.log_error("Maytapi non-2xx response: #{SafeLog.safe_inspect(body)}")
    {:error, @generic_error}
  end

  defp handle_maytapi_response({:error, reason}, _type) do
    Glific.log_error("Maytapi request error: #{SafeLog.safe_inspect(reason)}")
    {:error, @generic_error}
  end

  @spec user_facing_error(map()) :: String.t()
  defp user_facing_error(failure) do
    Glific.log_error("Maytapi request failed: #{SafeLog.safe_inspect(failure)}")

    cond do
      failure["code"] == @instance_not_ready_code ->
        @not_connected_error

      is_binary(failure["message"]) ->
        map_maytapi_message(failure["message"])

      true ->
        @generic_error
    end
  end

  @spec create_group_error(map()) :: String.t()
  defp create_group_error(failure) do
    Glific.log_error("Maytapi create group failed: #{SafeLog.safe_inspect(failure)}")

    message = failure["message"] || ""

    if failure["code"] == @instance_not_ready_code or
         String.contains?(String.downcase(message), "connect") do
      @not_connected_error
    else
      @create_group_error
    end
  end

  @spec map_maytapi_message(String.t(), String.t()) :: String.t()
  defp map_maytapi_message(message, fallback \\ @generic_error) do
    cond do
      String.contains?(message, "NOT_A_PARTICIPANT") ->
        "That contact isn't a participant in this WhatsApp group."

      String.contains?(String.upcase(message), "NOT_ON_WHATSAPP") ->
        "This number isn't on WhatsApp."

      true ->
        fallback
    end
  end

  @spec handle_group_add_data(map(), map(), [String.t()]) :: :ok | {:error, String.t()}
  defp handle_group_add_data(_data, decoded, []), do: unexpected_group_add_response(decoded)

  defp handle_group_add_data(data, decoded, requested_numbers) do
    with {:ok, cannot_added_set, cannot_add_map} <- parse_cannot_add(data),
         :ok <- reject_cannot_added(requested_numbers, cannot_added_set, cannot_add_map, decoded),
         {:ok, participant_set} <- parse_participants(data) do
      verify_participants(requested_numbers, participant_set, cannot_add_map, decoded)
    else
      :malformed -> unexpected_group_add_response(decoded)
      {:error, message} -> {:error, message}
    end
  end

  @spec parse_cannot_add(map()) :: {:ok, MapSet.t(), map() | nil} | :malformed
  defp parse_cannot_add(%{"cannotAdd" => nil}), do: {:ok, MapSet.new(), nil}

  defp parse_cannot_add(%{"cannotAdd" => %{"cannotAdded" => cannot_added} = cannot_add})
       when is_list(cannot_added) do
    if Enum.all?(cannot_added, &is_binary/1) do
      {:ok, normalize_phone_set(cannot_added), cannot_add}
    else
      :malformed
    end
  end

  defp parse_cannot_add(%{"cannotAdd" => _invalid}), do: :malformed
  defp parse_cannot_add(_data), do: {:ok, MapSet.new(), nil}

  @spec reject_cannot_added([String.t()], MapSet.t(), map() | nil, map()) ::
          :ok | {:error, String.t()}
  defp reject_cannot_added(requested_numbers, cannot_added_set, cannot_add_map, decoded) do
    if Enum.any?(requested_numbers, &MapSet.member?(cannot_added_set, &1)) do
      Glific.log_error(
        "Maytapi group/add rejected member: #{SafeLog.safe_inspect(decoded)}",
        false
      )

      {:error, cannot_add_error(cannot_add_map)}
    else
      :ok
    end
  end

  @spec parse_participants(map()) :: {:ok, MapSet.t()} | :malformed
  defp parse_participants(%{"participants" => participants}) when is_list(participants) do
    {:ok, normalize_phone_set(participants)}
  end

  defp parse_participants(_data), do: :malformed

  @spec verify_participants([String.t()], MapSet.t(), map() | nil, map()) ::
          :ok | {:error, String.t()}
  defp verify_participants(requested_numbers, participant_set, cannot_add_map, decoded) do
    if Enum.all?(requested_numbers, &MapSet.member?(participant_set, &1)) do
      :ok
    else
      send_appsignal? = not cannot_added_entries?(cannot_add_map)

      Glific.log_error(
        "Maytapi group/add member missing from participants: #{SafeLog.safe_inspect(decoded)}",
        send_appsignal?
      )

      {:error, missing_participant_error(cannot_add_map)}
    end
  end

  @spec cannot_added_entries?(map() | nil) :: boolean()
  defp cannot_added_entries?(%{"cannotAdded" => [_ | _]}), do: true
  defp cannot_added_entries?(_cannot_add), do: false

  @spec missing_participant_error(map() | nil) :: String.t()
  defp missing_participant_error(cannot_add) do
    if cannot_added_entries?(cannot_add) do
      cannot_add_error(cannot_add)
    else
      @generic_error
    end
  end

  @spec cannot_add_error(map() | nil) :: String.t()
  defp cannot_add_error(%{"message" => message}) when is_binary(message) do
    case message |> String.replace(~r/[\r\n]+/, " ") |> String.trim() do
      "" -> @cannot_add_error
      cleaned -> map_maytapi_message(cleaned, cleaned)
    end
  end

  defp cannot_add_error(_), do: @cannot_add_error

  @spec unexpected_group_add_response(any()) :: {:error, String.t()}
  defp unexpected_group_add_response(response) do
    Glific.log_error("Maytapi unexpected group/add response: #{SafeLog.safe_inspect(response)}")
    {:error, @generic_error}
  end

  @spec requested_numbers(any()) :: [String.t()]
  defp requested_numbers(payload) when is_map(payload) do
    raw_numbers =
      case Map.get(payload, :number) || Map.get(payload, "number") do
        list when is_list(list) -> list
        number when is_binary(number) -> [number]
        _ -> []
      end

    normalized = Enum.map(raw_numbers, &normalize_phone/1)
    if Enum.any?(normalized, &is_nil/1), do: [], else: normalized
  end

  defp requested_numbers(_), do: []

  @spec normalize_phone_set(list()) :: MapSet.t()
  defp normalize_phone_set(values) do
    Enum.reduce(values, MapSet.new(), fn value, acc ->
      case normalize_phone(value) do
        nil -> acc
        phone -> MapSet.put(acc, phone)
      end
    end)
  end

  @spec normalize_phone(any()) :: String.t() | nil
  defp normalize_phone(value) when is_binary(value) do
    with {:ok, raw_phone} <- extract_phone_part(String.trim(value)),
         digits when digits != "" <- String.replace(raw_phone, ~r/\D/, "") do
      case Contacts.parse_phone_number(raw_phone) do
        {:ok, normalized} -> normalized
        {:error, _} -> digits
      end
    else
      _ -> nil
    end
  end

  defp normalize_phone(_), do: nil

  @spec extract_phone_part(String.t()) :: {:ok, String.t()} | :error
  defp extract_phone_part(""), do: :error

  defp extract_phone_part(value) do
    case String.split(value, "@", parts: 2) do
      [user] ->
        {:ok, strip_device_suffix(user)}

      [user, domain] ->
        if String.downcase(domain) in @phone_jid_domains do
          {:ok, strip_device_suffix(user)}
        else
          :error
        end

      _ ->
        :error
    end
  end

  @spec strip_device_suffix(String.t()) :: String.t()
  defp strip_device_suffix(user) do
    [phone | _] = String.split(user, ":", parts: 2)
    phone
  end

  @retry_delay 2_000
  @retry_max_delay 8_000
  @retry_max_retries 3

  # Build a Maytapi client whose retry policy the caller chooses explicitly.
  # `:read` (idempotent GETs) retries the library's standard transient failures
  # (5xx/timeout) plus W05. `:write` (non-idempotent POSTs — createGroup,
  # group/add, group/remove, sendMessage) retries only W05, which guarantees the
  # action never started; a 5xx/timeout retry could otherwise duplicate the write.
  @spec client(:read | :write) :: Tesla.Client.t()
  defp client(retry_mode) do
    [{Tesla.Middleware.Retry, base_opts}] =
      Glific.get_tesla_retry_middleware(%{delay: @retry_delay, max_retries: @retry_max_retries})

    standard_retry? = Keyword.fetch!(base_opts, :should_retry)

    opts =
      base_opts
      |> Keyword.merge(max_delay: @retry_max_delay, jitter_factor: 0.2)
      |> Keyword.put(:should_retry, should_retry(retry_mode, standard_retry?))

    Tesla.client([
      {Tesla.Middleware.BaseUrl, @maytapi_url},
      Tesla.Middleware.KeepRequest,
      Tesla.Middleware.PathParams,
      {Tesla.Middleware.Retry, opts},
      {Tesla.Middleware.Telemetry, metadata: %{provider: "maytapi", sampling_scale: 10}}
    ])
  end

  @spec should_retry(:read | :write, function()) :: function()
  defp should_retry(:read, standard_retry?) do
    fn result, env, opts ->
      standard_retry?.(result, env, opts) or maytapi_lib_not_loaded?(result)
    end
  end

  defp should_retry(:write, _standard_retry?) do
    fn result, _env, _opts -> maytapi_lib_not_loaded?(result) end
  end

  @spec maytapi_lib_not_loaded?(Tesla.Env.result()) :: boolean()
  defp maytapi_lib_not_loaded?({:ok, %{body: body}}), do: instance_not_ready?(body)
  defp maytapi_lib_not_loaded?(_result), do: false

  @spec instance_not_ready?(any()) :: boolean()
  defp instance_not_ready?(body) when is_binary(body),
    do: match?({:ok, %{"code" => @instance_not_ready_code}}, Jason.decode(body))

  defp instance_not_ready?(_body), do: false

  @spec log_on_failure(Tesla.Env.result(), String.t(), keyword()) :: Tesla.Env.result()
  defp log_on_failure({:ok, %Tesla.Env{status: status}} = result, _path, _path_params)
       when status in 200..299,
       do: result

  defp log_on_failure({:ok, env} = result, path, path_params) do
    Glific.log_error(
      "Maytapi request failed (#{path} #{SafeLog.safe_inspect(path_params)}): #{SafeLog.safe_inspect(env)}"
    )

    result
  end

  defp log_on_failure({:error, reason} = result, path, path_params) do
    Glific.log_error(
      "Maytapi request failed (#{path} #{SafeLog.safe_inspect(path_params)}): #{SafeLog.safe_inspect(reason)}"
    )

    result
  end
end
