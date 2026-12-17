defmodule GlificWeb.Plugs.AppsignalAbsinthePlugTest do
  use GlificWeb.ConnCase

  alias GlificWeb.Plugs.AppsignalAbsinthePlug

  defp appsignal_name(method, path) do
    method
    |> Phoenix.ConnTest.build_conn(path)
    |> AppsignalAbsinthePlug.call([])
    |> Map.get(:private)
    |> Map.get(:appsignal_name)
  end

  test "names a GraphQL POST to /api" do
    assert appsignal_name(:post, "/api") == "GraphQL: /api"
  end

  test "names a GraphQL POST to /api/ the same as /api" do
    assert appsignal_name(:post, "/api/") == "GraphQL: /api"
  end

  test "leaves other methods and paths unnamed" do
    assert appsignal_name(:get, "/api") == nil
    assert appsignal_name(:post, "/api/v1/session") == nil
  end
end
