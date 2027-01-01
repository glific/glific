defmodule GlificWeb.API.V1.TrialAccountControllerTest do
  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  import Ecto.Query

  alias Glific.{
    AccessControl.Role,
    AccessControl.UserRole,
    Contacts.Contact,
    Mails.MailLog,
    OTP,
    Partners.Organization,
    Repo,
    Seeds.SeedsDev,
    TrialUsers,
    Users.User
  }

  alias GlificWeb.API.V1.TrialAccountController

  load_gql(:credential, GlificWeb.Schema, "assets/gql/credentials/by_shortcode.gql")
  load_gql(:flows, GlificWeb.Schema, "assets/gql/flows/list.gql")
  load_gql(:verify_trial_user, GlificWeb.Schema, "assets/gql/users/verify_trial_user.gql")

  @valid_phone "9876543210"
  @password "Secret12345!"

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_contacts()

    :ok
  end

  describe "trial/2" do
    setup do
      trial_org_1 = insert_trial_organization("trial1")
      trial_org_2 = insert_trial_organization("trial2")

      allocated_org =
        insert_trial_organization("allocated", %{
          trial_expiration_date: DateTime.utc_now() |> DateTime.add(10, :day)
        })

      trial_user = insert_trial_user(@valid_phone)

      valid_otp = OTP.generate_code(:trial, 1, @valid_phone)

      %{
        trial_org_1: trial_org_1,
        trial_org_2: trial_org_2,
        allocated_org: allocated_org,
        trial_user: trial_user,
        valid_otp: valid_otp
      }
    end

    test "successfully allocates a trial account with valid token", %{
      conn: conn,
      trial_org_1: trial_org_1,
      valid_otp: valid_otp
    } do
      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)
      response = json_response(conn, 200)

      assert response["success"] == true
      assert response["data"]["login_url"] == "https://#{trial_org_1.shortcode}.glific.com/login"

      updated_org = Repo.get!(Organization, trial_org_1.id, skip_organization_id: true)
      assert updated_org.trial_expiration_date != nil

      contact =
        Repo.get_by(Contact, [phone: @valid_phone, organization_id: trial_org_1.id],
          skip_organization_id: true
        )

      assert contact != nil
      assert contact.name == "Test User"

      user =
        Repo.get_by(User, [phone: @valid_phone, organization_id: trial_org_1.id],
          skip_organization_id: true
        )

      assert user != nil
      assert user.name == "Test User"
      assert user.contact_id == contact.id
      assert user.roles == [:none]
      assert access_role_labels(user) == ["No access"]
      assert response["data"]["message"] =~ "waiting for verification"
    end

    test "sends emails to trial user and biz dev on successfully assigning trial account", %{
      conn: conn,
      trial_org_1: trial_org_1,
      valid_otp: valid_otp
    } do
      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)
      response = json_response(conn, 200)

      assert response["success"] == true
      assert response["data"]["login_url"] == "https://#{trial_org_1.shortcode}.glific.com/login"

      assert [_ | _] =
               MailLog.list_mail_logs(
                 %{organization_id: trial_org_1.id, category: "trial_user_pending_verification"},
                 skip_organization_id: true
               )

      refute %{organization_id: trial_org_1.id}
             |> MailLog.list_mail_logs(skip_organization_id: true)
             |> Enum.any?(&(&1.category == "trial_user_welcome"))

      assert [_ | _] =
               MailLog.list_mail_logs(
                 %{organization_id: trial_org_1.id, category: "new_trial_account_allocated"},
                 skip_organization_id: true
               )
    end

    test "allocates one account per applicant even with a valid code from each of two organizations",
         %{conn: conn, trial_org_2: trial_org_2, valid_otp: valid_otp} do
      other_org_id = 2

      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => @password
      }

      other_params = %{params | "otp" => OTP.generate_code(:trial, other_org_id, @valid_phone)}

      assert conn |> TrialAccountController.trial(params) |> json_response(200)

      assert conn
             |> assign(:organization_id, other_org_id)
             |> TrialAccountController.trial(other_params)
             |> json_response(500)

      assert Repo.get!(Organization, trial_org_2.id, skip_organization_id: true).trial_expiration_date ==
               nil

      refute Repo.get_by(User, [phone: @valid_phone, organization_id: trial_org_2.id],
               skip_organization_id: true
             )
    end

    test "a repeat claim is not reported as a lack of trial accounts",
         %{conn: conn, trial_org_2: trial_org_2, valid_otp: valid_otp} do
      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => @password
      }

      other_params = %{params | "otp" => OTP.generate_code(:trial, 2, @valid_phone)}

      assert conn |> TrialAccountController.trial(params) |> json_response(200)

      Organization
      |> Repo.get!(trial_org_2.id, skip_organization_id: true)
      |> Ecto.Changeset.change(%{
        trial_expiration_date: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.update!(skip_organization_id: true)

      assert conn
             |> assign(:organization_id, 2)
             |> TrialAccountController.trial(other_params)
             |> json_response(500)
    end

    test "returns error with invalid OTP", %{conn: conn} do
      params = %{
        "phone" => @valid_phone,
        "otp" => "wrong_otp",
        "username" => "Test User",
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)

      assert json_response(conn, 400) == %{
               "success" => false,
               "error" => "Invalid OTP"
             }
    end

    test "rejects an OTP minted by the authentication flow", %{conn: conn} do
      params = %{
        "phone" => @valid_phone,
        "otp" => OTP.generate_code(:auth, 1, @valid_phone),
        "username" => "Test User",
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)

      assert json_response(conn, 400) == %{
               "success" => false,
               "error" => "Invalid OTP"
             }
    end

    test "returns error when no trial accounts are available", %{
      conn: conn,
      trial_org_1: trial_org_1,
      trial_org_2: trial_org_2,
      valid_otp: valid_otp
    } do
      expiration_date = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(14, :day)

      Enum.each([trial_org_1, trial_org_2], fn org ->
        Organization
        |> Repo.get!(org.id, skip_organization_id: true)
        |> Ecto.Changeset.change(%{
          trial_expiration_date: expiration_date
        })
        |> Repo.update!(skip_organization_id: true)
      end)

      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)

      assert json_response(conn, 200) == %{
               "success" => false,
               "error" =>
                 "Thank you for your interest in exploring Glific.

          Apologies, at the moment, all our trial accounts are currently in use. Our Sales team will reach out to you shortly to discuss alternative options."
             }
    end

    test "returns error when contact creation fails", %{conn: conn, valid_otp: valid_otp} do
      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => nil,
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)

      response = json_response(conn, 500)

      assert response == %{
               "success" => false,
               "error" => "Something went wrong"
             }
    end

    test "rolls back organization allocation when contact creation fails", %{
      conn: conn,
      trial_org_1: trial_org_1,
      valid_otp: valid_otp
    } do
      org_before = Repo.get!(Organization, trial_org_1.id, skip_organization_id: true)
      assert org_before.trial_expiration_date == nil

      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => nil,
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)

      response = json_response(conn, 500)

      assert response == %{
               "success" => false,
               "error" => "Something went wrong"
             }

      org_after = Repo.get!(Organization, trial_org_1.id, skip_organization_id: true)

      assert org_after.trial_expiration_date == nil,
             "Organization should not be allocated when transaction fails"

      # Verify no contact was created
      contact =
        Repo.get_by(Contact, [phone: @valid_phone, organization_id: trial_org_1.id],
          skip_organization_id: true
        )

      assert contact == nil, "Contact should not exist when transaction fails"

      # Verify no user was created
      user =
        Repo.get_by(User, [phone: @valid_phone, organization_id: trial_org_1.id],
          skip_organization_id: true
        )

      assert user == nil, "User should not exist when transaction fails"
    end

    test "rejects a password that fails the policy without spending the OTP", %{
      conn: conn,
      trial_org_1: trial_org_1,
      valid_otp: valid_otp
    } do
      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => "weak"
      }

      response = conn |> TrialAccountController.trial(params) |> json_response(400)

      assert response["success"] == false
      assert response["error"] =~ ~r/^Password /
      assert response["error"] =~ "should be at least 12 character(s)"

      org = Repo.get!(Organization, trial_org_1.id, skip_organization_id: true)
      assert org.trial_expiration_date == nil

      response =
        conn
        |> TrialAccountController.trial(Map.put(params, "password", @password))
        |> json_response(200)

      assert response["success"] == true
    end

    test "rolls back organization allocation when user creation fails", %{
      conn: conn,
      trial_org_1: trial_org_1,
      valid_otp: valid_otp
    } do
      org_before = Repo.get!(Organization, trial_org_1.id, skip_organization_id: true)
      assert org_before.trial_expiration_date == nil

      Repo.delete_all(
        from(r in Role, where: r.label == "No access" and r.organization_id == ^trial_org_1.id),
        skip_organization_id: true
      )

      params = %{
        "phone" => @valid_phone,
        "otp" => valid_otp,
        "username" => "Test User",
        "password" => @password
      }

      conn = TrialAccountController.trial(conn, params)

      response = json_response(conn, 500)

      assert response == %{
               "success" => false,
               "error" => "Something went wrong"
             }

      org_after = Repo.get!(Organization, trial_org_1.id, skip_organization_id: true)

      assert org_after.trial_expiration_date == nil,
             "Organization should not be allocated when transaction fails"

      contact =
        Repo.get_by(Contact, [phone: @valid_phone, organization_id: trial_org_1.id],
          skip_organization_id: true
        )

      assert contact == nil, "Contact should not exist when transaction rolls back"

      user =
        Repo.get_by(User, [phone: @valid_phone, organization_id: trial_org_1.id],
          skip_organization_id: true
        )

      assert user == nil, "User should not exist when transaction fails"
    end
  end

  describe "verification" do
    setup %{conn: conn} do
      trial_org = insert_trial_organization("trial1")
      insert_trial_organization("trial2")
      insert_trial_user(@valid_phone)

      params = %{
        "phone" => @valid_phone,
        "otp" => OTP.generate_code(:trial, 1, @valid_phone),
        "username" => "Test User",
        "password" => @password
      }

      assert %{"success" => true} =
               conn |> TrialAccountController.trial(params) |> json_response(200)

      user =
        Repo.get_by!(User, [phone: @valid_phone, organization_id: trial_org.id],
          skip_organization_id: true
        )

      %{trial_org: trial_org, trial_user: user}
    end

    test "an unverified trial user is refused credentials and flows", %{trial_user: user} do
      {:ok, query_data} =
        auth_query_gql_by(:credential, user, variables: %{"shortcode" => "gupshup"})

      assert [%{message: "Unauthorized"}] = query_data.errors
      assert get_in(query_data, [:data, "credential"]) == nil

      {:ok, query_data} = auth_query_gql_by(:flows, user, variables: %{})
      assert [%{message: "Unauthorized"}] = query_data.errors
      assert get_in(query_data, [:data, "flows"]) == nil
    end

    test "an unverified trial user cannot subscribe to the organization's events",
         %{trial_user: user} do
      args = %{organization_id: Integer.to_string(user.organization_id)}

      assert {:error, "Unauthorized"} =
               GlificWeb.Schema.config_fun(args, %{context: %{current_user: user}})

      user = %{user | roles: [:staff]}

      assert {:ok, [topic: _]} =
               GlificWeb.Schema.config_fun(args, %{context: %{current_user: user}})
    end

    test "a Glific admin verifies the trial user as a manager and the user is welcomed",
         %{glific_admin: glific_admin, trial_org: trial_org, trial_user: user} do
      {:ok, query_data} =
        auth_query_gql_by(:verify_trial_user, glific_admin,
          variables: %{"organizationId" => trial_org.id}
        )

      assert get_in(query_data, [:data, "verifyTrialUser", "user", "roles"]) == ["Manager"]

      user = Repo.get!(User, user.id, skip_organization_id: true)
      assert user.roles == [:manager]
      assert access_role_labels(user) == ["Manager"]
      assert Repo.get_organization_id() == 1

      assert [_ | _] =
               MailLog.list_mail_logs(
                 %{organization_id: trial_org.id, category: "trial_user_welcome"},
                 skip_organization_id: true
               )

      {:ok, query_data} =
        auth_query_gql_by(:verify_trial_user, glific_admin,
          variables: %{"organizationId" => trial_org.id}
        )

      assert [%{message: "No trial user is waiting for verification in this organization"}] =
               query_data.errors
    end

    test "only a Glific admin can verify a trial user",
         %{manager: manager, trial_org: trial_org, trial_user: user} do
      admin = Glific.Fixtures.user_fixture(%{roles: ["admin"]})

      for caller <- [manager, admin, user] do
        {:ok, query_data} =
          auth_query_gql_by(:verify_trial_user, caller,
            variables: %{"organizationId" => trial_org.id}
          )

        assert [%{message: "Unauthorized"}] = query_data.errors
      end

      assert Repo.get!(User, user.id, skip_organization_id: true).roles == [:none]
    end

    test "verification is refused for an organization that is not a trial",
         %{glific_admin: glific_admin} do
      {:ok, query_data} =
        auth_query_gql_by(:verify_trial_user, glific_admin, variables: %{"organizationId" => 1})

      assert get_in(query_data, [:data, "verifyTrialUser", "errors", Access.at(0), "message"]) ==
               "Resource not found"
    end
  end

  @spec access_role_labels(User.t()) :: [String.t()]
  defp access_role_labels(user) do
    from(ur in UserRole,
      join: r in Role,
      on: r.id == ur.role_id,
      where: ur.user_id == ^user.id,
      select: r.label
    )
    |> Repo.all(skip_organization_id: true)
  end

  @spec insert_trial_user(String.t()) :: TrialUsers.t()
  defp insert_trial_user(phone) do
    %TrialUsers{}
    |> TrialUsers.changeset(%{
      phone: phone,
      username: "Test User",
      email: "test_#{phone}@example.com",
      organization_name: "Test Organization",
      otp_entered: false
    })
    |> Repo.insert!()
  end

  @spec insert_trial_organization(String.t(), map()) :: Organization.t()
  defp insert_trial_organization(shortcode, attrs \\ %{}) do
    default_attrs = %{
      name: "Trial Org #{shortcode}",
      shortcode: shortcode,
      email: "trial_#{shortcode}@example.com",
      is_trial_org: true,
      trial_expiration_date: nil,
      bsp_id: 1,
      status: :inactive,
      timezone: "Asia/Kolkata",
      default_language_id: 1,
      active_language_ids: [1]
    }

    attrs = Map.merge(default_attrs, attrs)

    org =
      %Organization{}
      |> Organization.changeset(attrs)
      |> Repo.insert!()

    SeedsDev.seed_roles(org)

    org
  end
end
