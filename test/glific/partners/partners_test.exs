defmodule Glific.PartnersTest do
  alias Faker.{Person, Phone}
  use Oban.Pro.Testing, repo: Glific.Repo
  use Glific.DataCase
  import Mock
  import Swoosh.TestAssertions

  alias Glific.{
    Caches,
    Communications.Mailer,
    Fixtures,
    Mails.MailLog,
    Notifications,
    Notifications.Notification,
    Partners,
    Partners.Credential,
    Partners.Provider,
    Providers.Gupshup.PartnerAPI,
    Providers.Maytapi.WAWorker,
    Repo,
    Seeds.SeedsDev
  }

  describe "provider" do
    alias Glific.Partners.Provider

    @valid_attrs %{
      name: "some name",
      shortcode: "shortcode 1",
      keys: %{},
      secrets: %{}
    }
    @valid_attrs_1 %{
      name: "some name 1",
      shortcode: "shortcode 2",
      keys: %{},
      secrets: %{}
    }
    @valid_attrs_2 %{
      name: "some name 2",
      shortcode: "shortcode 3",
      keys: %{},
      secrets: %{}
    }
    @valid_attrs_3 %{
      name: "some name 3",
      shortcode: "shortcode 4",
      keys: %{},
      secrets: %{}
    }
    @update_attrs %{
      name: "some updated name",
      shortcode: "new shortcode 4",
      keys: %{},
      secrets: %{}
    }
    @invalid_attrs %{
      name: nil,
      keys: %{},
      secrets: %{}
    }

    def provider_fixture(attrs \\ %{}) do
      {:ok, provider} =
        attrs
        |> Enum.into(@valid_attrs)
        |> Partners.create_provider()

      provider
    end

    test "list_providers/0 returns all providers" do
      _provider = provider_fixture()
      assert [_ | _] = Partners.list_providers()
    end

    test "list_providers/1 with multiple provider filteres" do
      _provider1 = provider_fixture(@valid_attrs)
      provider1 = provider_fixture(@valid_attrs_1)

      provider_list = Partners.list_providers(%{filter: %{name: provider1.name}})
      assert provider_list == [provider1]

      provider_list = Partners.list_providers()
      assert length(provider_list) >= 2
    end

    test "count_providers/0 returns count of all providers" do
      provider_fixture()
      assert Partners.count_providers() >= 1

      provider_fixture(@valid_attrs_1)
      assert Partners.count_providers() >= 2

      assert Partners.count_providers(%{filter: %{name: "some name 1"}}) == 1
    end

    test "get_provider!/1 returns the provider with given id" do
      provider = provider_fixture()
      assert Partners.get_provider!(provider.id) == provider
    end

    test "create_provider/1 with valid data creates a provider" do
      assert {:ok, %Provider{} = provider} = Partners.create_provider(@valid_attrs)
      assert provider.name == "some name"
      assert provider.shortcode == "shortcode 1"
    end

    test "create_provider/1 with invalid data returns error changeset" do
      assert {:error, %Ecto.Changeset{}} = Partners.create_provider(@invalid_attrs)
    end

    test "update_provider/2 with valid data updates the provider" do
      provider = provider_fixture()
      assert {:ok, %Provider{} = provider} = Partners.update_provider(provider, @update_attrs)
      assert provider.name == "some updated name"
      assert provider.shortcode == "new shortcode 4"
    end

    test "update_provider/2 with invalid data returns error changeset" do
      provider = provider_fixture()
      assert {:error, %Ecto.Changeset{}} = Partners.update_provider(provider, @invalid_attrs)
      assert provider == Partners.get_provider!(provider.id)
    end

    test "bspbalance/1 for checking bsp balance" do
      org = SeedsDev.seed_organizations()

      Tesla.Mock.mock(fn
        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body:
              "{\"status\":\"success\",\"walletResponse\":{\"currency\":\"USD\",\"currentBalance\":0.787,\"overDraftLimit\":-20.0}}"
          }

        %{method: :post} ->
          %Tesla.Env{
            status: 200,
            body: "{\"status\":\"success\"}"
          }
      end)

      {:ok, data} = Partners.get_bsp_balance(org.id)
      assert %{"balance" => 0.787} == data
    end

    test "set business profile" do
      org = SeedsDev.seed_organizations()
      Fixtures.set_bsp_partner_tokens(org.id)

      Tesla.Mock.mock(fn
        %{method: :put} ->
          %Tesla.Env{
            status: 202,
            body: "{\"status\":\"success\"}"
          }
      end)

      {:ok, result} = PartnerAPI.set_business_profile(org.id, %{city: "mumbai"})
      assert %{"status" => "success"} == result
    end

    test "enable template messaging for an app" do
      org = SeedsDev.seed_organizations()
      Fixtures.set_bsp_partner_tokens(org.id)

      Tesla.Mock.mock(fn
        %{method: :put} ->
          %Tesla.Env{
            status: 202,
            body: "{\"status\":\"success\"}"
          }
      end)

      {:ok, result} = PartnerAPI.enable_template_messaging(org.id)
      assert %{"status" => "success"} == result
    end

    test "recharge_partner/2 should transfer balance from ISV partner to app" do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200,
            body: "{\"message\":\"Amount has been transferred successfully\"}"
          }
      end)

      {:ok, result} = PartnerAPI.recharge_partner("9999999999", 100.000)
      assert %{"message" => "Amount has been transferred successfully"} == result
    end

    test "delete_provider/1 deletes the provider" do
      provider = provider_fixture()
      assert {:ok, %Provider{}} = Partners.delete_provider(provider)
      assert_raise Ecto.NoResultsError, fn -> Partners.get_provider!(provider.id) end
    end

    test "ensure that delete_provider/1 with foreign key constraints give error" do
      organization = Fixtures.organization_fixture()
      provider = Partners.get_provider!(organization.bsp_id)
      # check for no assoc constraint on credentials and organizations
      assert {:error, _} = Partners.delete_provider(provider)
    end

    test "change_provider/1 returns a provider changeset" do
      provider = provider_fixture()
      assert %Ecto.Changeset{} = Partners.change_provider(provider)
    end

    test "list_providers/1 with multiple providers" do
      _c0 = provider_fixture(@valid_attrs)
      _c1 = provider_fixture(@valid_attrs_1)
      _c2 = provider_fixture(@valid_attrs_2)
      _c3 = provider_fixture(@valid_attrs_3)

      assert length(Partners.list_providers()) >= 4
    end

    test "ensure that creating providers with same name give an error" do
      provider_fixture(@valid_attrs)
      assert {:error, %Ecto.Changeset{}} = Partners.create_provider(@valid_attrs)
    end
  end

  describe "get_templates/1" do
    test "fetches every page until a short page" do
      org = SeedsDev.seed_organizations()
      test_pid = self()

      mock_template_pages(fn page_no ->
        send(test_pid, {:template_page, page_no})

        case page_no do
          1 -> template_page_response(1..100)
          2 -> template_page_response(101..200)
          3 -> template_page_response(201..203)
        end
      end)

      assert {:ok, templates} = PartnerAPI.get_templates(org.id)
      assert length(templates) == 203
      assert Enum.map(templates, & &1["id"]) == Enum.map(1..203, &"template-#{&1}")
      assert_received {:template_page, 1}
      assert_received {:template_page, 2}
      assert_received {:template_page, 3}
      refute_received {:template_page, 4}
    end

    test "stops on an empty page when the last page is full" do
      org = SeedsDev.seed_organizations()

      mock_template_pages(fn
        1 -> template_page_response(1..100)
        2 -> template_page_response([])
      end)

      assert {:ok, templates} = PartnerAPI.get_templates(org.id)
      assert length(templates) == 100
    end

    test "drops templates repeated across pages" do
      org = SeedsDev.seed_organizations()

      mock_template_pages(fn
        1 -> template_page_response(1..100)
        2 -> template_page_response([100, 101])
      end)

      assert {:ok, templates} = PartnerAPI.get_templates(org.id)
      assert length(templates) == 101
    end

    test "fails when a page after the first fails" do
      org = SeedsDev.seed_organizations()

      mock_template_pages(fn
        1 -> template_page_response(1..100)
        2 -> %Tesla.Env{status: 500, body: Jason.encode!(%{status: "error"})}
      end)

      assert {:error, message} = PartnerAPI.get_templates(org.id)
      assert message =~ "Fetching templates page 2 failed"
    end

    test "fails when a page has no template list" do
      org = SeedsDev.seed_organizations()

      mock_template_pages(fn 1 -> %Tesla.Env{status: 200, body: Jason.encode!(%{})} end)

      assert {:error, "Invalid templates response for page 1"} =
               PartnerAPI.get_templates(org.id)
    end

    test "retries a rate limited page once" do
      org = SeedsDev.seed_organizations()
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      mock_template_pages(fn 1 ->
        case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
          0 ->
            %Tesla.Env{
              status: 429,
              headers: [{"X-Rate-Limit-Retry-After-Seconds", "0"}],
              body: Jason.encode!(%{status: "error"})
            }

          _ ->
            template_page_response(1..3)
        end
      end)

      assert {:ok, templates} = PartnerAPI.get_templates(org.id)
      assert length(templates) == 3
      assert Agent.get(attempts, & &1) == 2
    end

    test "waits one second before retrying a rate limited page without a retry header" do
      org = SeedsDev.seed_organizations()
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      mock_template_pages(fn 1 ->
        case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
          0 ->
            %Tesla.Env{
              status: 429,
              headers: [{"content-type", "application/json"}],
              body: Jason.encode!(%{status: "error"})
            }

          _ ->
            template_page_response(1..3)
        end
      end)

      {elapsed_microseconds, result} = :timer.tc(fn -> PartnerAPI.get_templates(org.id) end)

      assert {:ok, templates} = result
      assert length(templates) == 3
      assert Agent.get(attempts, & &1) == 2
      assert elapsed_microseconds >= :timer.seconds(1) * 1000
    end

    test "fails when a page is rate limited twice" do
      org = SeedsDev.seed_organizations()

      mock_template_pages(fn 1 ->
        %Tesla.Env{
          status: 429,
          headers: [{"x-rate-limit-retry-after-seconds", "0"}],
          body: Jason.encode!(%{status: "error"})
        }
      end)

      assert {:error, message} = PartnerAPI.get_templates(org.id)
      assert message =~ "Fetching templates page 1 failed"
    end

    test "fails when every page is full up to the page limit" do
      org = SeedsDev.seed_organizations()
      full_page = template_page_response(1..100)

      mock_template_pages(fn _page_no -> full_page end)

      assert {:error, "Template list has more than 100 pages"} = PartnerAPI.get_templates(org.id)
    end
  end

  describe "fetch_gupshup_app_details/1" do
    test "pages through apps until the exact name is found" do
      test_pid = self()

      mock_partner_apps(fn params ->
        send(test_pid, {:partner_apps_params, params})

        case params["page"] do
          "1" -> partner_apps_response(["glific app staging"], 2)
          "2" -> partner_apps_response(["glific app"], 2)
        end
      end)

      assert %{"name" => "glific app", "id" => "glific app-id"} =
               PartnerAPI.fetch_gupshup_app_details(app_name: "glific app")

      assert_received {:partner_apps_params,
                       %{"page" => "1", "pageSize" => "100", "searchTerm" => "glific app"}}

      assert_received {:partner_apps_params, %{"page" => "2"}}
    end

    test "rejects an app name with only partial matches" do
      mock_partner_apps(fn %{"page" => "1"} ->
        partner_apps_response(["glific app staging"], 1)
      end)

      assert "Invalid Gupshup App" == PartnerAPI.fetch_gupshup_app_details(app_name: "glific app")
    end

    test "stops when the response has no page count" do
      mock_partner_apps(fn %{"page" => "1"} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(%{partnerAppsList: [%{"name" => "glific app staging"}]})
        }
      end)

      assert "Invalid Gupshup App" == PartnerAPI.fetch_gupshup_app_details(app_name: "glific app")
    end

    test "rejects a response without an app list" do
      mock_partner_apps(fn %{"page" => "1"} ->
        %Tesla.Env{status: 200, body: Jason.encode!(%{status: "success"})}
      end)

      assert "Invalid Gupshup App" == PartnerAPI.fetch_gupshup_app_details(app_name: "glific app")
    end

    test "reports a failed app lookup" do
      mock_partner_apps(fn _params -> %Tesla.Env{status: 500, body: "error"} end)

      assert "Fetching app details failed, please double check App name and API key are correct" ==
               PartnerAPI.fetch_gupshup_app_details(app_name: "glific app")
    end
  end

  describe "organizations" do
    alias Glific.{
      Caches,
      Contacts,
      Fixtures,
      Partners.Organization,
      Settings
    }

    @valid_org_attrs %{
      name: "Organization Name",
      shortcode: "organization_shortcode",
      email: "Contact person email"
    }

    @valid_org_attrs_1 %{
      name: "Organization Name 1",
      shortcode: "organization_shortcode 1",
      email: "Contact person email 1"
    }

    @update_org_attrs %{
      name: "Updated Name",
      shortcode: "updated_shortcode"
    }

    @invalid_org_attrs %{bsp_id: nil, name: nil}

    @valid_default_language_attrs %{
      label: "English",
      label_locale: "English",
      locale: "en",
      is_active: true
    }

    def default_language_fixture(attrs \\ %{}) do
      {:ok, default_language} =
        attrs
        |> Enum.into(@valid_default_language_attrs)
        |> Settings.language_upsert()

      default_language
    end

    @spec contact_fixture() :: Contacts.Contact.t()
    def contact_fixture do
      organization = Fixtures.organization_fixture()

      {:ok, contact} =
        Glific.Contacts.create_contact(%{
          name: Person.name(),
          phone: Phone.EnUs.phone(),
          organization_id: organization.id
        })

      contact
    end

    test "list_organizations/0 returns all organizations" do
      _organization = Fixtures.organization_fixture()
      assert [_ | _] = Partners.list_organizations()
    end

    test "count_organizations/0 returns count of all organizations" do
      Fixtures.organization_fixture()
      assert Partners.count_organizations() >= 1

      Fixtures.organization_fixture(@valid_org_attrs_1)
      assert Partners.count_organizations() >= 2

      assert Partners.count_organizations(%{filter: %{name: "Organization Name 1"}}) == 1
    end

    test "get_organization!/1 returns the organization with given id" do
      organization = Fixtures.organization_fixture()
      assert Partners.get_organization!(organization.id) == organization
    end

    test "create_organization/1 with valid data creates an organization" do
      language = default_language_fixture()

      assert {:ok, %Organization{} = organization} =
               @valid_org_attrs
               |> Map.merge(%{
                 bsp_id: provider_fixture().id,
                 default_language_id: language.id,
                 active_language_ids: [language.id]
               })
               |> Partners.create_organization()

      assert organization.name == @valid_org_attrs.name
      assert organization.shortcode == @valid_org_attrs.shortcode
      assert organization.email == @valid_org_attrs.email
    end

    test "create_organization/1 with invalid data returns error changeset" do
      assert {:error, %Ecto.Changeset{}} = Partners.create_organization(@invalid_org_attrs)
    end

    test "create_organization/1 should add default values for organization settings" do
      language = default_language_fixture()

      {:ok, %Organization{} = organization} =
        @valid_org_attrs
        |> Map.merge(%{
          bsp_id: provider_fixture().id,
          default_language_id: language.id,
          active_language_ids: [language.id]
        })
        |> Partners.create_organization()

      assert organization.out_of_office.enabled == false
      day1 = get_in(organization.out_of_office.enabled_days, [Access.at(0)])
      assert day1.enabled == false
    end

    test "update_organization/2 with valid data updates the organization" do
      organization = Fixtures.organization_fixture()

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, @update_org_attrs)

      assert organization.name == @update_org_attrs.name
    end

    test "update_organization/2 with invalid data returns error changeset" do
      organization = Fixtures.organization_fixture()

      assert {:error, %Ecto.Changeset{}} =
               Partners.update_organization(organization, @invalid_org_attrs)

      assert organization == Partners.get_organization!(organization.id)
    end

    test "update_organization/2 should validate default language and active languages" do
      organization = Fixtures.organization_fixture()
      another_language = Fixtures.language_fixture()

      assert {:error, _} =
               Partners.update_organization(organization, %{
                 default_language_id: another_language.id
               })

      assert {:error, _} =
               Partners.update_organization(organization, %{active_language_ids: [99_999]})

      assert {:error, _} =
               Partners.update_organization(organization, %{
                 active_language_ids: [another_language.id]
               })
    end

    test "update_organization/2 should update new contact flow" do
      organization = Fixtures.organization_fixture()
      flow = Fixtures.flow_fixture()

      assert {:ok, updated_organization} =
               Partners.update_organization(organization, %{
                 newcontact_flow_id: flow.id
               })

      assert updated_organization.newcontact_flow_id == flow.id
    end

    test "update_organization/2 should update regex flow" do
      organization = Fixtures.organization_fixture()
      flow = Fixtures.flow_fixture()

      assert {:ok, updated_organization} =
               Partners.update_organization(organization, %{
                 regx_flow: %{
                   flow_id: flow.id,
                   regx: "test",
                   regx_opt: "i"
                 }
               })

      assert updated_organization.regx_flow.flow_id == flow.id
      assert updated_organization.regx_flow.regx == "test"
      assert updated_organization.regx_flow.regx_opt == "i"
    end

    test "update_organization/2 with organization new contact flow update is_pinned status of flow" do
      # organization with newcontact flow as nil
      organization = Fixtures.organization_fixture()

      flow =
        Fixtures.flow_fixture(%{
          name: "Test Flow",
          keywords: ["test_keyword"],
          flow_type: :message,
          version_number: "13.1.0"
        })

      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          out_of_office: %{
            enabled: false
          },
          newcontact_flow_id: flow.id
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      # organization with newcontact flow same as newly created flow
      assert organization.newcontact_flow_id == flow.id

      # creating new flow
      new_flow =
        Fixtures.flow_fixture(%{
          name: "Test Flow2",
          keywords: ["second_test_keyword"],
          flow_type: :message,
          version_number: "13.1.0"
        })

      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          out_of_office: %{
            enabled: false
          },
          newcontact_flow_id: new_flow.id
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      # organization with newcontact flow same as second newly created flow
      assert organization.newcontact_flow_id == new_flow.id

      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          out_of_office: %{
            enabled: false
          },
          newcontact_flow_id: nil
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      # organization with newcontact flow same as nil
      assert organization.newcontact_flow_id == nil
    end

    test "update_organization/2 with organization settings" do
      organization = Fixtures.organization_fixture()
      flow_id = 3

      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          out_of_office: %{
            enabled: true,
            start_time: ~T[10:00:00],
            end_time: ~T[20:00:00],
            enabled_days: [
              %{
                id: 1,
                enabled: true
              }
            ],
            flow_id: 3,
            default_flow_id: 1
          }
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      assert organization.out_of_office.enabled == true
      assert organization.out_of_office.start_time == ~T[10:00:00]
      day1 = get_in(organization.out_of_office.enabled_days, [Access.at(0)])
      assert day1.enabled == true
      # Days in the input should be updated accordingly, other days should be disabled
      day2 = get_in(organization.out_of_office.enabled_days, [Access.at(1)])
      assert day2.enabled == false

      # also check and ensure that out of office flow is set in flow keywords
      flow_keywords_map = Glific.Flows.flow_keywords_map(organization.id)
      assert flow_keywords_map["draft"]["outofoffice"] == flow_id
      assert flow_keywords_map["published"]["outofoffice"] == flow_id

      # disable out_of_office setting
      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          out_of_office: %{
            enabled: false
          }
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      assert organization.out_of_office.enabled == false

      # also check and ensure that out of office flow is not set in flow keywords
      flow_keywords_map = Glific.Flows.flow_keywords_map(organization.id)
      assert flow_keywords_map["draft"]["outofoffice"] == nil
      assert flow_keywords_map["published"]["outofoffice"] == nil
    end

    test "update_organization/2 update setting column of organization" do
      organization = Fixtures.organization_fixture()

      # With invalid fields
      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          setting: %{
            something: true,
            lorem: "TRUE"
          }
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      assert is_map_key(organization.setting, :something) == false
      assert is_map_key(organization.setting, :lorem) == false

      # with valid fields
      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          setting: %{
            report_frequency: "MONTHLY",
            run_flow_each_time: true,
            low_balance_threshold: 20,
            send_warning_mail: true
          }
        })

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, update_org_attrs)

      assert organization.setting.report_frequency == "MONTHLY"
      assert organization.setting.run_flow_each_time == true
      assert organization.setting.low_balance_threshold == 20
      assert organization.setting.send_warning_mail == true
    end

    test "delete_organization/1 soft deletes the organization" do
      organization = Fixtures.organization_fixture()
      assert {:ok, %Organization{} = deleted_org} = Partners.delete_organization(organization)
      assert deleted_org.deleted_at != nil

      # Organization record is preserved (accessible by ID with include_deleted)
      assert %Organization{} =
               Repo.get!(Organization, organization.id,
                 skip_organization_id: true,
                 include_deleted: true
               )

      # But excluded from list queries
      org_list = Partners.list_organizations(%{filter: %{name: organization.name}})
      assert Enum.empty?(org_list)
    end

    test "delete_organization_test_data/1 deletes the organization test data" do
      organization = Fixtures.organization_fixture()

      # add a few messages
      Fixtures.message_fixture(%{organization_id: organization.id})
      Fixtures.message_fixture(%{organization_id: organization.id})

      assert {:ok, organization} == Partners.delete_organization_test_data(organization)
      assert Partners.get_organization!(organization.id) != nil

      {:ok, result} =
        Repo.query("SELECT count(*) FROM contacts WHERE id = #{organization.contact_id}")

      [[count]] = result.rows
      assert count == 1

      {:ok, result} = Repo.query("SELECT count(*) FROM messages")
      [[count]] = result.rows
      assert count == 0
    end

    test "change_organization/1 returns a organization changeset" do
      organization = Fixtures.organization_fixture()
      assert %Ecto.Changeset{} = Partners.change_organization(organization)
    end

    test "list_contacts/1 with multiple contacts" do
      _org0 = Fixtures.organization_fixture(@valid_org_attrs)
      _org1 = Fixtures.organization_fixture(@valid_org_attrs_1)

      assert length(Partners.list_organizations()) >= 2
    end

    test "list_organization/1 with multiple organization filteres" do
      _org0 = Fixtures.organization_fixture(@valid_org_attrs)
      org1 = Fixtures.organization_fixture(@valid_org_attrs_1)

      org_list = Partners.list_organizations(%{filter: %{name: org1.name}})
      assert org_list == [org1]

      org_list = Partners.list_organizations(%{filter: %{shortcode: org1.shortcode}})
      assert org_list == [org1]

      org_list = Partners.list_organizations(%{filter: %{email: org1.email}})
      assert org_list == [org1]

      org_list = Partners.list_organizations(%{order: :asc, filter: %{name: "ABC"}})
      assert org_list == []

      org_list = Partners.list_organizations()
      assert length(org_list) >= 3
    end

    test "list_organizations/1 with foreign key filters" do
      provider = provider_fixture(@valid_attrs)
      default_language = default_language_fixture()

      {:ok, organization} =
        @valid_org_attrs
        |> Map.merge(%{
          bsp_id: provider.id,
          default_language_id: default_language.id,
          active_language_ids: [default_language.id]
        })
        |> Partners.create_organization()

      # we need this to ensure we get the right values set by triggers
      organization = Partners.get_organization!(organization.id)

      assert [organization] == Partners.list_organizations(%{filter: %{bsp: provider.name}})

      assert [organization] ==
               Partners.list_organizations(%{filter: %{name: "Organization Name"}})

      assert [] == Partners.list_organizations(%{filter: %{bsp: "RandomString"}})

      assert [] == Partners.list_organizations(%{filter: %{default_language: "Hindi"}})
    end

    test "ensure that creating organization with out provider give an error" do
      assert {:error, %Ecto.Changeset{}} = Partners.create_organization(@valid_org_attrs)
    end

    test "ensure that creating organization  with same whats app number give an error" do
      organization = Fixtures.organization_fixture(@valid_org_attrs)

      assert {:error, %Ecto.Changeset{}} =
               Map.merge(@valid_org_attrs, %{bsp_id: organization.bsp_id})
               |> Partners.create_organization()
    end

    test "set_out_of_office_values/1 should set values for hours and days" do
      organization = Fixtures.organization_fixture()

      updated_organization = Partners.set_out_of_office_values(organization)
      assert updated_organization.hours == [~T[09:00:00], ~T[20:00:00]]
      assert updated_organization.days == [1, 2, 3, 4, 5]

      update_org_attrs =
        @update_org_attrs
        |> Map.merge(%{
          out_of_office: %{
            enabled: true,
            start_time: ~T[10:00:00],
            end_time: ~T[20:00:00],
            enabled_days: [
              %{id: 1, enabled: true},
              %{id: 2, enabled: true}
            ],
            flow_id: 1
          }
        })

      {:ok, updated_organization} = Partners.update_organization(organization, update_org_attrs)

      organization_with_set_values = Partners.set_out_of_office_values(updated_organization)
      assert organization_with_set_values.hours == [~T[10:00:00], ~T[20:00:00]]
      assert organization_with_set_values.days == [1, 2]
    end

    test "active_organizations/0 should return list of active organizations" do
      organization = Fixtures.organization_fixture()
      organizations = Partners.active_organizations([])
      assert organizations[organization.id] != nil

      {:ok, _} = Partners.update_organization(organization, %{is_active: false})
      organizations = Partners.active_organizations([])
      assert organizations[organization.id] == nil
    end

    test "organization/1 should return cached data" do
      organization_id = Fixtures.get_org_id()
      organization = Partners.organization(organization_id)

      assert organization != nil
      assert organization.hours != nil
      assert organization.days != nil
    end

    test "organization/1 should return data if key is a shortcode and cache it" do
      global_organization_id = 0
      organization = Fixtures.organization_fixture(%{shortcode: "new_org"})

      # remove organization data from cache which might be added by fixture
      Caches.remove(global_organization_id, [
        {:organization, organization.id},
        {:organization, organization.shortcode}
      ])

      organization_to_be_cached = Partners.organization(organization.shortcode)

      assert organization_to_be_cached.id == organization.id

      # check whether organization is cached
      assert {:ok, %Partners.Organization{}} =
               Caches.get(global_organization_id, {:organization, organization.shortcode})

      #  with wrong shortcode it returns an error
      assert {:error, _} = Partners.organization("wrong_shortcode")
    end

    test "organization/1 should return cached active languages" do
      organization = Fixtures.organization_fixture() |> Repo.preload(:default_language)

      default_language = organization.default_language
      organization = Partners.organization(organization.id)

      assert organization.languages == [default_language]
    end

    test "organization_contact_id/1 by id should return cached organization's contact id" do
      organization_id = Fixtures.get_org_id()

      assert Partners.organization_contact_id(organization_id) > 0
    end

    test "organization_language_id/1 by id should return cached organization's default langauage id" do
      organization = Fixtures.organization_fixture()
      Partners.organization(organization.id)

      assert Partners.organization_language_id(organization.id) ==
               organization.default_language_id
    end

    test "organization_timezone/1 by id should return cached organization's timezone" do
      organization_id = Fixtures.get_org_id()
      assert Partners.organization_timezone(organization_id) != nil
    end

    test "organization_out_of_office_summary/1 by id should return cached data" do
      organization = Fixtures.organization_fixture()
      organization = Partners.organization(organization.id)

      hours = organization.hours
      days = organization.days
      assert hours != nil
      assert days != nil
    end

    test "perform_all/3 should run handler for all active organizations" do
      organization = Fixtures.organization_fixture()

      contact =
        Fixtures.contact_fixture(%{
          bsp_status: :session_and_hsm,
          optin_time: Timex.shift(DateTime.utc_now(), hours: -26),
          last_message_at: Timex.shift(DateTime.utc_now(), hours: -25),
          organization_id: organization.id
        })

      Partners.perform_all(&Contacts.update_contact_status/2, %{}, [])

      curr_org_id = Repo.get_organization_id()
      Repo.put_organization_id(organization.id)
      updated_contact = Contacts.get_contact!(contact.id)
      assert updated_contact.bsp_status == :hsm
      Repo.put_organization_id(curr_org_id)
    end
  end

  describe "organization's credentials" do
    alias Glific.{
      Contacts,
      Fixtures,
      Partners,
      Partners.Credential,
      Partners.Organization,
      Seeds.SeedsDev
    }

    @opted_in_contact_phone "8989898989"

    setup do
      default_provider = SeedsDev.seed_providers()
      SeedsDev.seed_organizations(default_provider)

      Tesla.Mock.mock(fn
        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body:
              Jason.encode!(%{
                "status" => "success",
                "users" => [
                  %{
                    "countryCode" => "91",
                    "lastMessageTimeStamp" => 1_600_402_466_679,
                    "optinSource" => "URL",
                    "optinStatus" => "OPT_IN",
                    "optinTimeStamp" => 1_598_338_828_546,
                    "phoneCode" => "91" <> @opted_in_contact_phone
                  }
                ]
              })
          }
      end)

      :ok
    end

    test "create_credential/1 with valid data creates a credential",
         %{organization_id: organization_id} = _attrs do
      provider = provider_fixture()

      valid_attrs = %{
        shortcode: provider.shortcode,
        secrets: %{api_key: "test_value"},
        organization_id: organization_id
      }

      assert {:ok, %Credential{} = credential} = Partners.create_credential(valid_attrs)

      assert credential.secrets == valid_attrs.secrets

      # credential with same provider shortcode for the organization should not be allowed
      valid_attrs = %{
        shortcode: provider.shortcode,
        secrets: %{provider_key: "test_value_2"},
        organization_id: organization_id
      }

      assert {:error, %Ecto.Changeset{}} = Partners.create_credential(valid_attrs)
    end

    test "get_credential/1 returns the organization credential for given shortcode",
         %{organization_id: organization_id} = _attrs do
      provider = provider_fixture()

      valid_attrs = %{
        shortcode: provider.shortcode,
        secrets: %{api_key: "test_value"},
        organization_id: organization_id
      }

      {:ok, _credential} = Partners.create_credential(valid_attrs)

      assert {:ok, %Credential{}} =
               Partners.get_credential(%{
                 organization_id: organization_id,
                 shortcode: provider.shortcode
               })
    end

    test "update_credential/1 with valid data updates an organization's credential",
         %{organization_id: organization_id} = _attrs do
      provider = provider_fixture()

      valid_attrs = %{
        shortcode: provider.shortcode,
        secrets: %{api_key: "test_value"},
        organization_id: organization_id
      }

      {:ok, credential} = Partners.create_credential(valid_attrs)

      valid_update_attrs = %{
        secrets: %{api_key: "updated_test_value"}
      }

      assert {:ok, %Credential{} = credential} =
               Partners.update_credential(
                 credential,
                 valid_update_attrs
               )

      assert credential.secrets == valid_update_attrs.secrets
    end

    test "update_credential/2 for google_cloud_storage saves without changing bucket settings",
         %{organization_id: organization_id} = _attrs do
      {:ok, credential} =
        Partners.create_credential(%{
          shortcode: "google_cloud_storage",
          secrets: %{
            "bucket" => "old-bucket",
            "service_account" => Jason.encode!(%{"client_email" => "gcs@example.com"})
          },
          is_active: true,
          organization_id: organization_id
        })

      Tesla.Mock.mock(fn %{method: :patch} -> flunk("saving GCS settings patched the bucket") end)

      updated_secrets = %{
        "bucket" => "new-bucket",
        "service_account" => Jason.encode!(%{"client_email" => "gcs@example.com"})
      }

      assert {:ok, %Credential{} = updated_credential} =
               Partners.update_credential(credential, %{secrets: updated_secrets})

      assert updated_credential.secrets == updated_secrets
    end

    test "update_credential/2 for google_cloud_storage drops the cached access token",
         %{organization_id: organization_id} = _attrs do
      {:ok, credential} =
        Partners.create_credential(%{
          shortcode: "google_cloud_storage",
          secrets: %{"bucket" => "bucket", "service_account" => "{}"},
          is_active: true,
          organization_id: organization_id
        })

      Caches.set(organization_id, {:provider_token, "google_cloud_storage"}, "old-token")

      assert {:ok, %Credential{}} =
               Partners.update_credential(credential, %{
                 secrets: %{"bucket" => "bucket", "service_account" => "{}"}
               })

      assert {:ok, false} =
               Caches.get(organization_id, {:provider_token, "google_cloud_storage"})
    end

    test "update_credential/2 for gupshup enterprise should update credentials",
         %{organization_id: organization_id} = _attrs do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup_enterprise"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"user_id" => "updated_user_id", "password" => "updated_password"},
        organization_id: organization_id
      }

      {:ok, updated_credential} = Partners.update_credential(credential, valid_update_attrs)
      assert "updated_password" == updated_credential.secrets["password"]
      assert "updated_user_id" == updated_credential.secrets["user_id"]
    end

    test "update_credential/2 for gupshup should update credentials and apply gupshup settings",
         %{organization_id: organization_id} = _attrs do
      test_pid = self()

      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/token"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        # Validates that the app details are fetched
        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/details"} ->
          {:ok,
           %Tesla.Env{
             status: 200,
             body: Jason.encode!(%{appDetails: %{name: "some_app", id: "some_id"}})
           }}

        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        # Validates that the verify_otp template is submitted
        %{
          method: :post,
          url: "https://partner.gupshup.io/partner/app/some_id/templates",
          body: body
        } ->
          if body =~ "vertical=verify_otp" do
            {:ok,
             %Tesla.Env{
               status: 200,
               body: Jason.encode!(%{template: %{id: Ecto.UUID.generate()}})
             }}
          end

        # Validates that template messaging is enabled
        %{method: :put, url: "https://partner.gupshup.io/partner/app/some_id/appPreference"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        # Validates that the subscriptions are set
        %{
          method: :post,
          url: "https://partner.gupshup.io/partner/app/some_id/subscription",
          body: body
        } ->
          send(test_pid, {:subscription, URI.decode_query(body)})
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{status: "success"})}}
      end)

      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"app_name" => "some_app", "api_key" => "some_key", "app_id" => "some_id"},
        organization_id: organization_id
      }

      {:ok, updated_credential} = Partners.update_credential(credential, valid_update_attrs)
      assert "some_app" == updated_credential.secrets["app_name"]
      assert "some_id" == updated_credential.secrets["app_id"]
      assert "some_key" == updated_credential.secrets["api_key"]

      assert_received {:subscription, %{"version" => "2"}}

      assert_received {:subscription,
                       %{
                         "version" => "3",
                         "modes" => "FLOW_MESSAGE",
                         "tag" => "whatsapp_forms_webhook_" <> _
                       }}
    end

    test "update_credential/2 for gupshup sets the form reply subscription even when an earlier step fails",
         %{organization_id: organization_id} = _attrs do
      test_pid = self()

      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/token"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/details"} ->
          {:ok,
           %Tesla.Env{
             status: 200,
             body: Jason.encode!(%{appDetails: %{name: "some_app", id: "some_id"}})
           }}

        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        # The OTP template already exists, so the steps inside the try stop here
        %{method: :post, url: "https://partner.gupshup.io/partner/app/some_id/templates"} ->
          {:ok, %Tesla.Env{status: 400, body: Jason.encode!(%{status: "error"})}}

        %{
          method: :post,
          url: "https://partner.gupshup.io/partner/app/some_id/subscription",
          body: body
        } ->
          send(test_pid, {:subscription, URI.decode_query(body)})
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{status: "success"})}}
      end)

      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"app_name" => "some_app", "api_key" => "some_key", "app_id" => "some_id"},
        organization_id: organization_id
      }

      with_mock Appsignal, [:passthrough], send_error: fn _, _, _ -> nil end do
        assert {:ok, _credential} = Partners.update_credential(credential, valid_update_attrs)
      end

      assert_received {:subscription, %{"version" => "3", "modes" => "FLOW_MESSAGE"}}
      refute_received {:subscription, %{"version" => "2"}}
    end

    test "update_credential/2 for gupshup with mismatched App Name and App ID should give proper error" <>
           "should give proper error and reset secrets",
         %{organization_id: organization_id} = _attrs do
      # Validates that the verify_otp template is submitted
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/token"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/details"} ->
          {:ok,
           %Tesla.Env{
             status: 200,
             body: Jason.encode!(%{appDetails: %{name: "different_app", id: "some_id"}})
           }}

        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}
      end)

      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"app_name" => "some_app", "api_key" => "some_key", "app_id" => "some_id"},
        organization_id: organization_id
      }

      {:error, "App Name and/or App ID invalid"} =
        Partners.update_credential(credential, valid_update_attrs)

      assert {:ok, %Credential{} = updated_credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      assert "NA" == updated_credential.secrets["app_name"]
      assert "NA" == updated_credential.secrets["app_id"]
      assert "NA" == updated_credential.secrets["api_key"]
    end

    test "update_credential/2 for gupshup with invalid App ID should give proper error" <>
           "should give proper error and reset secrets",
         %{organization_id: organization_id} = _attrs do
      # Validates that the verify_otp template is submitted
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/token"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        %{method: :get, url: "https://partner.gupshup.io/partner/app/some_id/details"} ->
          {:ok,
           %Tesla.Env{
             status: 422,
             body: Jason.encode!(%{success: false, message: "Invalid App ID"})
           }}

        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}
      end)

      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"app_name" => "some_app", "api_key" => "some_key", "app_id" => "some_id"},
        organization_id: organization_id
      }

      {:error,
       "Fetching app details failed, please double check App name, App ID and API key are correct"} =
        Partners.update_credential(credential, valid_update_attrs)

      assert {:ok, %Credential{} = updated_credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      assert "NA" == updated_credential.secrets["app_name"]
      assert "NA" == updated_credential.secrets["app_id"]
      assert "NA" == updated_credential.secrets["api_key"]
    end

    test "update_credential/2 for gupshup with empty creds, should error out",
         %{organization_id: organization_id} = _attrs do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"app_name" => "", "api_key" => "", "app_id" => ""},
        organization_id: organization_id
      }

      {:error, "App Name and API Key and App ID can't be empty"} =
        Partners.update_credential(credential, valid_update_attrs)
    end

    test "update_credential/2 for gupshup should send email notification to support",
         %{organization_id: organization_id} = _attrs do
      # Validates that the verify_otp template is submitted
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://partner.gupshup.io/partner/app/test_app_id/token"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        %{method: :get, url: "https://partner.gupshup.io/partner/app/test_app_id/details"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"appDetails" => %{"name" => "test_app", "id" => "test_app_id"}})
          }

        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{success: true})}}

        %{
          method: :post,
          url: "https://partner.gupshup.io/partner/app/test_app_id/templates",
          body: body
        } ->
          if body =~ "vertical=verify_otp" do
            {:ok,
             %Tesla.Env{
               status: 200,
               body: Jason.encode!(%{template: %{id: Ecto.UUID.generate()}})
             }}
          end
      end)

      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      assert {:ok, %Credential{} = credential} =
               Repo.fetch_by(Credential, %{provider_id: provider.id})

      valid_update_attrs = %{
        keys: %{},
        shortcode: provider.shortcode,
        secrets: %{"app_name" => "test_app", "api_key" => "test_key", "app_id" => "test_app_id"},
        organization_id: organization_id
      }

      {:ok, _updated_credential} = Partners.update_credential(credential, valid_update_attrs)
      # Assert that an email was sent to support
      assert_email_sent(fn email ->
        email.subject =~ "Gupshup Setup Completed" and
          email.to == [Mailer.glific_support()]
      end)

      # Verify email was logged
      assert MailLog.count_mail_logs(%{
               filter: %{organization_id: organization_id, category: "Gupshup Setup"}
             }) == 1
    end

    test "update_credential/2 for bigquery rejects non-string service_account",
         %{organization_id: organization_id} = _attrs do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, credential} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{},
          provider_id: provider.id,
          organization_id: organization_id
        })
        |> Repo.insert()

      assert {:error, "service_account must be a non-empty JSON string"} =
               Partners.update_credential(credential, %{
                 secrets: %{"service_account" => %{}},
                 is_active: false,
                 organization_id: organization_id
               })
    end

    test "create_credential/1 for bigquery rejects empty secrets",
         %{organization_id: organization_id} = _attrs do
      assert {:error, "service_account must be a non-empty JSON string"} =
               Partners.create_credential(%{
                 shortcode: "bigquery",
                 secrets: %{},
                 organization_id: organization_id
               })
    end

    test "create_credential/1 for bigquery rejects empty string service_account",
         %{organization_id: organization_id} = _attrs do
      assert {:error, "service_account must be a non-empty JSON string"} =
               Partners.create_credential(%{
                 shortcode: "bigquery",
                 secrets: %{"service_account" => ""},
                 organization_id: organization_id
               })
    end

    test "create_credential/1 for bigquery blocks save when service account lacks permissions",
         %{organization_id: organization_id} = _attrs do
      service_account_json =
        Jason.encode!(%{
          project_id: "DEFAULT PROJECT ID",
          private_key_id: "DEFAULT API KEY",
          client_email: "DEFAULT CLIENT EMAIL",
          private_key: "DEFAULT PRIVATE KEY"
        })

      valid_attrs = %{
        shortcode: "bigquery",
        secrets: %{"service_account" => service_account_json},
        is_active: true,
        organization_id: organization_id
      }

      with_mock(Goth.Token, [],
        fetch: fn _source ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ) do
        Tesla.Mock.mock(fn %{method: method, url: url} ->
          if method == :post && String.contains?(url, "/datasets") do
            %Tesla.Env{
              status: 403,
              body:
                ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
            }
          else
            %Tesla.Env{status: 200, body: "{}"}
          end
        end)

        assert {:error, error} = Partners.create_credential(valid_attrs)
        assert error =~ "bigquery.datasets.create"
      end

      # Credential should not have been persisted
      assert {:error, _} =
               Partners.get_credential(%{organization_id: organization_id, shortcode: "bigquery"})
    end

    test "update_credential/2 for bigquery blocks save when service account lacks permissions",
         %{organization_id: organization_id} = _attrs do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, credential} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{},
          provider_id: provider.id,
          organization_id: organization_id
        })
        |> Repo.insert()

      service_account_json =
        Jason.encode!(%{
          project_id: "DEFAULT PROJECT ID",
          private_key_id: "DEFAULT API KEY",
          client_email: "DEFAULT CLIENT EMAIL",
          private_key: "DEFAULT PRIVATE KEY"
        })

      update_attrs = %{
        secrets: %{"service_account" => service_account_json},
        is_active: true,
        organization_id: organization_id
      }

      with_mock(Goth.Token, [],
        fetch: fn _source ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ) do
        Tesla.Mock.mock(fn %{method: method, url: url} ->
          if method == :post && String.contains?(url, "/insertAll") do
            %Tesla.Env{
              status: 403,
              body:
                ~s({"error":{"code":403,"status":"PERMISSION_DENIED","message":"Access denied"}})
            }
          else
            %Tesla.Env{status: 200, body: "{}"}
          end
        end)

        assert {:error, error} = Partners.update_credential(credential, update_attrs)
        assert error =~ "bigquery.tables.updateData"
      end

      # Credential should remain unchanged (still has empty secrets, not the new service_account)
      {:ok, unchanged} =
        Partners.get_credential(%{organization_id: organization_id, shortcode: "bigquery"})

      assert unchanged.secrets["service_account"] == nil
    end

    test "create_credential/1 for bigquery returns error when service account is invalid JSON",
         %{organization_id: organization_id} = _attrs do
      valid_attrs = %{
        shortcode: "bigquery",
        secrets: %{"service_account" => "this is not valid json"},
        is_active: true,
        organization_id: organization_id
      }

      assert {:error, "Invalid service account JSON"} = Partners.create_credential(valid_attrs)
    end

    test "update_credential/2 for bigquery returns error when sync_schema_with_bigquery fails",
         %{organization_id: organization_id} = _attrs do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, credential} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{},
          provider_id: provider.id,
          organization_id: organization_id
        })
        |> Repo.insert()

      service_account_json =
        Jason.encode!(%{
          project_id: "DEFAULT PROJECT ID",
          private_key_id: "DEFAULT API KEY",
          client_email: "DEFAULT CLIENT EMAIL",
          private_key: "DEFAULT PRIVATE KEY"
        })

      with_mock(Glific.BigQuery, [:passthrough],
        validate_bigquery_credentials: fn _sa, _org_id -> {:ok, :valid} end,
        sync_schema_with_bigquery: fn _org_id -> {:error, "BigQuery sync failed"} end
      ) do
        assert {:error, "BigQuery sync failed"} =
                 Partners.update_credential(credential, %{
                   secrets: %{"service_account" => service_account_json},
                   organization_id: organization_id
                 })
      end
    end

    test "update_credential/2 for maytapi should update credentials" do
      org = SeedsDev.seed_organizations()

      Tesla.Mock.mock(fn
        %{
          method: :get,
          url: "https://api.maytapi.com/api/3fa22108-f464-41e5-81d9-d8a298854430/listPhones"
        } ->
          {:ok, %Tesla.Env{status: 200, body: ~s([
            {
              "id": 45976,
              "name": "",
              "number": "918887048283",
              "status": "active",
              "type": "whatsapp",
              "data": {"mobile_proxy": true},
              "multi_device": true
            }
          ])}}

        %{
          method: :get,
          url: "https://api.maytapi.com/api/3fa22108-f464-41e5-81d9-d8a298854430/45976/getGroups"
        } ->
          {:ok, %Tesla.Env{status: 200, body: ~s({
            "count": 1,
            "data": [
              {
                "id": "120363411352918646@g.us",
                "name": "test",
                "admins": ["918887048283@c.us"],
                "participants": ["918887048283@c.us", "914287925084@c.us"],
                "config": {
                  "approveNewMembers": false,
                  "disappear": false,
                  "edit": "all",
                  "membersCanAddMembers": false,
                  "send": "all"
                }
              }
            ]
          })}}

        %{
          method: :post,
          url: "https://api.maytapi.com/api/3fa22108-f464-41e5-81d9-d8a298854430/setWebhook"
        } ->
          {:ok, %Tesla.Env{status: 200, body: ~s({"success": true})}}
      end)

      {:ok, credential} =
        Partners.create_credential(%{
          organization_id: org.id,
          shortcode: "maytapi",
          keys: %{},
          secrets: %{
            "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
            "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
          }
        })

      valid_update_attrs = %{
        keys: %{},
        secrets: %{
          "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
          "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
        },
        is_active: true,
        organization_id: org.id,
        shortcode: "maytapi"
      }

      assert {:ok, _cred} = Partners.update_credential(credential, valid_update_attrs)

      assert_enqueued(worker: WAWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :wa_group)

      notifications =
        Repo.all(
          from n in Notification,
            where: n.organization_id == ^org.id and n.category == "WhatsApp Groups",
            order_by: [desc: n.inserted_at]
        )

      messages = Enum.map(notifications, & &1.message)

      assert "Syncing of WhatsApp groups and contacts has started in the background." in messages

      assert "Syncing of WhatsApp groups and contacts has been completed successfully." in messages

      severities = Enum.map(notifications, & &1.severity)
      assert Notifications.types().info in severities
    end

    test "update_credential/2 for maytapi should not update credentials with wrong payload" do
      org = SeedsDev.seed_organizations()

      {:ok, credential} =
        Partners.create_credential(%{
          organization_id: org.id,
          shortcode: "maytapi",
          keys: %{},
          secrets: %{
            "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
            "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
          }
        })

      valid_update_attrs = %{
        keys: %{},
        secrets: %{
          "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
          "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
        },
        is_active: true,
        organization_id: org.id,
        shortcode: "maytapi"
      }

      Tesla.Mock.mock(fn
        %{
          method: :get,
          url: "https://api.maytapi.com/api/3fa22108-f464-41e5-81d9-d8a298854430/listPhones"
        } ->
          {:ok, %Tesla.Env{status: 200, body: ~s([
            {
              "id": 45976,
              "name": "",
              "number": "918887048283",
              "type": "whatsapp",
              "data": {"mobile_proxy": true},
              "multi_device": true
            }
          ])}}
      end)

      assert {:ok, _cred} = Partners.update_credential(credential, valid_update_attrs)

      assert_enqueued(worker: WAWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :wa_group)

      notifications =
        Repo.all(
          from n in Notification,
            where: n.organization_id == ^org.id and n.category == "WhatsApp Groups",
            order_by: [desc: n.inserted_at]
        )

      messages = Enum.map(notifications, & &1.message)

      assert "Syncing of WhatsApp groups and contacts has started in the background." in messages

      assert "WhatsApp group data sync failed: \"No active phones available\"" in messages

      severities = Enum.map(notifications, & &1.severity)
      assert Notifications.types().info in severities
      assert Notifications.types().critical in severities
    end

    test "get_global_field_map/2 for organization should return global fields map" do
      organization = Fixtures.organization_fixture(%{fields: %{"org_name" => "Glific"}})
      global_fields = Partners.get_global_field_map(organization.id)
      assert global_fields == %{"org_name" => "Glific"}
    end

    test "valid_bsp?/2 for credentials should return true when credentials are valid", _attrs do
      {:ok, gupshup_provider} = Repo.fetch_by(Provider, %{shortcode: "gupshup"})

      {:ok, gupshup_credentials} = Repo.fetch_by(Credential, %{provider_id: gupshup_provider.id})

      assert true == gupshup_credentials |> Repo.preload([:provider]) |> Partners.valid_bsp?()

      {:ok, gupshup_enterprise_provider} =
        Repo.fetch_by(Provider, %{shortcode: "gupshup_enterprise"})

      assert {:ok, gupshup_enterprise_credentials} =
               Repo.fetch_by(Credential, %{provider_id: gupshup_enterprise_provider.id})

      assert true ==
               gupshup_enterprise_credentials
               |> Repo.preload([:provider])
               |> Partners.valid_bsp?()
    end

    @default_goth_json """
    {
    "project_id": "DEFAULT PROJECT ID",
    "private_key_id": "DEFAULT API KEY",
    "client_email": "DEFAULT CLIENT EMAIL",
    "private_key": "DEFAULT PRIVATE KEY"
    }
    """

    test "get_organization_services/2 for organization should return organization services key value pair",
         %{organization_id: organization_id} = _attrs do
      organization_services = Partners.get_organization_services()

      assert organization_services[organization_id]["bigquery"] == false
      assert organization_services[organization_id]["dialogflow"] == false
      assert organization_services[organization_id]["fun_with_flags"] == true
      assert organization_services[organization_id]["google_cloud_storage"] == false
      assert organization_services[organization_id]["maytapi"] == false

      valid_attrs = %{
        secrets: %{"service_account" => @default_goth_json},
        is_active: true,
        shortcode: "bigquery",
        organization_id: organization_id
      }

      with_mock(Goth.Token, [],
        fetch: fn _source ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ) do
        Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 200, body: "{}"} end)
        {:ok, _credential} = Partners.create_credential(valid_attrs)
      end

      updated_organization_services = Partners.get_organization_services()

      assert updated_organization_services[organization_id]["bigquery"] == true
      assert updated_organization_services[organization_id]["dialogflow"] == false
      assert updated_organization_services[organization_id]["fun_with_flags"] == true
      assert updated_organization_services[organization_id]["google_cloud_storage"] == false
    end

    test "get_org_services_by_id/1 for organization should return organization services key value pair by id",
         %{organization_id: organization_id} = _attrs do
      organization_services = Partners.get_org_services_by_id(organization_id)

      assert organization_services["bigquery"] == false
      assert organization_services["dialogflow"] == false
      assert organization_services["fun_with_flags"] == true
      assert organization_services["google_cloud_storage"] == false

      valid_attrs = %{
        secrets: %{"service_account" => @default_goth_json},
        is_active: true,
        shortcode: "bigquery",
        organization_id: organization_id
      }

      with_mock(Goth.Token, [],
        fetch: fn _source ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ) do
        Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 200, body: "{}"} end)
        {:ok, _credential} = Partners.create_credential(valid_attrs)
      end

      updated_organization_services = Partners.get_org_services_by_id(organization_id)

      assert updated_organization_services["bigquery"] == true
      assert updated_organization_services["dialogflow"] == false
      assert updated_organization_services["fun_with_flags"] == true
      assert updated_organization_services["google_cloud_storage"] == false
    end

    test "get_goth_token/2 should return goth token",
         %{organization_id: organization_id} = _attrs do
      with_mock(
        Goth.Token,
        [],
        fetch: fn _url ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ) do
        valid_attrs = %{
          shortcode: "bigquery",
          secrets: %{
            "service_account" =>
              Jason.encode!(%{
                project_id: "DEFAULT PROJECT ID",
                private_key_id: "DEFAULT API KEY",
                client_email: "DEFAULT CLIENT EMAIL",
                private_key: "DEFAULT PRIVATE KEY"
              })
          },
          is_active: true,
          organization_id: organization_id
        }

        Glific.Caches.remove(organization_id, [{:provider_token, "bigquery"}])

        Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 200, body: "{}"} end)
        {:ok, _credential} = Partners.create_credential(valid_attrs)

        token = Partners.get_goth_token(organization_id, "bigquery")

        assert token != nil
      end
    end

    test "get_token/1 should return goth token for gcs",
         %{organization_id: organization_id} = _attrs do
      with_mock(
        Goth.Token,
        [],
        fetch: fn _url ->
          {:ok, %{token: "0xFAKETOKEN_Q=", expires: System.system_time(:second) + 120}}
        end
      ) do
        valid_attrs = %{
          shortcode: "google_cloud_storage",
          secrets: %{
            "service_account" =>
              Jason.encode!(%{
                project_id: "DEFAULT PROJECT ID",
                private_key_id: "DEFAULT API KEY",
                client_email: "DEFAULT CLIENT EMAIL",
                private_key: "DEFAULT PRIVATE KEY"
              })
          },
          is_active: true,
          organization_id: organization_id
        }

        Glific.Caches.remove(organization_id, [{:provider_token, "google_cloud_storage"}])

        {:ok, _credential} = Partners.create_credential(valid_attrs)

        token = Partners.get_goth_token(organization_id, "google_cloud_storage")

        assert token != nil
      end
    end

    test "get_token/1 on returning account not found error in goth token should disable GCS",
         %{organization_id: organization_id} = _attrs do
      with_mocks([
        {
          Goth.Token,
          [:passthrough],
          [
            fetch: fn _url ->
              {:error,
               "Could not retrieve token, response: {\"error\":\"invalid_grant\",\"error_description\":\"Invalid grant: account not found\"}"}
            end
          ]
        }
      ]) do
        valid_attrs = %{
          shortcode: "google_cloud_storage",
          secrets: %{
            "service_account" =>
              Jason.encode!(%{
                project_id: "DEFAULT PROJECT ID",
                private_key_id: "DEFAULT API KEY",
                client_email: "DEFAULT CLIENT EMAIL",
                private_key: "DEFAULT PRIVATE KEY"
              })
          },
          is_active: true,
          organization_id: organization_id
        }

        Glific.Caches.remove(organization_id, [{:provider_token, "google_cloud_storage"}])

        {:ok, _credential} = Partners.create_credential(valid_attrs)

        assert true == is_nil(Partners.get_goth_token(organization_id, "google_cloud_storage"))

        {:ok, cred} =
          Partners.get_credential(%{
            organization_id: organization_id,
            shortcode: "google_cloud_storage"
          })

        assert cred.is_active == false
      end
    end

    test "get_token/1 on return error in goth token should block BigQuery credential creation",
         %{organization_id: organization_id} = _attrs do
      with_mocks([
        {
          Goth.Token,
          [:passthrough],
          [
            fetch: fn _url ->
              {:error,
               "Could not retrieve token, response: {\"error\":\"invalid_grant\",\"error_description\":\"Invalid grant: account not found\"}"}
            end
          ]
        }
      ]) do
        valid_attrs = %{
          shortcode: "bigquery",
          secrets: %{
            "service_account" =>
              Jason.encode!(%{
                project_id: "DEFAULT PROJECT ID",
                private_key_id: "DEFAULT API KEY",
                client_email: "DEFAULT CLIENT EMAIL",
                private_key: "DEFAULT PRIVATE KEY"
              })
          },
          is_active: true,
          organization_id: organization_id
        }

        Glific.Caches.remove(organization_id, [{:provider_token, "bigquery"}])

        # With an invalid service account token, create_credential should be blocked
        assert {:error, _reason} = Partners.create_credential(valid_attrs)

        # No credential should have been created
        assert {:error, _} =
                 Partners.get_credential(%{
                   organization_id: organization_id,
                   shortcode: "bigquery"
                 })
      end
    end

    test "disable_credential/2 should disable the credentials and create notification",
         %{organization_id: organization_id} = _attrs do
      provider = provider_fixture()

      valid_attrs = %{
        shortcode: provider.shortcode,
        secrets: %{api_key: "test_value"},
        organization_id: organization_id,
        is_active: true
      }

      assert {:ok, %Credential{} = credential} = Partners.create_credential(valid_attrs)

      assert credential.is_active == true

      # credential with same provider shortcode for the organization should not be allowed
      Partners.disable_credential(
        organization_id,
        provider.shortcode,
        "Multiple credentials found for same shortcode"
      )

      {:ok, credential} =
        Repo.fetch_by(Credential, %{
          organization_id: organization_id,
          provider_id: provider.id
        })

      {:ok, notification} =
        Repo.fetch_by(Notification, %{
          organization_id: organization_id
        })

      assert notification.message ==
               "Disabling shortcode 1. Multiple credentials found for same shortcode"

      assert credential.is_active == false
    end

    test "send_dashboard_report/2 send mail to organization about their chatbot report" do
      organization = Fixtures.organization_fixture()

      assert {:ok, %Organization{} = organization} =
               Partners.update_organization(organization, %{
                 setting: %{report_frequency: "WEEKLY"}
               })

      assert {:ok, %{message: _error}} =
               Partners.send_dashboard_report(organization.id, %{frequency: "WEEKLY"})
    end

    test "credentials should be audited with ExAudit",
         %{organization_id: organization_id} = _attrs do
      provider = provider_fixture()

      valid_attrs = %{
        shortcode: provider.shortcode,
        secrets: %{api_key: "test_audit_value"},
        organization_id: organization_id
      }

      {:ok, credential} = Partners.create_credential(valid_attrs)

      # History should not have secrets in the patch
      [created_history] = Repo.history(credential, skip_organization_id: true)
      assert :secrets not in Map.keys(created_history.patch)
    end
  end

  describe "list_orgs_with_disabled_credential/1" do
    test "returns orgs whose credential is inactive for the given shortcode",
         %{organization_id: organization_id} = _attrs do
      # Bypass Partners.create_credential: it validates that bigquery credentials
      # contain a valid service_account, which is irrelevant to this test.
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, _} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{},
          provider_id: provider.id,
          organization_id: organization_id
        })
        |> Repo.insert()

      Partners.disable_credential(organization_id, "bigquery", "test: permission denied")

      result = Partners.list_orgs_with_disabled_credential("bigquery")
      org_ids = Enum.map(result, & &1.id)

      assert organization_id in org_ids

      entry = Enum.find(result, &(&1.id == organization_id))
      assert %{id: _, name: _, disabled_since: _} = entry
    end

    test "does not include orgs with an active credential",
         %{organization_id: organization_id} = _attrs do
      # Bypass Partners.create_credential: it validates that bigquery credentials
      # contain a valid service_account, which is irrelevant to this test.
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, credential} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{},
          provider_id: provider.id,
          organization_id: organization_id
        })
        |> Repo.insert()

      Credential
      |> where([c], c.id == ^credential.id)
      |> Repo.update_all([set: [is_active: true]], skip_organization_id: true)

      result = Partners.list_orgs_with_disabled_credential("bigquery")
      org_ids = Enum.map(result, & &1.id)

      refute organization_id in org_ids
    end

    test "returns empty list when no orgs have a disabled credential" do
      assert [] == Partners.list_orgs_with_disabled_credential("bigquery")
    end
  end

  describe "enable_credential/2" do
    test "re-enables a disabled bigquery credential and triggers BQ sync",
         %{organization_id: organization_id} do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, _} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{"service_account" => Jason.encode!(%{"project_id" => "test"})},
          provider_id: provider.id,
          organization_id: organization_id,
          is_active: false
        })
        |> Repo.insert()

      with_mock(Glific.BigQuery, [:passthrough],
        sync_schema_with_bigquery: fn _org_id -> {:ok, "Refreshing Bigquery Schema"} end
      ) do
        assert :ok = Partners.enable_credential(organization_id, "bigquery")

        {:ok, credential} =
          Repo.fetch_by(Credential, %{provider_id: provider.id, organization_id: organization_id})

        assert credential.is_active == true
      end
    end

    test "re-disables credential when BQ sync callback fails",
         %{organization_id: organization_id} do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "bigquery"})

      {:ok, _} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{"service_account" => Jason.encode!(%{"project_id" => "test"})},
          provider_id: provider.id,
          organization_id: organization_id,
          is_active: false
        })
        |> Repo.insert()

      with_mock(Glific.BigQuery, [:passthrough],
        sync_schema_with_bigquery: fn _org_id -> {:error, "BQ permission denied"} end
      ) do
        assert :ok = Partners.enable_credential(organization_id, "bigquery")

        {:ok, credential} =
          Repo.fetch_by(Credential, %{provider_id: provider.id, organization_id: organization_id})

        assert credential.is_active == false
      end
    end

    test "returns ok even when GCS callback fails (sync will re-disable on next attempt)",
         %{organization_id: organization_id} do
      {:ok, provider} = Repo.fetch_by(Provider, %{shortcode: "google_cloud_storage"})

      {:ok, _} =
        %Credential{}
        |> Credential.changeset(%{
          secrets: %{},
          provider_id: provider.id,
          organization_id: organization_id,
          is_active: false
        })
        |> Repo.insert()

      with_mock(Glific.GCS, [:passthrough],
        refresh_gcs_setup: fn _org_id -> {:error, "GCS permission denied"} end
      ) do
        assert :ok = Partners.enable_credential(organization_id, "google_cloud_storage")
      end
    end

    test "returns error for an invalid shortcode",
         %{organization_id: organization_id} do
      assert {:error, _} = Partners.enable_credential(organization_id, "nonexistent_provider")
    end
  end

  describe "get_resource_local_path/2" do
    test "downloads to a unique file in the temp dir" do
      Glific.PublicHttpStub.respond(200, "sample data")
      url = "https://example.com/sample.png"

      assert {:ok, first_path} = PartnerAPI.get_resource_local_path(url, "sample")
      assert {:ok, second_path} = PartnerAPI.get_resource_local_path(url, "sample")

      assert Path.dirname(first_path) == Path.expand(System.tmp_dir!())
      assert Path.extname(first_path) == ".png"
      assert File.read!(first_path) == "sample data"
      refute first_path == second_path

      File.rm(first_path)
      File.rm(second_path)
    end

    test "file download to local failed" do
      Req.Test.stub(Glific.PublicHttp, &Req.Test.transport_error(&1, :econnrefused))

      assert {:error, "Could not download the template media" <> _} =
               PartnerAPI.get_resource_local_path("https://example.com/sample.png", "sample")
    end

    test "refuses template media on an internal address" do
      Req.Test.stub(Glific.PublicHttp, fn _conn -> flunk("an internal URL was fetched") end)

      assert {:error, "Could not download the template media" <> _} =
               PartnerAPI.get_resource_local_path(
                 "http://169.254.169.254/latest/meta-data/x.png",
                 "sample"
               )
    end

    test "returns an error and writes no file when the download is not successful" do
      Glific.PublicHttpStub.respond(404, "<Error><Code>NoSuchKey</Code></Error>")

      assert {:error, "Could not download the template media, status 404"} =
               PartnerAPI.get_resource_local_path("https://example.com/sample.png", "no_file")

      assert Path.wildcard(Path.join(System.tmp_dir!(), "template-asset-no_file-*")) == []
    end

    test "follows a redirect to the media" do
      Req.Test.stub(Glific.PublicHttp, fn
        %{host: "example.com", request_path: "/moved.png"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://cdn.example.com/media.png")
          |> Plug.Conn.send_resp(302, "")

        %{host: "cdn.example.com", request_path: "/media.png"} = conn ->
          Plug.Conn.send_resp(conn, 200, "sample data")
      end)

      assert {:ok, path} =
               PartnerAPI.get_resource_local_path("https://example.com/moved.png", "sample")

      assert File.read!(path) == "sample data"
      File.rm(path)
    end

    test "encodes spaces and non-ASCII characters in the url, but not existing escapes" do
      Req.Test.stub(Glific.PublicHttp, fn conn ->
        send(self(), {:requested_url, Plug.Conn.request_url(conn)})
        Plug.Conn.send_resp(conn, 200, "sample data")
      end)

      assert {:ok, path} =
               PartnerAPI.get_resource_local_path(
                 "https://storage.googleapis.com/bucket/outbound/SAAS Admin/अंकित/a%20b.mp4",
                 "sample"
               )

      assert_received {:requested_url,
                       "https://storage.googleapis.com/bucket/outbound/SAAS%20Admin/%E0%A4%85%E0%A4%82%E0%A4%95%E0%A4%BF%E0%A4%A4/a%20b.mp4"}

      File.rm(path)
    end
  end

  describe "test gupshup error handling on applying for template/3" do
    setup do
      Fixtures.set_bsp_partner_tokens()
    end

    test "successfull gupshup error handling for HSM template" do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 400,
            body:
              "{\"message\":\"Template Already exists with same namespace and elementName and languageCode\",\"status\":\"error\"}"
          }
      end)

      assert {:error,
              "Template Already exists with same namespace and elementName and languageCode"} =
               PartnerAPI.apply_for_template(1, %{elementName: "trial"})
    end
  end

  describe "test sucessful response on the api: applying for template/3" do
    setup do
      Fixtures.set_bsp_partner_tokens()
    end

    test "successfull response for applying for HSM template" do
      Tesla.Mock.mock(fn
        %{method: :get} ->
          %Tesla.Env{
            status: 200
          }

        %{method: :post} ->
          %Tesla.Env{
            status: 200,
            body: "{\"message\":\"Success\",\"status\":\"error\"}"
          }
      end)

      assert {:ok, %{"message" => "Success", "status" => "error"}} =
               PartnerAPI.apply_for_template(1, %{elementName: "trial"})
    end
  end

  describe "fetch_partner_token" do
    setup do
      Glific.Caches.remove(0, ["partner_token"])
      on_exit(fn -> Glific.Caches.remove(0, ["partner_token"]) end)
      :ok
    end

    test "successfully fetches and caches the partner token" do
      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{"token" => "test_partner_token_123"})
          }
      end)

      assert {:ok, %{partner_token: "test_partner_token_123"}} = PartnerAPI.fetch_partner_token()

      assert {:ok, "test_partner_token_123"} =
               Glific.Caches.get(0, "partner_token", refresh_cache: false)
    end

    test "returns error when client_secret is nil" do
      original = Application.get_env(:glific, :gupshup_partner_client_secret)
      on_exit(fn -> Application.put_env(:glific, :gupshup_partner_client_secret, original) end)
      Application.put_env(:glific, :gupshup_partner_client_secret, nil)

      assert {:error, "Could not fetch the partner token"} = PartnerAPI.fetch_partner_token()
    end

    test "returns error when client_secret is empty string" do
      original = Application.get_env(:glific, :gupshup_partner_client_secret)
      on_exit(fn -> Application.put_env(:glific, :gupshup_partner_client_secret, original) end)
      Application.put_env(:glific, :gupshup_partner_client_secret, "")

      assert {:error, "Could not fetch the partner token"} = PartnerAPI.fetch_partner_token()
    end

    test "returns error on non-200 HTTP response" do
      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{
            status: 401,
            body: Jason.encode!(%{"message" => "Unauthorized"})
          }
      end)

      assert {:error, "Could not fetch the partner token"} = PartnerAPI.fetch_partner_token()
    end

    test "returns error on HTTP network failure" do
      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          {:error, :econnrefused}
      end)

      assert {:error, "Could not fetch the partner token"} = PartnerAPI.fetch_partner_token()
    end
  end

  describe "Partner.set_subscription/4" do
    setup do
      error = %{
        "status" => "error",
        "message" => "Duplicate component"
      }

      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{
            status: 200,
            body:
              JSON.encode!(%{
                "token" => "token"
              })
          }

        %{method: :post, body: body} ->
          if String.contains?(body, "error-ngrok.app") do
            %Tesla.Env{
              status: 400,
              body: JSON.encode!(error)
            }
          else
            %Tesla.Env{
              status: 200,
              body:
                JSON.encode!(%{
                  "status" => "success",
                  "subscription" => %{
                    "active" => true,
                    "createdOn" => 1_748_489_845_881,
                    "id" => "10380410",
                    "mode" => 1143,
                    "modes" => [
                      "SENT",
                      "DELIVERED",
                      "READ",
                      "OTHERS",
                      "FAILED",
                      "MESSAGE",
                      "ENQUEUED"
                    ],
                    "modifiedOn" => 1_748_489_845_881,
                    "showOnUI" => false,
                    "tag" => "webhook_glific",
                    "url" =>
                      Regex.run(~r/&url=([^&]+?)&version/, body) |> List.last() |> URI.decode(),
                    "version" => 2
                  }
                })
            }
          end

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body:
              Jason.encode!(%{
                partner_app_token: "sk_test_partner_app_token"
              })
          }
      end)

      {:ok, %{error: error}}
    end

    test "enable webhook subscription for an app" do
      org = SeedsDev.seed_organizations()

      {:ok, data} = PartnerAPI.set_subscription(org.id, nil, ["NEW_EVENT"])
      assert %{"status" => "success"} = data
    end

    test "enable webhook subscription for an app, passing callback url" do
      org = SeedsDev.seed_organizations()

      {:ok, data} =
        PartnerAPI.set_subscription(org.id, "https://4bff-116-68-82-101.ngrok-free.app/gupshup")

      assert %{
               "status" => "success",
               "subscription" => %{"url" => "https://4bff-116-68-82-101.ngrok-free.app/gupshup"}
             } = data
    end

    test "set_whatsapp_forms_subscription/1 subscribes the app to form replies over V3" do
      org = SeedsDev.seed_organizations()
      test_pid = self()

      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{status: 200, body: JSON.encode!(%{"token" => "token"})}

        %{method: :post, body: body} ->
          send(test_pid, {:subscription, URI.decode_query(body)})
          %Tesla.Env{status: 200, body: Jason.encode!(%{status: "success"})}

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{partner_app_token: "sk_test_partner_app_token"})
          }
      end)

      assert :ok == PartnerAPI.set_whatsapp_forms_subscription(org.id)

      shortcode = org.shortcode

      assert_received {:subscription,
                       %{
                         "version" => "3",
                         "modes" => "FLOW_MESSAGE",
                         "tag" => "whatsapp_forms_webhook_" <> ^shortcode
                       }}
    end

    test "set_whatsapp_forms_subscription/1 treats an existing subscription as success" do
      org = SeedsDev.seed_organizations()

      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{status: 200, body: JSON.encode!(%{"token" => "token"})}

        %{method: :post} ->
          %Tesla.Env{status: 400, body: "Duplicate component tag"}

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{partner_app_token: "sk_test_partner_app_token"})
          }
      end)

      with_mock Appsignal, [:passthrough], send_error: fn _, _, _ -> nil end do
        assert :ok == PartnerAPI.set_whatsapp_forms_subscription(org.id)
        refute called(Appsignal.send_error(:_, :_, :_))
      end
    end

    test "set_whatsapp_forms_subscription/1 reports a failure to AppSignal" do
      org = SeedsDev.seed_organizations()

      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{status: 200, body: JSON.encode!(%{"token" => "token"})}

        %{method: :post} ->
          %Tesla.Env{status: 400, body: "Invalid mode"}

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{partner_app_token: "sk_test_partner_app_token"})
          }
      end)

      with_mock Appsignal, [:passthrough], send_error: fn _, _, _ -> nil end do
        assert {:error, message} = PartnerAPI.set_whatsapp_forms_subscription(org.id)

        assert message ==
                 "Failed to set the WhatsApp Forms webhook subscription for org #{org.id}: \"Invalid mode\""

        assert called(Appsignal.send_error(:error, message, :_))
      end
    end

    test "set_whatsapp_forms_subscription/1 reports a server error to AppSignal" do
      org = SeedsDev.seed_organizations()

      Tesla.Mock.mock(fn
        %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
          %Tesla.Env{status: 200, body: JSON.encode!(%{"token" => "token"})}

        %{method: :post} ->
          %Tesla.Env{status: 500, body: "Internal Server Error"}

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: Jason.encode!(%{partner_app_token: "sk_test_partner_app_token"})
          }
      end)

      with_mock Appsignal, [:passthrough], send_error: fn _, _, _ -> nil end do
        assert {:error, "Failed to set the WhatsApp Forms webhook subscription for org " <> _} =
                 PartnerAPI.set_whatsapp_forms_subscription(org.id)

        assert called(Appsignal.send_error(:error, :_, :_))
      end
    end

    test "enable webhook subscription for an app, duplicate webhook error", state do
      org = SeedsDev.seed_organizations()

      {:error, %{body: body}} =
        PartnerAPI.set_subscription(org.id, "https://error-ngrok.app/gupshup")

      assert body ==
               JSON.encode!(state.error)
    end
  end

  defp mock_template_pages(page_response) do
    Tesla.Mock.mock(fn
      %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(%{status: "success", data: %{token: "sk_test_partner_token"}})
        }

      %{method: :get, url: url, query: query} ->
        cond do
          String.ends_with?(url, "/token") ->
            %Tesla.Env{
              status: 200,
              body: Jason.encode!(%{token: %{token: "sk_test_partner_app_token"}})
            }

          String.ends_with?(url, "/template/list") ->
            assert query[:pageSize] == 100
            page_response.(query[:pageNo])

          true ->
            raise "Unexpected GET request to: #{url}"
        end
    end)
  end

  defp template_page_response(template_numbers) do
    templates =
      Enum.map(template_numbers, fn number ->
        %{"id" => "template-#{number}", "elementName" => "template_#{number}"}
      end)

    %Tesla.Env{status: 200, body: Jason.encode!(%{status: "success", templates: templates})}
  end

  defp mock_partner_apps(page_response) do
    Tesla.Mock.mock(fn
      %{method: :post, url: "https://partner.gupshup.io/partner/account/login"} ->
        %Tesla.Env{
          status: 200,
          body: Jason.encode!(%{status: "success", data: %{token: "sk_test_partner_token"}})
        }

      %{method: :get, url: "https://partner.gupshup.io/partner/account/api/partnerApps?" <> query} ->
        query
        |> URI.decode_query()
        |> page_response.()
    end)
  end

  defp partner_apps_response(app_names, total_pages) do
    apps = Enum.map(app_names, &%{"name" => &1, "id" => "#{&1}-id"})

    %Tesla.Env{
      status: 200,
      body:
        Jason.encode!(%{
          status: "success",
          partnerAppsList: apps,
          totalPages: total_pages
        })
    }
  end

  describe "gupshup app token" do
    setup %{organization_id: organization_id} do
      organization = Partners.get_organization!(organization_id)
      on_exit(fn -> clear_organization_cache(organization) end)
      {:ok, credential} = gupshup_credential(organization_id)
      %{credential: credential}
    end

    test "put_gupshup_app_token/2 stores the token and keeps the other secrets",
         %{organization_id: organization_id, credential: credential} do
      assert {:ok, updated} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      assert updated.secrets["app_token"] == "stored-app-token"

      assert Map.delete(updated.secrets, "app_token") ==
               Map.delete(credential.secrets, "app_token")

      assert Partners.organization(organization_id).services["bsp"].secrets["app_token"] ==
               "stored-app-token"
    end

    test "put_gupshup_app_token/2 replaces a cached app token",
         %{organization_id: organization_id} do
      on_exit(fn -> Caches.remove(organization_id, ["partner_app_token"]) end)
      Caches.set(organization_id, "partner_app_token", "old-app-token")

      {:ok, _} = Partners.put_gupshup_app_token(organization_id, "new-app-token")

      assert {:ok, %{partner_app_token: "new-app-token"}} =
               PartnerAPI.get_app_token(organization_id)
    end

    test "update_credential/2 keeps the stored app token when the app id is unchanged",
         %{organization_id: organization_id, credential: credential} do
      mock_gupshup_settings(credential.secrets["app_id"], credential.secrets["app_name"])
      {:ok, credential} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      secrets = Map.delete(credential.secrets, "app_token")

      assert {:ok, updated} =
               Partners.update_credential(credential, %{
                 secrets: secrets,
                 organization_id: organization_id
               })

      assert updated.secrets["app_token"] == "stored-app-token"
    end

    test "update_credential/2 drops the stored app token when the app id changes",
         %{organization_id: organization_id, credential: credential} do
      mock_gupshup_settings("new_app_id", credential.secrets["app_name"])
      {:ok, credential} = Partners.put_gupshup_app_token(organization_id, "stored-app-token")

      secrets =
        credential.secrets
        |> Map.delete("app_token")
        |> Map.put("app_id", "new_app_id")

      assert {:ok, updated} =
               Partners.update_credential(credential, %{
                 secrets: secrets,
                 organization_id: organization_id
               })

      refute Map.has_key?(updated.secrets, "app_token")
    end
  end

  defp gupshup_credential(organization_id),
    do: Partners.get_credential(%{organization_id: organization_id, shortcode: "gupshup"})

  # on_exit runs outside the sandbox, so clear the cached organization without touching the DB.
  defp clear_organization_cache(organization) do
    Caches.remove(0, [
      {:organization, organization.id},
      {:organization, organization.shortcode},
      "organization_services"
    ])
  end

  defp mock_gupshup_settings(app_id, app_name) do
    details_url = "https://partner.gupshup.io/partner/app/#{app_id}/details"

    Tesla.Mock.mock(fn
      %{method: :get, url: ^details_url} ->
        {:ok,
         %Tesla.Env{
           status: 200,
           body: Jason.encode!(%{appDetails: %{name: app_name, id: app_id}})
         }}

      _ ->
        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(%{status: "success"})}}
    end)
  end
end
