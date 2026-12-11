defmodule GlificWeb.RateLimitPlugTest do
  use GlificWeb.ConnCase, async: false

  @limit 5

  setup do
    previous = Application.get_env(:glific, :rate_limit_api_unrouted)
    Application.put_env(:glific, :rate_limit_api_unrouted, scale_ms: 60_000, count: @limit)
    on_exit(fn -> Application.put_env(:glific, :rate_limit_api_unrouted, previous) end)
    :ok
  end

  # ExRated buckets are global and outlive a test, so each test needs an address of its own.
  defp unrouted_request(conn, client_ip, path) do
    conn
    |> Plug.Conn.put_req_header("x-forwarded-for", client_ip)
    |> get(path)
  end

  test "lets a caller through until it passes the limit, then answers 429", %{conn: conn} do
    statuses =
      Enum.map(1..(@limit + 3), fn _ ->
        unrouted_request(build_conn(), "198.51.100.10", "/aws.env").status
      end)

    assert Enum.take(statuses, @limit) == List.duplicate(404, @limit)
    assert Enum.drop(statuses, @limit) == [429, 429, 429]
    assert conn
  end

  test "counts one bucket per address rather than per path" do
    Enum.each(1..@limit, fn n ->
      assert unrouted_request(build_conn(), "198.51.100.11", "/unrouted-#{n}.env").status == 404
    end)

    assert unrouted_request(build_conn(), "198.51.100.11", "/a-different-path.env").status == 429
  end

  test "keeps a separate bucket per address" do
    Enum.each(1..(@limit + 1), fn _ ->
      unrouted_request(build_conn(), "198.51.100.12", "/aws.env")
    end)

    assert unrouted_request(build_conn(), "198.51.100.12", "/aws.env").status == 429
    assert unrouted_request(build_conn(), "198.51.100.13", "/aws.env").status == 404
  end

  test "never limits a HEAD request to a route the router only declares for GET", %{
    organization_id: organization_id
  } do
    statuses =
      Enum.map(1..(@limit * 3), fn _ ->
        build_conn()
        |> Plug.Conn.assign(:organization_id, organization_id)
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.15")
        |> head("/")
        |> Map.fetch!(:status)
      end)

    refute 429 in statuses
  end

  test "never limits a preflight for a method the router does declare on that path" do
    statuses =
      Enum.map(1..(@limit * 3), fn _ ->
        build_conn()
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.16")
        |> Plug.Conn.put_req_header("origin", "https://example.test")
        |> Plug.Conn.put_req_header("access-control-request-method", "GET")
        |> options("/flow-editor/globals")
        |> Map.fetch!(:status)
      end)

    refute 429 in statuses
  end

  test "limits a preflight flood aimed at a path that matches no route" do
    statuses =
      Enum.map(1..(@limit + 3), fn _ ->
        build_conn()
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.17")
        |> Plug.Conn.put_req_header("origin", "https://example.test")
        |> Plug.Conn.put_req_header("access-control-request-method", "GET")
        |> options("/aws.env")
        |> Map.fetch!(:status)
      end)

    assert 429 in statuses
  end

  test "limits an OPTIONS flood that carries no preflight header at all" do
    statuses =
      Enum.map(1..(@limit + 3), fn _ ->
        build_conn()
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.18")
        |> options("/aws.env")
        |> Map.fetch!(:status)
      end)

    assert 429 in statuses
  end

  test "limits HEAD to a path that matches no route, like any other method" do
    statuses =
      Enum.map(1..(@limit + 3), fn _ ->
        build_conn()
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.19")
        |> head("/aws.env")
        |> Map.fetch!(:status)
      end)

    assert 429 in statuses
  end

  # A route with a glob segment lets the caller choose the path, so keying the bucket on the path
  # made the number of live ExRated buckets unbounded from unauthenticated traffic.
  test "keeps one bucket per address however many distinct paths an unauthenticated caller tries",
       %{organization_id: organization_id} do
    buckets_before = :ets.info(:ex_rated_buckets, :size)

    Enum.each(1..20, fn n ->
      build_conn()
      |> Plug.Conn.assign(:organization_id, organization_id)
      |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.20")
      |> get("/flow-editor/revisions/#{n}")
    end)

    assert :ets.info(:ex_rated_buckets, :size) - buckets_before == 1
  end

  # A private address means RemoteIp found no caller in the forwarded header and fell back to the
  # socket peer, so the request came from inside the platform. Those all look alike, and one of
  # them is the health check.
  test "never limits a caller inside the platform's own network" do
    statuses =
      Enum.map(1..(@limit * 3), fn _ ->
        unrouted_request(build_conn(), "10.56.29.14", "/aws.env").status
      end)

    refute 429 in statuses
  end

  test "still limits a public caller when internal traffic is flowing" do
    Enum.each(1..(@limit * 3), fn _ ->
      unrouted_request(build_conn(), "10.56.29.14", "/aws.env")
    end)

    statuses =
      Enum.map(1..(@limit + 2), fn _ ->
        unrouted_request(build_conn(), "198.51.100.21", "/aws.env").status
      end)

    assert 429 in statuses
  end

  # Inbound WhatsApp arrives here, in bursts far above the unrouted budget. The route is a forward,
  # so the router matches it and the unrouted limiter never counts it — but the consequence of
  # getting that wrong is dropped messages, so it is pinned.
  test "never limits the BSP webhooks, whatever the volume", %{organization_id: organization_id} do
    statuses =
      Enum.map(1..(@limit * 4), fn _ ->
        build_conn()
        |> Plug.Conn.assign(:organization_id, organization_id)
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.30")
        |> post("/gupshup", %{})
        |> Map.fetch!(:status)
      end)

    refute 429 in statuses
  end

  test "never limits a path the router matches", %{organization_id: organization_id} do
    statuses =
      Enum.map(1..(@limit * 3), fn _ ->
        build_conn()
        |> Plug.Conn.assign(:organization_id, organization_id)
        |> unrouted_request("198.51.100.14", "/")
        |> Map.fetch!(:status)
      end)

    assert Enum.uniq(statuses) == [200]
  end

  describe "password sign-in" do
    setup do
      put_limit(:rate_limit_api_unauthenticated, 3)
      put_limit(:rate_limit_api_login_phone, 1_000)
    end

    test "limits API sign-in attempts per address", %{organization_id: organization_id} do
      statuses =
        Enum.map(1..5, fn n ->
          api_login(organization_id, "198.51.100.40", "91900000#{n}").status
        end)

      assert Enum.take(statuses, 3) |> Enum.all?(&(&1 != 429))
      assert Enum.drop(statuses, 3) == [429, 429]
      assert api_login(organization_id, "198.51.100.41", "919000009").status != 429
    end

    test "limits attempts on one phone however many addresses they come from", %{
      organization_id: organization_id
    } do
      put_limit(:rate_limit_api_unauthenticated, 1_000)
      put_limit(:rate_limit_api_login_phone, 3)

      statuses =
        Enum.map(1..5, fn n ->
          api_login(organization_id, "198.51.100.#{50 + n}", "+91 98765 43210").status
        end)

      assert Enum.drop(statuses, 3) == [429, 429]
      assert api_login(organization_id, "198.51.100.59", "919876500000").status != 429
    end

    test "counts a correct password like any other attempt", %{organization_id: organization_id} do
      user = Glific.Fixtures.user_fixture(%{organization_id: organization_id})

      Enum.each(1..3, fn _ -> api_login(organization_id, "198.51.100.42", user.phone) end)

      conn =
        build_conn()
        |> Plug.Conn.assign(:organization_id, organization_id)
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.42")
        |> post("/api/v1/session", %{
          "user" => %{"phone" => user.phone, "password" => "Secret1234!"}
        })

      assert conn.status == 429
    end

    test "limits the browser sign-in form per address", %{organization_id: organization_id} do
      post_statuses =
        Enum.map(1..5, fn _ ->
          build_conn()
          |> Plug.Conn.assign(:organization_id, organization_id)
          |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.43")
          |> post("/users/log_in", %{"user" => %{"phone" => "919111111111", "password" => "x"}})
          |> Map.fetch!(:status)
        end)

      assert Enum.drop(post_statuses, 3) == [429, 429]
    end

    test "never charges the page that shows the sign-in form to the phone budget", %{
      organization_id: organization_id
    } do
      put_limit(:rate_limit_api_unauthenticated, 1_000)
      put_limit(:rate_limit_api_login_phone, 1)

      get_statuses =
        Enum.map(1..5, fn _ ->
          build_conn()
          |> Plug.Conn.assign(:organization_id, organization_id)
          |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.43")
          |> get("/users/log_in")
          |> Map.fetch!(:status)
        end)

      refute 429 in get_statuses
    end

    test "shares the address budget across the whole public block", %{
      organization_id: organization_id
    } do
      statuses =
        Enum.map(1..5, fn _ ->
          build_conn()
          |> Plug.Conn.assign(:organization_id, organization_id)
          |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.48")
          |> post("/api/v1/session/renew")
          |> Map.fetch!(:status)
        end)

      assert Enum.drop(statuses, 3) == [429, 429]
      assert api_login(organization_id, "198.51.100.48", "919000008").status == 429
    end

    test "never charges token renewal to the phone budget", %{organization_id: organization_id} do
      put_limit(:rate_limit_api_unauthenticated, 1_000)
      put_limit(:rate_limit_api_login_phone, 1)

      statuses =
        Enum.map(1..6, fn _ ->
          build_conn()
          |> Plug.Conn.assign(:organization_id, organization_id)
          |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.44")
          |> post("/api/v1/session/renew")
          |> Map.fetch!(:status)
        end)

      refute 429 in statuses
    end
  end

  describe "basic-auth pages" do
    setup do
      put_limit(:rate_limit_basic_auth_ip, 3)
    end

    test "limits guesses at the shared password per address", %{organization_id: organization_id} do
      statuses =
        Enum.map(1..5, fn _ ->
          basic_auth_request(organization_id, "198.51.100.45", "/dashboard").status
        end)

      assert Enum.take(statuses, 3) == [401, 401, 401]
      assert Enum.drop(statuses, 3) == [429, 429]
      assert basic_auth_request(organization_id, "198.51.100.46", "/dashboard").status == 401
    end

    test "never limits the feature-flags page", %{organization_id: organization_id} do
      statuses =
        Enum.map(1..5, fn _ ->
          basic_auth_request(organization_id, "198.51.100.47", "/feature-flags").status
        end)

      assert statuses == [401, 401, 401, 401, 401]
    end
  end

  defp put_limit(name, count) do
    previous = Application.get_env(:glific, name)
    Application.put_env(:glific, name, scale_ms: 60_000, count: count)
    on_exit(fn -> Application.put_env(:glific, name, previous) end)
    :ok
  end

  defp api_login(organization_id, client_ip, phone) do
    build_conn()
    |> Plug.Conn.assign(:organization_id, organization_id)
    |> Plug.Conn.put_req_header("x-forwarded-for", client_ip)
    |> post("/api/v1/session", %{"user" => %{"phone" => phone, "password" => "wrong-password"}})
  end

  defp basic_auth_request(organization_id, client_ip, path) do
    build_conn()
    |> Plug.Conn.assign(:organization_id, organization_id)
    |> Plug.Conn.put_req_header("x-forwarded-for", client_ip)
    |> Plug.Conn.put_req_header(
      "authorization",
      Plug.BasicAuth.encode_basic_auth("not-the-user", "not-the-password")
    )
    |> get(path)
  end
end
