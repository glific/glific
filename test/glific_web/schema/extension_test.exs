defmodule GlificWeb.Schema.ExtensionTest do
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  alias Glific.Fixtures

  load_gql(:by_id, GlificWeb.Schema, "assets/gql/extension/by_id.gql")
  load_gql(:by_client_id, GlificWeb.Schema, "assets/gql/extension/by_client_id.gql")

  test "get extension and test possible scenarios and errors", %{glific_admin: user} = attrs do
    extension = Fixtures.extension_fixture(%{organization_id: attrs.organization_id})

    result =
      auth_query_gql_by(:by_id, user,
        variables: %{
          "id" => extension.id
        }
      )

    assert {:ok, query_data} = result
    extensions = get_in(query_data, [:data, "extension", "extension"])

    assert extensions["isValid"] == true
    assert extensions["isActive"] == true
    assert extensions["name"] == "Test extension"

    result =
      auth_query_gql_by(:by_id, user,
        variables: %{
          "id" => extension.id + 1
        }
      )

    assert {:ok, query_data} = result
    [error] = get_in(query_data, [:data, "extension", "errors"])
    assert error["message"] == "Resource not found"
  end

  test "get extension by client_id and test possible scenarios and errors",
       %{glific_admin: user} = attrs do
    Fixtures.extension_fixture(%{organization_id: attrs.organization_id})

    result =
      auth_query_gql_by(:by_client_id, user,
        variables: %{
          "clientId" => attrs.organization_id
        }
      )

    assert {:ok, query_data} = result
    extensions = get_in(query_data, [:data, "get_organization_extension", "extension"])

    assert extensions["isValid"] == true
    assert extensions["isActive"] == true
    assert extensions["name"] == "Test extension"
  end

  test "the schema exposes no mutation that writes extensions" do
    mutation_fields =
      GlificWeb.Schema
      |> Absinthe.Schema.lookup_type(:mutation)
      |> Map.fetch!(:fields)
      |> Map.keys()

    for removed_field <- [
          :create_extension,
          :update_extension,
          :update_organization_extension,
          :delete_extension
        ] do
      refute removed_field in mutation_fields
    end
  end

  describe "authorization boundary for extensions raised to glific_admin" do
    test "extension queries reject admin, manager, and staff, but allow glific_admin",
         %{
           user: admin_user,
           manager: manager_user,
           staff: staff_user,
           glific_admin: glific_admin_user
         } = attrs do
      extension = Fixtures.extension_fixture(%{organization_id: attrs.organization_id})

      for rejected_user <- [admin_user, manager_user, staff_user] do
        {:ok, query_data} =
          auth_query_gql_by(:by_id, rejected_user, variables: %{"id" => extension.id})

        [error] = get_in(query_data, [:errors])
        assert error.message == "Unauthorized"

        {:ok, query_data} =
          auth_query_gql_by(:by_client_id, rejected_user,
            variables: %{"clientId" => attrs.organization_id}
          )

        [error] = get_in(query_data, [:errors])
        assert error.message == "Unauthorized"
      end

      {:ok, query_data} =
        auth_query_gql_by(:by_id, glific_admin_user, variables: %{"id" => extension.id})

      assert get_in(query_data, [:data, "extension", "extension", "id"]) ==
               to_string(extension.id)
    end
  end
end
