defmodule GlificWeb.RateLimitPlug do
  @moduledoc """
  Enforcing rate limits on our AP's both authenticated and non-authenticated

  Mounted twice, because the two jobs need different places in the stack:

      plug(GlificWeb.RateLimitPlug, :unrouted)   # GlificWeb.Endpoint
      plug(GlificWeb.RateLimitPlug)              # the :api pipeline

  The `:api` pipeline only runs once the router has matched a route, so a request for a path that
  matches nothing never reached this plug at all and was unlimited. The `:unrouted` mode closes
  that, and has to live in the endpoint to do so.

  It cannot simply be the same mode mounted earlier. `:current_user` is assigned by
  `GlificWeb.APIAuthPlug` inside the `:api` pipeline, so at endpoint level every request — a
  signed-in user's GraphQL call included — would look unauthenticated and share the stricter
  bucket. The default mode also reads `conn.params`, which is unfetched before `Plug.Parsers`. And
  it would newly throttle the BSP webhooks, which are high volume from a handful of addresses.

  So `:unrouted` asks the router whether the path matches anything and only counts the requests
  that match nothing. Its bucket is the source address alone rather than address and path, so
  sweeping many URLs buys a caller nothing. Over the limit answers 429.

  Two more modes guard password checks outside the `:api` budget. `:login` is mounted on the
  password sign-in routes and charges both the address and the organization and phone being tried.
  `:basic_auth` is called from `GlificWeb.Router.auth/2` before the shared basic-auth password is
  compared.

  Each limit's count is an environment variable read at boot — `RATE_LIMIT_API_UNROUTED`,
  `RATE_LIMIT_API_UNAUTHENTICATED`, `RATE_LIMIT_API_AUTHENTICATED_PER_SEC`,
  `RATE_LIMIT_WEB_CHANNEL_API`, `RATE_LIMIT_API_LOGIN_IP`, `RATE_LIMIT_API_LOGIN_PHONE` and
  `RATE_LIMIT_BASIC_AUTH_IP` — while its window is fixed in `config/runtime.exs`.
  """

  alias GlificWeb.{Router, Tenants}
  alias Plug.Conn

  @behaviour Plug

  @doc false
  @spec init(Plug.opts()) :: Plug.opts()
  def init(opts), do: opts

  @doc false
  @spec call(Plug.Conn.t(), Plug.opts()) :: Plug.Conn.t()
  def call(conn, :unrouted) do
    if matched_route?(conn) or internal_caller?(conn),
      do: conn,
      else: rate_limit(conn, :rate_limit_api_unrouted, "Unrouted: #{Tenants.remote_ip(conn)}")
  end

  # The web channel is embedded on public sites, where a school or office puts many unrelated
  # beneficiaries behind one address, so it gets its own and far more generous budget rather than
  # sharing the staff one.
  def call(conn, :web_channel) do
    rate_limit(conn, :rate_limit_web_channel_api, "WebChannel: #{Tenants.remote_ip(conn)}")
  end

  # Every attempt is counted, not only failures: counting failures alone would still let a correct
  # guess through once the budget was spent.
  def call(conn, :login) do
    conn = rate_limit(conn, :rate_limit_api_login_ip, "Login: #{Tenants.remote_ip(conn)}")

    case {conn.halted, login_phone(conn)} do
      {false, phone} when is_binary(phone) and phone != "" ->
        rate_limit(
          conn,
          :rate_limit_api_login_phone,
          "LoginPhone: #{conn.assigns[:organization_id]}:#{phone}"
        )

      _ ->
        conn
    end
  end

  def call(conn, :basic_auth) do
    rate_limit(conn, :rate_limit_basic_auth_ip, "BasicAuth: #{Tenants.remote_ip(conn)}")
  end

  def call(conn, _opts) do
    case conn.assigns[:current_user] do
      nil -> rate_limit_unauthenticated(conn)
      user -> rate_limit(conn, :rate_limit_api_authenticated_per_sec, "User: #{user.id}")
    end
  end

  # RemoteIp skips reserved ranges, so a private address here means it found no caller in the
  # forwarded header and fell back to the socket peer — the request came from inside the platform,
  # typically a health check. Every such caller looks identical, so one bucket would throttle them
  # collectively, and refusing a health check is how an instance gets restarted.
  @internal_blocks ~w[127.0.0.0/8 ::1/128 fc00::/7 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16]
                   |> Enum.flat_map(fn block ->
                     case InetCidr.parse_cidr(block) do
                       {:ok, cidr} -> [cidr]
                       {:error, _reason} -> []
                     end
                   end)

  defp internal_caller?(conn),
    do: Enum.any?(@internal_blocks, &InetCidr.contains?(&1, conn.remote_ip))

  defp rate_limit(conn, limit_name, bucket_name) do
    case Glific.RateLimit.check(limit_name, bucket_name) do
      # Do nothing, pass on to the next plug
      :ok -> conn
      {:error, :rate_limited} -> render_error(conn)
    end
  end

  defp matched_route?(conn) do
    Router
    |> Phoenix.Router.route_info(effective_method(conn), decoded_path(conn), conn.host)
    |> Kernel.!=(:error)
  end

  # Plug.Head rewrites HEAD to GET further down the endpoint, so the router only declares GET.
  defp effective_method(%Conn{method: "HEAD"}), do: "GET"

  # A preflight asks permission for another method, so judge the route by that one. Judging it by
  # OPTIONS would count every preflight to a route the router declares by name as unrouted.
  defp effective_method(%Conn{method: "OPTIONS"} = conn) do
    case Conn.get_req_header(conn, "access-control-request-method") do
      [requested | _] -> String.upcase(requested)
      [] -> "OPTIONS"
    end
  end

  defp effective_method(%Conn{method: method}), do: method

  # route_info/4 does not decode a path it is given as a string, but the router itself does.
  defp decoded_path(conn), do: Enum.map(conn.path_info, &URI.decode/1)

  # Keyed on the address alone. Keying it on address and path let a caller multiply its allowance
  # by varying the path, and on routes with a glob segment the path is caller-controlled, so the
  # number of live ExRated buckets was unbounded from unauthenticated traffic.
  defp rate_limit_unauthenticated(conn) do
    rate_limit(
      conn,
      :rate_limit_api_unauthenticated,
      "Unauthenticated: #{Tenants.remote_ip(conn)}"
    )
  end

  defp login_phone(%Conn{params: %{"user" => %{"phone" => phone}}}) when is_binary(phone),
    do: Glific.string_clean(phone)

  defp login_phone(_conn), do: nil

  defp render_error(conn) do
    conn
    |> Conn.send_resp(429, "Rate limit exceeded")
    # Stop execution of further plugs, return response now
    |> Conn.halt()
  end
end
