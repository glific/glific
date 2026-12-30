defmodule GlificWeb.Plugs.RequireRoleTest do
  use GlificWeb.ConnCase

  alias GlificWeb.Plugs.RequireRole

  test "lets a user at or above the role through", %{conn: conn, manager: manager} do
    conn = conn |> assign(:current_user, manager) |> RequireRole.call(RequireRole.init(:manager))
    refute conn.halted
  end

  test "halts with 403 for a user below the role", %{conn: conn, staff: staff} do
    conn = conn |> assign(:current_user, staff) |> RequireRole.call(RequireRole.init(:manager))

    assert conn.halted
    assert json_response(conn, 403) == %{"error" => %{"code" => 403, "message" => "Unauthorized"}}
  end

  test "halts with 403 when there is no signed-in user", %{conn: conn} do
    conn = RequireRole.call(conn, RequireRole.init(:staff))

    assert conn.halted
    assert conn.status == 403
  end
end
