defmodule GlificWeb.Schema.UserTest do
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  alias GlificWeb.API.V1.RegistrationController

  alias Glific.{
    Fixtures,
    OTP,
    Repo,
    Seeds.SeedsDev,
    Users,
    Users.User
  }

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_contacts()
    SeedsDev.seed_users()
    :ok
  end

  load_gql(:list_roles, GlificWeb.Schema, "assets/gql/users/list_roles.gql")
  load_gql(:count, GlificWeb.Schema, "assets/gql/users/count.gql")
  load_gql(:list, GlificWeb.Schema, "assets/gql/users/list.gql")
  load_gql(:by_id, GlificWeb.Schema, "assets/gql/users/by_id.gql")
  load_gql(:current, GlificWeb.Schema, "assets/gql/users/current.gql")
  load_gql(:update_current, GlificWeb.Schema, "assets/gql/users/update_current.gql")
  load_gql(:update, GlificWeb.Schema, "assets/gql/users/update.gql")
  load_gql(:delete, GlificWeb.Schema, "assets/gql/users/delete.gql")

  test "roles returns list of roles", %{manager: user} do
    result = auth_query_gql_by(:list_roles, user)
    assert {:ok, query_data} = result
    roles = get_in(query_data, [:data, "access_roles"])
    assert length(roles) >= 4
  end

  test "users returns list of users", %{manager: user} do
    result = auth_query_gql_by(:list, user)
    assert {:ok, query_data} = result

    users = get_in(query_data, [:data, "users"])
    assert [_ | _] = users

    res = users |> get_in([Access.all(), "name"]) |> Enum.find(fn name -> name == "NGO Staff" end)

    assert res == "NGO Staff"

    [user | _] = users
    assert user["groups"] == []
  end

  test "users returns list of users in asc order", %{manager: user} do
    result = auth_query_gql_by(:list, user, variables: %{"opts" => %{"order" => "ASC"}})
    assert {:ok, query_data} = result

    users = get_in(query_data, [:data, "users"])
    assert [_ | _] = users

    [user | _] = users

    assert get_in(user, ["name"]) == "NGO Admin"
  end

  test "users obeys limit and offset", %{manager: user} do
    result =
      auth_query_gql_by(:list, user, variables: %{"opts" => %{"limit" => 1, "offset" => 0}})

    assert {:ok, query_data} = result
    assert length(get_in(query_data, [:data, "users"])) == 1

    {:ok, query_data} = auth_query_gql_by(:list, user)
    users_count = get_in(query_data, [:data, "users"]) |> length

    result = auth_query_gql_by(:list, user, variables: %{"opts" => %{"offset" => 1}})
    assert {:ok, query_data} = result

    users = get_in(query_data, [:data, "users"])
    assert length(users) == users_count - 1
  end

  test "count returns the number of users", %{manager: user} do
    {:ok, query_data} = auth_query_gql_by(:count, user)
    organization_id = Fixtures.get_org_id()

    assert get_in(query_data, [:data, "countUsers"]) ==
             Users.count_users(%{filter: %{organization_id: organization_id}})

    {:ok, query_data} =
      auth_query_gql_by(:count, user,
        variables: %{"filter" => %{"name" => "This user should never ever exist"}}
      )

    assert get_in(query_data, [:data, "countUsers"]) == 0

    {:ok, query_data} =
      auth_query_gql_by(:count, user, variables: %{"filter" => %{"name" => "NGO Staff"}})

    assert get_in(query_data, [:data, "countUsers"]) == 1
  end

  test "user by id returns one user or nil", %{manager: user_auth} do
    name = "NGO Staff"
    {:ok, user} = Repo.fetch_by(User, %{name: name, organization_id: user_auth.organization_id})

    result = auth_query_gql_by(:by_id, user_auth, variables: %{"id" => user.id})
    assert {:ok, query_data} = result

    user = get_in(query_data, [:data, "user", "user"])
    assert user["name"] == name
    # isRestricted field should not be accessible by staff role
    assert user["isRestricted"] == false

    result = auth_query_gql_by(:by_id, user_auth, variables: %{"id" => 123_456})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "user", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "current user returns current user", %{manager: user_auth} do
    result = auth_query_gql_by(:current, user_auth)
    assert {:ok, query_data} = result

    user = get_in(query_data, [:data, "currentUser", "user", "name"])
    assert user == user_auth.name
  end

  test "update current user with correct data", %{manager: user_auth} do
    name = "User Test Name New"

    result =
      auth_query_gql_by(:update_current, user_auth, variables: %{"input" => %{"name" => name}})

    assert {:ok, query_data} = result

    user_result = get_in(query_data, [:data, "updateCurrentUser", "user"])

    assert user_result["name"] == name
  end

  test "update current user password for different scenarios", %{manager: user} do
    user = user |> Repo.preload(:contact)
    Fixtures.otp_hsm_fixture()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)

    {:ok, otp} =
      RegistrationController.create_and_send_verification_code(user.contact, user.organization_id)

    name = "User Test Name New"

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{"name" => name, "otp" => otp, "password" => "Updated@Pass2468"}
        }
      )

    assert {:ok, query_data} = result

    user_result = get_in(query_data, [:data, "updateCurrentUser", "user"])
    assert user_result["name"] == name

    # send a template message, by closing the contact's session window
    contact = Map.put(user.contact, :bsp_status, :hsm)

    {:ok, otp} =
      RegistrationController.create_and_send_verification_code(contact, user.organization_id)

    name = "User Test Name New"

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{"name" => name, "otp" => otp, "password" => "Updated@Pass1357"}
        }
      )

    assert {:ok, query_data} = result

    user_result = get_in(query_data, [:data, "updateCurrentUser", "user"])
    assert user_result["name"] == name

    # an otp requested from another organization should give error
    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{
            "name" => name,
            "otp" => OTP.generate_code(:auth, user.organization_id + 1, user.phone),
            "password" => "Updated@Pass2468"
          }
        }
      )

    assert {:ok, query_data} = result

    key = get_in(query_data, [:data, "updateCurrentUser", "errors", Access.at(0), "key"])
    assert key == "OTP"

    # update with incorrect otp should give error
    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{"name" => name, "otp" => "incorrect_otp", "password" => "Updated@Pass2468"}
        }
      )

    assert {:ok, query_data} = result

    key = get_in(query_data, [:data, "updateCurrentUser", "errors", Access.at(0), "key"])
    assert key == "OTP"
  end

  test "delete a user", %{manager: user_auth} do
    user = Fixtures.user_fixture()

    result = auth_query_gql_by(:delete, user_auth, variables: %{"id" => user.id})
    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "deleteUser", "errors"]) == nil

    result = auth_query_gql_by(:delete, user_auth, variables: %{"id" => 123_456_789})
    assert {:ok, query_data} = result

    message = get_in(query_data, [:data, "deleteUser", "errors", Access.at(0), "message"])
    assert message == "Resource not found"
  end

  test "a manager cannot delete a user of a higher role", %{manager: user_auth} do
    {:ok, admin} =
      Repo.fetch_by(User, %{name: "NGO Admin", organization_id: user_auth.organization_id})

    result = auth_query_gql_by(:delete, user_auth, variables: %{"id" => admin.id})
    assert {:ok, query_data} = result

    assert get_in(query_data, [:errors, Access.at(0), :message]) ==
             "Does not have access to the user"

    assert {:ok, _still_there} = Repo.fetch_by(User, %{id: admin.id})
  end

  test "update a user and test possible scenarios and errors", %{manager: user_auth} do
    {:ok, user} =
      Repo.fetch_by(User, %{name: "NGO Staff", organization_id: user_auth.organization_id})

    name = "User Test Name New"
    roles = ["Staff"]

    group = Fixtures.group_fixture()

    result =
      auth_query_gql_by(:update, user_auth,
        variables: %{
          "id" => user.id,
          "input" => %{
            "name" => name,
            "roles" => roles,
            "groupIds" => [group.id],
            "isRestricted" => true
          }
        }
      )

    assert {:ok, query_data} = result

    user_result = get_in(query_data, [:data, "updateUser", "user"])

    assert user_result["name"] == name
    assert user_result["roles"] == roles
    assert user_result["groups"] == [%{"id" => "#{group.id}"}]
    assert user_result["isRestricted"] == true

    # update user groups
    group_2 = Fixtures.group_fixture(%{label: "new group"})

    result =
      auth_query_gql_by(:update, user_auth,
        variables: %{
          "id" => user.id,
          "input" => %{
            "name" => name,
            "roles" => roles,
            "groupIds" => [group_2.id]
          }
        }
      )

    assert {:ok, query_data} = result

    user_result = get_in(query_data, [:data, "updateUser", "user"])

    assert user_result["groups"] == [%{"id" => "#{group_2.id}"}]
  end

  test "update current user rejects a password that fails the password policy", %{
    manager: user
  } do
    user = user |> Repo.preload(:contact)
    Fixtures.otp_hsm_fixture()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)

    {:ok, otp} =
      RegistrationController.create_and_send_verification_code(user.contact, user.organization_id)

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{"name" => user.name, "otp" => otp, "password" => "weakpassword"}
        }
      )

    assert {:ok, query_data} = result

    assert [%{"key" => "password", "message" => message}] =
             get_in(query_data, [:data, "updateCurrentUser", "errors"])

    assert message =~ ~r/^Password: /
    assert message =~ "must contain at least one uppercase letter"
    assert message =~ ", must contain"
    assert message =~ "must contain at least one digit"
    assert Repo.get!(User, user.id).password_hash == user.password_hash

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{"name" => user.name, "otp" => otp, "password" => "Updated@Pass2468"}
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "updateCurrentUser", "errors"]) == nil
    assert Repo.get!(User, user.id).password_hash != user.password_hash
  end

  test "changing the password ends every session of the user", %{conn: conn, manager: user} do
    user = user |> Repo.preload(:contact)
    Fixtures.otp_hsm_fixture()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)

    conn = %{conn | secret_key_base: GlificWeb.Endpoint.config(:secret_key_base)}
    pow_config = [otp_app: :glific]

    {%{private: %{api_renewal_token: renewal_token}}, _api_user} =
      GlificWeb.APIAuthPlug.create(conn, user, pow_config)

    assert GlificWeb.APIAuthPlug.fetch_all_user_sessions(pow_config, user) > 0

    {:ok, otp} =
      RegistrationController.create_and_send_verification_code(user.contact, user.organization_id)

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{
          "input" => %{"name" => user.name, "otp" => otp, "password" => "Updated@Pass2468"}
        }
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "updateCurrentUser", "errors"]) == nil
    assert GlificWeb.APIAuthPlug.fetch_all_user_sessions(pow_config, user) == 0

    renew_conn = Plug.Conn.put_req_header(conn, "authorization", renewal_token)
    assert {_conn, nil} = GlificWeb.APIAuthPlug.renew(renew_conn, pow_config)
  end

  test "updating the name alone keeps the user's sessions", %{conn: conn, manager: user} do
    conn = %{conn | secret_key_base: GlificWeb.Endpoint.config(:secret_key_base)}
    pow_config = [otp_app: :glific]
    GlificWeb.APIAuthPlug.create(conn, user, pow_config)

    result =
      auth_query_gql_by(:update_current, user, variables: %{"input" => %{"name" => "New Name"}})

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "updateCurrentUser", "errors"]) == nil
    assert GlificWeb.APIAuthPlug.fetch_all_user_sessions(pow_config, user) > 0
  end

  test "an empty password with a name change keeps the user's sessions", %{
    conn: conn,
    manager: user
  } do
    conn = %{conn | secret_key_base: GlificWeb.Endpoint.config(:secret_key_base)}
    pow_config = [otp_app: :glific]
    GlificWeb.APIAuthPlug.create(conn, user, pow_config)

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{"input" => %{"name" => "New Name", "password" => ""}}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "updateCurrentUser", "user", "name"]) == "New Name"
    assert Repo.get!(User, user.id).password_hash == user.password_hash
    assert GlificWeb.APIAuthPlug.fetch_all_user_sessions(pow_config, user) > 0
  end

  test "a new password without an OTP is rejected", %{manager: user} do
    for input <- [
          %{"password" => "Updated@Pass2468"},
          %{"password" => "Updated@Pass2468", "otp" => ""}
        ] do
      result = auth_query_gql_by(:update_current, user, variables: %{"input" => input})

      assert {:ok, query_data} = result

      assert [%{"key" => "OTP", "message" => "required"}] =
               get_in(query_data, [:data, "updateCurrentUser", "errors"])
    end

    assert Repo.get!(User, user.id).password_hash == user.password_hash
  end

  test "a name change without a password or OTP succeeds", %{manager: user} do
    result =
      auth_query_gql_by(:update_current, user, variables: %{"input" => %{"name" => "New Name"}})

    assert {:ok, query_data} = result
    assert get_in(query_data, [:data, "updateCurrentUser", "errors"]) == nil
    assert get_in(query_data, [:data, "updateCurrentUser", "user", "name"]) == "New Name"
    assert Repo.get!(User, user.id).password_hash == user.password_hash
  end

  test "a new password is checked against the stored name, not the session's copy", %{
    manager: user
  } do
    user = user |> Repo.preload(:contact)
    Fixtures.otp_hsm_fixture()
    Fixtures.set_universal_token()
    on_exit(&Fixtures.clear_universal_token/0)

    {:ok, _renamed} =
      user |> Ecto.Changeset.change(name: "Zephyrine") |> Repo.update()

    {:ok, otp} =
      RegistrationController.create_and_send_verification_code(user.contact, user.organization_id)

    result =
      auth_query_gql_by(:update_current, user,
        variables: %{"input" => %{"otp" => otp, "password" => "Zephyrine#12345"}}
      )

    assert {:ok, query_data} = result

    assert [%{"key" => "password", "message" => message}] =
             get_in(query_data, [:data, "updateCurrentUser", "errors"])

    assert message =~ "name"
    assert Repo.get!(User, user.id).password_hash == user.password_hash
  end

  test "a manager cannot grant a role above their own", %{manager: user_auth} do
    {:ok, user} =
      Repo.fetch_by(User, %{name: "NGO Staff", organization_id: user_auth.organization_id})

    for requested <- [["glific_admin"], ["Admin"], ["Staff", "Admin"], ["Glific admin"]] do
      result =
        auth_query_gql_by(:update, user_auth,
          variables: %{"id" => user.id, "input" => %{"roles" => requested}}
        )

      assert {:ok, query_data} = result

      assert get_in(query_data, [:errors, Access.at(0), :message]) ==
               "Does not have access to assign this role"
    end

    {:ok, db_user} = Repo.fetch_by(User, %{id: user.id})
    assert db_user.roles == [:staff]
  end

  # a role id that does not resolve used to fall through to an empty label list, which
  # check_access_role maps to the lowest role - so a bogus id silently demoted the target
  test "an unresolvable add_role_id is refused rather than demoting the user", %{
    manager: user_auth
  } do
    {:ok, user} =
      Repo.fetch_by(User, %{name: "NGO Staff", organization_id: user_auth.organization_id})

    for role_ids <- [["999999"], ["999999", "1000000"]] do
      result =
        auth_query_gql_by(:update, user_auth,
          variables: %{"id" => user.id, "input" => %{"addRoleIds" => role_ids}}
        )

      assert {:ok, query_data} = result
      assert get_in(query_data, [:errors, Access.at(0), :message]) == "Resource not found"
    end

    {:ok, db_user} = Repo.fetch_by(User, %{id: user.id})
    assert db_user.roles == [:staff]
    refute db_user.roles == [:none]
  end

  test "a manager cannot escalate their own role", %{manager: user_auth} do
    result =
      auth_query_gql_by(:update, user_auth,
        variables: %{"id" => user_auth.id, "input" => %{"roles" => ["glific_admin"]}}
      )

    assert {:ok, query_data} = result
    assert get_in(query_data, [:errors, Access.at(0), :message]) != nil

    {:ok, db_user} = Repo.fetch_by(User, %{id: user_auth.id})
    refute :glific_admin in db_user.roles
  end

  test "update a user of higher role should give an errors", %{manager: user_auth} do
    {:ok, user} =
      Repo.fetch_by(User, %{name: "NGO Admin", organization_id: user_auth.organization_id})

    name = "User Test Name New"
    roles = ["Admin"]

    group = Fixtures.group_fixture()

    result =
      auth_query_gql_by(:update, user_auth,
        variables: %{
          "id" => user.id,
          "input" => %{
            "name" => name,
            "roles" => roles,
            "groupIds" => [group.id],
            "isRestricted" => true
          }
        }
      )

    assert {:ok, query_data} = result

    error = get_in(query_data, [:errors]) |> hd

    assert error.message == "Does not have access to the user"
  end

  test "assigning role to a first time user of should work", %{manager: user_auth} do
    user = Fixtures.user_fixture(%{name: "New User", roles: ["none"]})
    roles = ["manager"]

    result =
      auth_query_gql_by(:update, user_auth,
        variables: %{
          "id" => user.id,
          "input" => %{
            "roles" => roles
          }
        }
      )

    assert {:ok, query_data} = result
    update_user = get_in(query_data, [:data, "updateUser", "user"])
    assert update_user["roles"] == ["Manager"]

    {:ok, db_user} =
      Repo.fetch_by(User, %{name: user.name, organization_id: user_auth.organization_id})

    assert db_user.roles == [:manager]
  end
end
