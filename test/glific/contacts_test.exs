defmodule Glific.ContactsTest do
  alias Glific.Fixtures
  use Glific.DataCase, async: true
  use Oban.Pro.Testing, repo: Glific.Repo

  alias Faker.Phone
  import Mock

  alias Glific.{
    Contacts,
    Contacts.BulkImportWorker,
    Contacts.Contact,
    Contacts.ContactIdentity,
    Contacts.Import,
    Jobs.UserJob,
    Partners,
    Partners.Organization,
    Partners.Saas,
    Profiles,
    Seeds.SeedsDev,
    Settings,
    Settings.Language,
    Users
  }

  setup do
    Tesla.Mock.mock_global(fn
      %{method: :get} ->
        %Tesla.Env{
          status: 200
        }

      %{method: :post} ->
        %Tesla.Env{
          status: 200
        }
    end)

    :ok
  end

  setup do
    default_provider = SeedsDev.seed_providers()
    SeedsDev.seed_organizations(default_provider)
    SeedsDev.seed_groups()
    SeedsDev.seed_users()
    :ok
  end

  defp get_tmp_path(name \\ "fixture.csv") do
    System.tmp_dir!()
    |> Path.join(name)
  end

  defp get_tmp_file(name \\ "fixture.csv") do
    name
    |> get_tmp_path()
    |> File.open!([:write, :utf8])
  end

  describe "contacts" do
    @valid_attrs %{
      name: "some name",
      optin_time: ~U[2010-04-17 14:00:00Z],
      optin_status: false,
      optout_time: nil,
      phone: "some phone",
      status: :valid,
      bsp_status: :hsm,
      language_id: 1,
      fields: %{}
    }
    @valid_attrs_1 %{
      name: "some name 1",
      optin_time: nil,
      optin_status: false,
      optout_time: nil,
      phone: "some phone 1",
      status: :invalid,
      bsp_status: :none,
      fields: %{}
    }
    @valid_attrs_2 %{
      name: "some name 2",
      optin_time: ~U[2010-04-17 14:00:00Z],
      optin_status: true,
      optout_time: nil,
      phone: "some phone 2",
      status: :valid,
      bsp_status: :hsm,
      fields: %{}
    }
    @valid_attrs_3 %{
      name: "some name 3",
      optin_time: DateTime.utc_now(),
      optin_status: true,
      optout_time: nil,
      phone: "some phone 3",
      status: :invalid,
      bsp_status: :session_and_hsm,
      fields: %{}
    }
    @valid_attrs_4 %{
      name: "some name 3",
      optin_time: DateTime.utc_now(),
      optin_status: true,
      optout_time: nil,
      phone: "919917443992",
      status: :invalid,
      bsp_status: :session_and_hsm,
      fields: %{}
    }
    @valid_attrs_5 %{
      name: "some name 3",
      optin_time: ~U[2011-05-18 15:01:01Z],
      optin_status: true,
      optout_time: nil,
      phone: "919917443992",
      status: :invalid,
      bsp_status: :session_and_hsm,
      fields: %{}
    }
    @valid_attrs_to_test_order_1 %{
      name: "aaaa name",
      optin_time: nil,
      optin_status: false,
      optout_time: nil,
      phone: "some phone 4",
      status: :valid,
      bsp_status: :none,
      fields: %{}
    }
    @valid_attrs_to_test_order_2 %{
      name: "zzzz name",
      optin_time: nil,
      optin_status: false,
      optout_time: nil,
      phone: "some phone 5",
      status: :valid,
      bsp_status: :none,
      fields: %{}
    }
    @update_attrs %{
      name: "some updated name",
      optin_time: ~U[2011-05-18 15:01:01Z],
      optin_status: true,
      optout_time: nil,
      phone: "some updated phone",
      status: :invalid,
      bsp_status: :hsm,
      fields: %{}
    }
    @invalid_attrs %{
      name: nil,
      optin_time: nil,
      optin_status: false,
      optout_time: nil,
      phone: nil,
      status: nil,
      bsp_status: nil,
      fields: %{}
    }

    @invalid_field_attrs %{
      name: "name 3",
      optin_time: ~U[2011-05-18 15:01:01Z],
      optin_status: true,
      optout_time: nil,
      phone: "some updated phonenum",
      status: :invalid,
      bsp_status: :hsm,
      fields: %{label: "label", name: "", inserted_at: ""}
    }

    @optin_date "2021-03-09 12:34:25"

    def contact_fixture(attrs) do
      {:ok, contact} =
        attrs
        |> Enum.into(@valid_attrs)
        |> Contacts.create_contact()

      contact
    end

    defp close_session(contact) do
      Repo.update_all(from(c in Contact, where: c.id == ^contact.id), set: [bsp_status: :hsm])
    end

    defp whatsapp_bsp_status(contact) do
      ContactIdentity
      |> where([i], i.contact_id == ^contact.id and i.channel == :whatsapp)
      |> select([i], i.bsp_status)
      |> Repo.all()
    end

    test "list_contacts/1 returns all contacts", %{organization_id: _organization_id} = attrs do
      contacts_count = Contacts.count_contacts(%{filter: attrs})

      _contact = contact_fixture(attrs)
      assert length(Contacts.list_contacts(%{filter: attrs})) == contacts_count + 1
    end

    test "list_contacts/1 should remove blocked contacts unless filtered by status",
         %{organization_id: _organization_id} = attrs do
      contacts_count = Contacts.count_contacts(%{filter: attrs})

      _contact = contact_fixture(attrs |> Map.merge(%{status: :blocked}))
      assert length(Contacts.list_contacts(%{filter: attrs})) == contacts_count
    end

    test "count_contacts/0 returns count of all contacts",
         %{organization_id: _organization_id} = attrs do
      contacts_count = Contacts.count_contacts(%{filter: attrs})

      _ = contact_fixture(attrs)
      assert Contacts.count_contacts(%{filter: attrs}) == contacts_count + 1

      assert Contacts.count_contacts(%{filter: Map.merge(attrs, %{name: "some name"})}) == 1
    end

    test "get_contact!/1 returns the contact with given id",
         %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)
      assert Contacts.get_contact!(contact.id) == contact
    end

    test "get_contact/1 returns the contact with given id and nil if does not exist",
         %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)
      assert Contacts.get_contact(contact.id) == contact

      assert Contacts.get_contact(1_234_567) == nil
    end

    test "create_contact/1 with valid data creates a contact",
         %{organization_id: _organization_id} = attrs do
      attrs = Map.merge(attrs, @valid_attrs)
      assert {:ok, %Contact{} = contact} = Contacts.create_contact(attrs)
      assert contact.name == "some name"
      assert contact.optin_time == ~U[2010-04-17 14:00:00Z]
      assert contact.optout_time == nil
      assert contact.phone == "some phone"
      assert contact.status == :valid
      assert contact.bsp_status == :hsm

      # Contact should be created with organization's default language
      {:ok, organization} = Repo.fetch_by(Organization, %{name: "Glific"})

      assert contact.language_id == organization.default_language_id
    end

    test "create_contact/1 with language id creates a contact",
         %{organization_id: _organization_id} = attrs do
      {:ok, language} = Repo.fetch_by(Language, %{locale: "hi"})

      attrs =
        attrs
        |> Map.merge(@valid_attrs)
        |> Map.merge(%{language_id: language.id})

      assert {:ok, %Contact{} = contact} = Contacts.create_contact(attrs)
      assert contact.name == "some name"
      assert contact.optin_time == ~U[2010-04-17 14:00:00Z]
      assert contact.optout_time == nil
      assert contact.phone == "some phone"
      assert contact.status == :valid
      assert contact.bsp_status == :hsm
      assert contact.language_id == language.id
    end

    test "create_contact/1 with invalid data returns error changeset",
         %{organization_id: _organization_id} = attrs do
      attrs = Map.merge(attrs, @invalid_attrs)
      assert {:error, %Ecto.Changeset{}} = Contacts.create_contact(attrs)
    end

    test "create_contact/1 with fields should be nested map returns error changeset",
         %{organization_id: _organization_id} = attrs do
      attrs = Map.merge(attrs, @invalid_field_attrs)

      assert {:error,
              %Ecto.Changeset{
                errors: [
                  fields: {"value should be a map", []}
                ]
              }} = Contacts.create_contact(attrs)
    end

    test "create_contact/1 with invalid dateString in field map returns error changeset",
         %{organization_id: _organization_id} = attrs do
      invalid_time_attrs =
        Map.put(@invalid_field_attrs, :fields, %{
          "name" => %{
            label: "label",
            name: "name",
            inserted_at: "2024-10-03"
          }
        })

      attrs = Map.merge(attrs, invalid_time_attrs)

      assert {:error,
              %Ecto.Changeset{
                errors: [
                  fields: {"Expected value of inserted_at to be of type DateTime.t()", []}
                ]
              }} = Contacts.create_contact(attrs)
    end

    test "create_contact/1 with valid dateString in field map",
         %{organization_id: _organization_id} = attrs do
      valid_time_attrs =
        Map.put(@invalid_field_attrs, :fields, %{
          "name" => %{
            label: "label",
            name: "",
            inserted_at: ~U[2024-04-05 06:51:07.544495Z]
          }
        })

      attrs = Map.merge(attrs, valid_time_attrs)
      assert {:ok, _} = Contacts.create_contact(attrs)
    end

    test "create_contact/1 with value can be any type",
         %{organization_id: _organization_id} = attrs do
      valid_time_attrs =
        Map.put(@invalid_field_attrs, :fields, %{
          completed_activities_count: %{
            type: "string",
            label: "completed_activities_count",
            value: 4,
            inserted_at: ~U[2024-02-20T06:51:15.135762Z]
          },
          activity_optin_nudge_counter: %{
            type: "string",
            label: "activity_optin_nudge_counter",
            value: "0",
            inserted_at: ~U[2024-02-20T06:50:26.600354Z]
          },
          last_question_correct_answer: %{
            type: "string",
            label: "last_question_correct_answer",
            value: "Option B",
            inserted_at: ~U[2024-02-20T06:52:11.169209Z]
          },
          post_access_check_no_counter: %{
            type: "string",
            label: "post_access_check_no_counter",
            value: "1",
            inserted_at: ~U[2024-02-20T06:50:53.193069Z]
          },
          reach_submission_query_limit: %{
            type: "string",
            label: "reach_submission_query_limit",
            value: "0",
            inserted_at: ~U[2024-02-20T06:50:45.732518Z]
          },
          last_question_option_selected: %{
            type: "string",
            label: "Last_question_option_selected",
            value: "Option C",
            inserted_at: ~U[2024-02-20T06:52:11.044345Z]
          }
        })

      attrs = Map.merge(attrs, valid_time_attrs)

      assert {:ok, _} = Contacts.create_contact(attrs)
    end

    test "create_contact/1 with empty field map",
         %{organization_id: _organization_id} = attrs do
      valid_time_attrs =
        Map.put(@invalid_field_attrs, :fields, %{})

      attrs = Map.merge(attrs, valid_time_attrs)

      assert {:ok, _} = Contacts.create_contact(attrs)
    end

    test "perform/1 should work properly while importing contacts in chunks" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      [organization | _] = Partners.list_organizations()

      contacts = [
        %{
          "collection" => "collection",
          "contact_fields" => %{"collection" => "collection", "name" => "test"},
          "delete" => "0",
          "language_id" => 1,
          "name" => "test",
          "organization_id" => organization.id,
          "phone" => "9989329297"
        }
      ]

      user_job_attrs = %{
        status: "pending",
        type: "contact_import",
        total_tasks: 0,
        tasks_done: 0,
        organization_id: organization.id,
        errors: %{}
      }

      user_job = UserJob.create_user_job(user_job_attrs)

      params = %{
        "organization_id" => organization.id,
        "user" => %{
          "roles" => Enum.map(user.roles, &Atom.to_string/1),
          "upload_contacts" => true
        },
        "type" => "import_contact"
      }

      job_args = %{
        "contacts" => contacts,
        "params" => params,
        "user_job_id" => user_job.id,
        "organization_id" => organization.id
      }

      assert :ok == BulkImportWorker.perform(%Oban.Job{args: job_args})
    end

    test "import_contact/3 raises an exception if more than one keyword argument provided" do
      assert_raise RuntimeError, fn ->
        Import.import_contacts(999, "admin",
          file_path: "file_path",
          url: ""
        )
      end
    end

    test "maybe_update_contact/1  with valid data updates the contact",
         %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)

      update_attrs = %{
        name: "some updated name",
        optin_time: ~U[2011-05-18 15:01:01Z],
        optin_status: true,
        optout_time: nil,
        phone: contact.phone,
        status: :invalid,
        bsp_status: :hsm,
        fields: %{}
      }

      assert {:ok, %Contact{} = contact} = Contacts.maybe_update_contact(update_attrs)
      assert contact.name == "some updated name"
      assert contact.optin_time == ~U[2011-05-18 15:01:01Z]
      assert contact.optout_time == nil
      assert contact.status == :invalid
      assert contact.bsp_status == :hsm
    end

    test "maybe_update_contact/1 with invalid phone number which is not in DB",
         %{organization_id: _organization_id} = attrs do
      contact_fixture(attrs)

      {:error, error} = Contacts.maybe_update_contact(@update_attrs)
      assert error == "Contact some updated phone was not found and hence not added"
    end

    test "maybe_update_contact/1 with a nil input" do
      {:error, error} = Contacts.maybe_update_contact(%{phone: nil})
      assert error == "Phone number is missing"
    end

    test "import_contact/3 with valid data from file inserts new contacts in the database" do
      file = get_tmp_file()

      [
        ~w(name phone Language opt_in collection),
        ["test", "+919989329297", "english", @optin_date, "collection"]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "test"}})

      assert count == 1
    end

    test "import_contact/3 does not insert contacts without country code prefix" do
      file = get_tmp_file()

      [
        ~w(name phone Language opt_in collection),
        ["test", "9989329297", "english", @optin_date, "collection"]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "9989329297"}})

      assert count == 0
    end

    test "import_contact/3 folds a phone listed twice in the same csv into one contact" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])
      [organization | _] = Partners.list_organizations()

      data =
        "name,phone,language,city,age\n" <>
          "dup_one,+919989329293,english,Pune,30\n" <>
          "dup_two,+919989329293,english,Mumbai,\n"

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      assert Contacts.count_contacts(%{filter: %{phone: "919989329293"}}) == 1

      {:ok, contact} = Repo.fetch_by(Contact, %{phone: "919989329293"})

      assert get_in(contact.fields, ["city", "value"]) == "Mumbai"
      assert get_in(contact.fields, ["age", "value"]) == "30"
    end

    test "import_contact/3 merges new contact fields into the existing ones" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])
      [organization | _] = Partners.list_organizations()

      import_data = fn data ->
        Import.import_contacts(
          organization.id,
          %{user: user, collection: "collection", type: :import_contact},
          data: data
        )

        Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)
      end

      import_data.("name,phone,language,city,age\nfield_merge,+919989329299,english,Pune,30\n")

      import_data.("name,phone,language,age,state\nfield_merge,+919989329299,english,31,MH\n")

      {:ok, contact} = Repo.fetch_by(Contact, %{phone: "919989329299"})

      assert get_in(contact.fields, ["city", "value"]) == "Pune"
      assert get_in(contact.fields, ["age", "value"]) == "31"
      assert get_in(contact.fields, ["state", "value"]) == "MH"
    end

    test "import_contact/3 does not erase an existing field when the csv cell is blank" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])
      [organization | _] = Partners.list_organizations()

      import_data = fn data ->
        Import.import_contacts(
          organization.id,
          %{user: user, collection: "collection", type: :import_contact},
          data: data
        )

        Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)
      end

      import_data.("name,phone,language,city\nblank_field,+919989329298,english,Pune\n")
      import_data.("name,phone,language,city\nblank_field,+919989329298,english,\n")

      {:ok, contact} = Repo.fetch_by(Contact, %{phone: "919989329298"})

      assert get_in(contact.fields, ["city", "value"]) == "Pune"
    end

    test "import_contact/3 with valid data from string inserts new contacts in the database" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data =
        "name,phone,Language,opt_in\ncontact_test,+919989329297,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "919989329297"}})

      assert count == 1
    end

    test "import_contact/3 with valid data from string inserts new contacts in the database with the current date and time in his optin_time value" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data =
        "name,phone,Language\ncontact_test,+919989329297,english\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "919989329297"}})

      {:ok, contact} = Repo.fetch_by(Contact, phone: "919989329297")

      current_date = NaiveDateTime.utc_now()
      assert NaiveDateTime.diff(contact.optin_time, current_date) in -5..5

      assert count == 1
    end

    test "import_contact/3 with valid data from URL inserts new contacts in the database" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])

      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: "name,phone,Language,opt_in\ntest,+919876543210,english,2021-03-09 12:34:25\n"
          }
      end)

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        url: "http://www.bar.com/foo.csv"
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "test"}})

      assert count == 1
    end

    test "import_contact/3 can creates the contact in the db if upload contacts is enabled" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      user =
        user
        |> Map.put(:roles, [:staff])
        |> Map.put(:upload_contacts, true)

      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body: "name,phone,Language,opt_in\ntest,+919876543210,english,2021-03-09 12:34:25\n"
          }
      end)

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        url: "http://www.bar.com/foo.csv"
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "test"}})

      assert count == 1
    end

    test "import_contact/3 with valid data from file updates existing contacts in the database",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      file = get_tmp_file()
      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))

      [
        ~w(name phone Language opt_in collection),
        ["updated", "#{contact.phone}", "english", @optin_date, "collection"]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(organization.id, %{user: user, type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "updated", phone: contact.phone}})

      assert count == 1
    end

    test "import_contact/3 with valid data from string updates existing contacts in the database",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))

      data =
        "name,phone,Language,opt_in,collection\nupdated,#{contact.phone},english,2021-03-09 12:34:25,collection\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(organization.id, %{user: user, type: :import_contact}, data: data)
      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "updated", phone: contact.phone}})

      assert count == 1
    end

    test "import_contact/3 with valid data from string updates existing contacts in the database without changing the optin_time for the contact",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_5))

      data =
        "name,phone,Language,collection\nupdated,#{contact.phone},english,collection\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(organization.id, %{user: user, type: :import_contact}, data: data)
      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "updated", phone: contact.phone}})

      {:ok, contact} = Repo.fetch_by(Contact, name: "updated")

      assert contact.optin_time == ~U[2011-05-18 15:01:01Z]

      assert count == 1
    end

    test "import_contact/3 with valid data from URL updates existing contacts in the database",
         attrs do
      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))

      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }

        %{method: :get} ->
          %Tesla.Env{
            status: 200,
            body:
              "name,phone,Language,opt_in,collection\nupdated,#{contact.phone},english,2021-03-09 12:34:25,collection\n"
          }
      end)

      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(organization.id, %{user: user, type: :import_contact},
        url: "http://www.bar.com/foo.csv"
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{name: "updated", phone: contact.phone}})

      assert count == 1
    end

    test "import_contact/3 deletes contacts when delete=1 column is present", attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      file = get_tmp_file()
      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])

      [
        ~w(name phone Language opt_in delete),
        ["updated", "#{contact.phone}", "english", @optin_date, 1]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: contact.phone}})

      assert count == 0
    end

    test "import_contact/3 deletes contacts when delete=1 column is present and if permission is not given",
         attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      file = get_tmp_file()
      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      [
        ~w(name phone Language opt_in delete collection),
        ["updated", "#{contact.phone}", "english", @optin_date, 1, "collection"]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()

      {:ok, _} =
        Import.import_contacts(
          organization.id,
          %{user: user, collection: "collection", type: :import_contact},
          file_path: get_tmp_path()
        )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(
                 queue: :contact_import_bulk,
                 with_scheduled: true,
                 with_safety: false
               )

      count = Contacts.count_contacts(%{filter: %{phone: contact.phone}})

      assert count == 1
    end

    test "import_contact/3 ignores delete if the contact already deleted", attrs do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      file = get_tmp_file()
      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])
      Contacts.delete_contact(contact)

      [
        ~w(name phone Language opt_in delete),
        ["updated", "#{contact.phone}", "english", @optin_date, 1]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: contact.phone}})

      assert count == 0
    end

    test "import_contact/3 does not call glific opt_in api if column empty" do
      Tesla.Mock.mock(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      with_mocks([
        {
          Contacts,
          [:passthrough],
          [optin_contact: fn _url -> {:ok, %{token: "0xFAKETOKEN_Q="}} end]
        }
      ]) do
        file = get_tmp_file()

        [~w(name phone Language opt_in)]
        |> Enum.concat([["updated", "9989329297", "english", ""]])
        |> CSV.encode()
        |> Enum.each(&IO.write(file, &1))

        [organization | _] = Partners.list_organizations()

        {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
        user = Map.put(user, :roles, [:glific_admin])

        Import.import_contacts(
          organization.id,
          %{user: user, collection: "collection", type: :import_contact},
          file_path: get_tmp_path()
        )

        assert_enqueued(worker: BulkImportWorker, prefix: "global")

        assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
                 Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

        assert_not_called(Contacts.optin_contact())
      end
    end

    test "import_contact/3 with invalid organization id returns an error" do
      Tesla.Mock.mock_global(fn
        %{method: :post} ->
          %Tesla.Env{
            status: 200
          }
      end)

      file = get_tmp_file()

      [~w(name phone Language opt_in), ["test", "9989329297", "english", @optin_date]]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})

      assert {:error, _} =
               Import.import_contacts(
                 999,
                 %{user: user, collection: "collection", type: :import_contact},
                 file_path: get_tmp_path()
               )
    end

    test "get_contact_upload_report/2 returns the correct report when the job is successful" do
      [organization | _] = Partners.list_organizations()

      user_job_attrs = %{
        status: "success",
        type: "contact_import",
        total_tasks: 5,
        tasks_done: 5,
        organization_id: organization.id,
        errors: %{
          "errors" => %{"9989329297" => "duplicate", "9989123456" => "invalid"}
        },
        all_tasks_created: true
      }

      user_job = UserJob.create_user_job(user_job_attrs)

      params = %{user_job_id: user_job.id}

      assert {:ok, %{csv_rows: csv_rows}} =
               Import.get_contact_upload_report(organization.id, params)

      assert csv_rows == "Phone,Status\r\n9989123456,invalid\r\n9989329297,duplicate"
    end

    test "get_contact_upload_report/2 returns an error message when the job is in progress" do
      [organization | _] = Partners.list_organizations()

      user_job_attrs = %{
        status: "pending",
        type: "contact_import",
        total_tasks: 5,
        tasks_done: 3,
        organization_id: organization.id,
        errors: %{},
        all_tasks_created: false
      }

      user_job = UserJob.create_user_job(user_job_attrs)
      params = %{user_job_id: user_job.id}

      assert {:ok, %{error: error_message}} =
               Import.get_contact_upload_report(organization.id, params)

      assert error_message == "Contact upload is in progress"
    end

    test "get_contact_upload_report/2 returns an error message when the job does not exist" do
      [organization | _] = Partners.list_organizations()

      params = %{user_job_id: -1}

      assert {:ok, %{error: error_message}} =
               Import.get_contact_upload_report(organization.id, params)

      assert error_message == "Contact upload report doesn't exist"
    end

    test "get_contact_upload_report/2 returns the correct report when there are no errors" do
      [organization | _] = Partners.list_organizations()

      user_job_attrs = %{
        status: "success",
        type: "contact_import",
        total_tasks: 5,
        tasks_done: 5,
        organization_id: organization.id,
        errors: %{},
        all_tasks_created: true
      }

      user_job = UserJob.create_user_job(user_job_attrs)

      params = %{user_job_id: user_job.id}

      assert {:ok, %{csv_rows: csv_rows}} =
               Import.get_contact_upload_report(organization.id, params)

      assert csv_rows == "Phone,Status"
    end

    test "update_contact/2 with valid data updates the contact",
         %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)
      assert {:ok, %Contact{} = contact} = Contacts.update_contact(contact, @update_attrs)
      assert contact.name == "some updated name"
      assert contact.optin_time == ~U[2011-05-18 15:01:01Z]
      assert contact.optout_time == nil
      assert contact.phone == "some updated phone"
      assert contact.status == :invalid
      assert contact.bsp_status == :hsm
    end

    test "update_contact/2 with invalid data returns error changeset",
         %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)
      assert {:error, %Ecto.Changeset{}} = Contacts.update_contact(contact, @invalid_attrs)
      assert contact == Contacts.get_contact!(contact.id)
    end

    test "delete_contact/1 deletes the contact", %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)
      assert {:ok, %Contact{}} = Contacts.delete_contact(contact)
      assert_raise Ecto.NoResultsError, fn -> Contacts.get_contact!(contact.id) end
    end

    test "delete_contact/1 does not deletes the contact when contact is organization contact",
         %{organization_id: organization_id} = _attrs do
      org = Partners.organization(organization_id)
      assert {:error, error} = Contacts.delete_contact(org.contact)
      assert error == "Sorry, this is your chatbot number and hence cannot be deleted."
    end

    test "delete_contact/1 raises error when does not have permission" do
      admin_user = Repo.get_current_user()

      with {:ok, user} <- Repo.fetch_by(Users.User, %{name: "NGO Staff"}),
           {:ok, restricted_user} <- Users.update_user(user, %{is_restricted: true}) do
        Repo.put_current_user(restricted_user)
      end

      {:ok, contact} = Repo.fetch_by(Contacts.Contact, %{name: "SaaS Admin"})

      assert_raise RuntimeError, fn ->
        Contacts.delete_contact(contact)
      end

      # restore state
      Repo.put_current_user(admin_user)
    end

    test "change_contact/1 returns a contact changeset",
         %{organization_id: _organization_id} = attrs do
      contact = contact_fixture(attrs)
      assert %Ecto.Changeset{} = Contacts.change_contact(contact)
    end

    test "list_contacts/1 with multiple contacts", %{organization_id: _organization_id} = attrs do
      contacts_count = Contacts.count_contacts(%{filter: attrs})

      _c0 = contact_fixture(Map.merge(attrs, @valid_attrs))
      _c1 = contact_fixture(Map.merge(attrs, @valid_attrs_1))
      _c2 = contact_fixture(Map.merge(attrs, @valid_attrs_2))
      _c3 = contact_fixture(Map.merge(attrs, @valid_attrs_3))

      assert length(Contacts.list_contacts(%{filter: attrs})) == contacts_count + 4
    end

    test "list_contacts/1 with multiple contacts sorted",
         %{organization_id: _organization_id} = attrs do
      contacts_count = Contacts.count_contacts(%{filter: attrs})

      c0 = contact_fixture(Map.merge(attrs, @valid_attrs_to_test_order_1))
      c1 = contact_fixture(Map.merge(attrs, @valid_attrs_to_test_order_2))

      assert length(Contacts.list_contacts(%{filter: attrs})) == contacts_count + 2

      [ordered_c0 | _] = Contacts.list_contacts(%{opts: %{order: :asc}, filter: attrs})
      assert c0 == ordered_c0

      [ordered_c1 | _] = Contacts.list_contacts(%{opts: %{order: :desc}, filter: attrs})
      assert c1 == ordered_c1
    end

    test "list_contacts/1 with multiple contacts filtered",
         %{organization_id: _organization_id} = attrs do
      c0 = contact_fixture(Map.merge(attrs, @valid_attrs))
      c1 = contact_fixture(Map.merge(attrs, @valid_attrs_1))
      c2 = contact_fixture(Map.merge(attrs, @valid_attrs_2))
      c3 = contact_fixture(Map.merge(attrs, @valid_attrs_3))

      cs =
        Contacts.list_contacts(%{
          opts: %{order: :asc},
          filter: Map.merge(attrs, %{phone: "some phone 3"})
        })

      assert cs == [c3]

      cs = Contacts.list_contacts(%{filter: Map.merge(attrs, %{phone: "some phone"})})
      assert length(cs) == 4

      cs =
        Contacts.list_contacts(%{
          opts: %{order: :asc},
          filter: Map.merge(attrs, %{name: "some name 1"})
        })

      assert cs == [c1]

      cs =
        Contacts.list_contacts(%{
          opts: %{order: :asc},
          filter: Map.merge(attrs, %{status: :valid, bsp_status: :hsm})
        })

      assert cs == [c0, c2]
    end

    test "upsert contacts", %{organization_id: organization_id} = attrs do
      c0 = contact_fixture(Map.merge(attrs, @valid_attrs))

      # check if the defualt language is set
      assert Partners.organization_language_id(organization_id) == c0.language_id

      {:ok, contact} =
        Contacts.upsert(%{
          phone: c0.phone,
          name: c0.name,
          organization_id: organization_id
        })

      assert contact.id == c0.id
    end

    test "ensure that upsert contacts overrides the language id",
         %{organization_id: organization_id} = attrs do
      c0 = contact_fixture(Map.merge(attrs, @valid_attrs))

      org_language_id = Partners.organization_language_id(organization_id)

      language =
        Settings.list_languages()
        |> Enum.find(fn ln -> ln.id != org_language_id end)

      {:ok, contact} =
        Contacts.upsert(%{
          phone: c0.phone,
          name: c0.name,
          language_id: language.id,
          organization_id: organization_id
        })

      assert contact.language_id == language.id
    end

    test "ensure that creating contacts with same name/phone give an error",
         %{organization_id: _organization_id} = attrs do
      contact_fixture(Map.merge(attrs, @valid_attrs))
      assert {:error, %Ecto.Changeset{}} = Contacts.create_contact(Map.merge(attrs, @valid_attrs))
    end

    test "ensure that contact returns the valid state for sending the message",
         %{organization_id: _organization_id} = attrs do
      contact =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              bsp_status: :session_and_hsm,
              last_message_at: DateTime.utc_now() |> DateTime.truncate(:second)
            }
          )
        )

      contact2 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :none,
              last_message_at: DateTime.utc_now() |> DateTime.truncate(:second)
            }
          )
        )

      contact3 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :none,
              last_message_at: Timex.shift(DateTime.utc_now(), days: -2)
            }
          )
        )

      opted_out_contact =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :hsm,
              optout_time: DateTime.utc_now(),
              last_message_at: Timex.shift(DateTime.utc_now(), days: -2)
            }
          )
        )

      assert {:ok, _} = Contacts.can_send_message_to?(contact)
      assert {:error, _} = Contacts.can_send_message_to?(contact2)
      assert {:error, _} = Contacts.can_send_message_to?(contact3)

      assert {:ok, _} =
               Contacts.can_send_message_to?(opted_out_contact, true, %{is_optin_flow: true})

      assert {:error, _} =
               Contacts.can_send_message_to?(opted_out_contact, false, %{is_optin_flow: true})
    end

    test "ensure that contact returns the valid state for sending the hsm message",
         %{organization_id: _organization_id} = attrs do
      contact1 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :none
            }
          )
        )

      # When contact opts in, optout_time should be set to nil
      contact2 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :session_and_hsm,
              optin_time: DateTime.utc_now(),
              optin_status: true,
              optout_time: nil
            }
          )
        )

      contact3 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :session_and_hsm,
              optin_time: nil,
              optin_status: false
            }
          )
        )

      contact4 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :session_and_hsm,
              optin_time: nil,
              optin_status: false,
              optout_time: DateTime.utc_now()
            }
          )
        )

      contact5 =
        contact_fixture(
          Map.merge(
            attrs,
            %{
              phone: Phone.EnUs.phone(),
              bsp_status: :session,
              optin_time: DateTime.utc_now(),
              optin_status: true,
              optout_time: nil
            }
          )
        )

      assert {:error, _} = Contacts.can_send_message_to?(contact1, true)
      assert {:ok, _} = Contacts.can_send_message_to?(contact2, true)
      assert {:error, _} = Contacts.can_send_message_to?(contact3, true)
      assert {:error, _} = Contacts.can_send_message_to?(contact4, true)

      # :session bsp_status should also allow HSM messages so the BSP can deliver
      # the template within the open session window (buttons/media preserved).
      assert {:ok, _} = Contacts.can_send_message_to?(contact5, true)
      assert {:ok, _} = Contacts.can_send_message_to?(contact5, true, %{is_optin_flow: true})
    end

    test "contact_opted_in/2 will setup the contact as valid contact for message",
         %{organization_id: organization_id} = attrs do
      contact = contact_fixture(%{organization_id: organization_id, status: :invalid})

      optin_time = DateTime.utc_now()
      message_id = Ecto.UUID.generate()

      Contacts.contact_opted_in(:whatsapp, contact.phone, %{organization_id: organization_id},
        utc_time: optin_time,
        method: "Testing",
        message_id: message_id
      )

      [history | _tail] =
        Contacts.list_contact_history(
          Map.merge(attrs, %{filter: %{contact_id: contact.id, event_type: "contact_opted_in"}})
        )

      assert history.event_meta["method"] == "Testing"
      assert history.event_meta["optin_message_id"] == message_id

      {:ok, contact} =
        Repo.fetch_by(
          Contact,
          %{phone: contact.phone, organization_id: organization_id}
        )

      assert contact.status == :valid
      assert contact.optin_time != nil
      assert contact.optout_time == nil

      # if the contact is blocked he want be able to optin again
      Contacts.update_contact(contact, %{status: :blocked})
      Contacts.contact_opted_in(:whatsapp, contact.phone, %{organization_id: organization_id})

      {:ok, contact} =
        Repo.fetch_by(
          Contact,
          %{phone: contact.phone, organization_id: organization_id}
        )

      assert contact.status == :blocked
    end

    test "contact_opted_out/2 will setup the contact as valid contact for message",
         %{organization_id: organization_id} = attrs do
      contact = contact_fixture(%{organization_id: organization_id, status: :valid})

      Contacts.contact_opted_out(
        :whatsapp,
        contact.phone,
        organization_id,
        DateTime.utc_now(),
        "OptedoutTesting"
      )

      {:ok, contact} =
        Repo.fetch_by(
          Contact,
          %{phone: contact.phone, organization_id: organization_id}
        )

      assert contact.status == :invalid
      assert contact.optout_time != nil

      [history | _tail] =
        Contacts.list_contact_history(
          Map.merge(attrs, %{filter: %{contact_id: contact.id, event_type: "contact_opted_out"}})
        )

      assert history.event_meta["method"] == "OptedoutTesting"

      assert Contacts.contact_opted_out(
               :whatsapp,
               "8910928313",
               organization_id,
               DateTime.utc_now()
             ) ==
               :error
    end

    test "maybe_create_contact/1 will update contact name", %{organization_id: organization_id} do
      contact = contact_fixture(%{organization_id: organization_id, status: :valid})
      sender = %{name: "demo phone 2", organization_id: 1, phone: contact.phone}
      Contacts.maybe_create_contact(sender)
      contact = Contacts.get_contact!(contact.id)
      assert "demo phone 2" == contact.name
    end

    test "set_session_status/2 will set provider status of not opted in contact",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :none,
          optin_time: nil,
          optin_status: false
        })

      {:ok, contact} = Contacts.set_session_status(contact, :session)
      assert contact.bsp_status == :session
    end

    test "set_session_status/2 will set provider status opted in contact",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :none,
          optin_time: DateTime.utc_now(),
          optin_status: true
        })

      {:ok, contact} = Contacts.set_session_status(contact, :session)
      assert contact.bsp_status == :session_and_hsm
    end

    test "update_contact_status should update the provider status",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :session_and_hsm,
          optin_time: Timex.shift(DateTime.utc_now(), hours: -25),
          optin_status: true,
          last_message_at: Timex.shift(DateTime.utc_now(), hours: -24)
        })

      Contacts.update_contact_status(organization_id, nil)

      updated_contact = Contacts.get_contact!(contact.id)
      assert updated_contact.bsp_status == :hsm
    end

    test "update_contact_status closes only expired sessions and mirrors them to the identity",
         %{organization_id: organization_id} do
      expired_at = Timex.shift(DateTime.utc_now(), hours: -25)

      not_opted_in =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :session,
          optin_time: nil,
          optin_status: false,
          last_message_at: expired_at
        })

      opted_in =
        contact_fixture(%{
          organization_id: organization_id,
          phone: Phone.EnUs.phone(),
          bsp_status: :session_and_hsm,
          optin_time: expired_at,
          optin_status: true,
          last_message_at: expired_at
        })

      active =
        contact_fixture(%{
          organization_id: organization_id,
          phone: Phone.EnUs.phone(),
          bsp_status: :session_and_hsm,
          optin_time: expired_at,
          optin_status: true,
          last_message_at: DateTime.utc_now()
        })

      Contacts.update_contact_status(organization_id, nil)

      assert Contacts.get_contact!(not_opted_in.id).bsp_status == :none
      assert Contacts.get_contact!(opted_in.id).bsp_status == :hsm
      assert Contacts.get_contact!(active.id).bsp_status == :session_and_hsm
      assert whatsapp_bsp_status(not_opted_in) == [:none]
      assert whatsapp_bsp_status(opted_in) == [:hsm]
    end

    test "update_contact_status reopens a session closed just after an inbound message",
         %{organization_id: organization_id} do
      now = DateTime.utc_now()
      just_now = Timex.shift(now, minutes: -2)

      closed =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :hsm,
          optin_time: Timex.shift(now, hours: -2),
          optin_status: true,
          last_message_at: just_now
        })

      # a BSP opt-out carries Gupshup's timestamp, which can be earlier than our message insert
      opted_out =
        contact_fixture(%{
          organization_id: organization_id,
          phone: Phone.EnUs.phone(),
          bsp_status: :none,
          optin_time: nil,
          optin_status: false,
          optout_time: Timex.shift(just_now, seconds: -5),
          last_message_at: just_now
        })

      older =
        contact_fixture(%{
          organization_id: organization_id,
          phone: Phone.EnUs.phone(),
          bsp_status: :hsm,
          optin_time: Timex.shift(now, hours: -2),
          optin_status: true,
          last_message_at: Timex.shift(now, hours: -1)
        })

      Contacts.update_contact_status(organization_id, nil)

      assert Contacts.get_contact!(closed.id).bsp_status == :session_and_hsm
      assert whatsapp_bsp_status(closed) == [:session_and_hsm]
      assert Contacts.get_contact!(opted_out.id).bsp_status == :none
      assert Contacts.get_contact!(older.id).bsp_status == :hsm
    end

    test "set_session_status/2 reopens a session closed after the contact was loaded",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :session_and_hsm,
          optin_time: DateTime.utc_now(),
          optin_status: true
        })

      # the session sweep closes it while the inbound message still holds the loaded struct
      close_session(contact)

      {:ok, returned} = Contacts.set_session_status(contact, :session)

      stored = Contacts.get_contact!(contact.id)
      assert %{bsp_status: :session_and_hsm} = stored
      assert returned.updated_at == stored.updated_at
      assert whatsapp_bsp_status(contact) == [:session_and_hsm]
    end

    test "set_session_status/2 takes the opt-in from the stored row",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :hsm,
          optin_time: DateTime.utc_now(),
          optin_status: true
        })

      # opted out after the inbound message loaded the contact
      Repo.update_all(from(c in Contact, where: c.id == ^contact.id),
        set: [optin_time: nil, optin_status: false, bsp_status: :none]
      )

      {:ok, returned} = Contacts.set_session_status(contact, :session)

      assert returned.bsp_status == :session
      assert Contacts.get_contact!(contact.id).bsp_status == :session
    end

    test "an inbound web message leaves the WhatsApp session alone",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :hsm,
          optin_time: DateTime.utc_now(),
          optin_status: true
        })

      Fixtures.message_fixture(%{
        organization_id: organization_id,
        sender_id: contact.id,
        receiver_id: contact.id,
        flow: :inbound,
        channel: :web
      })

      assert %{bsp_status: :hsm, last_message_at: nil} = Contacts.get_contact!(contact.id)
      assert whatsapp_bsp_status(contact) == [:hsm]
    end

    test "the inbound message insert reopens a session the sweep closed after set_session_status/2",
         %{organization_id: organization_id} do
      contact =
        contact_fixture(%{
          organization_id: organization_id,
          bsp_status: :hsm,
          optin_time: DateTime.utc_now(),
          optin_status: true
        })

      {:ok, _} = Contacts.set_session_status(contact, :session)
      close_session(contact)

      Fixtures.message_fixture(%{
        organization_id: organization_id,
        sender_id: contact.id,
        receiver_id: contact.id,
        flow: :inbound
      })

      assert Contacts.get_contact!(contact.id).bsp_status == :session_and_hsm
      assert whatsapp_bsp_status(contact) == [:session_and_hsm]
    end

    test "contact_blocked?/1 will check if the contact is blocked",
         %{organization_id: _organization_id} = attrs do
      attrs = Map.merge(attrs, %{status: :blocked})
      contact = contact_fixture(attrs)
      assert Contacts.contact_blocked?(contact) == true
      {:ok, contact} = Contacts.update_contact(contact, %{status: :valid})
      assert Contacts.contact_blocked?(Map.put(contact, :phone, "9123456")) == false
    end

    test "getting saas variables" do
      assert "91111222333" == Saas.phone()
    end

    test "import_contact/3 with invalid name data should not inserts new contact in the database" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\n,9989329297,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "9989329297"}})

      assert count == 0
    end

    test "import_contact/3 with invalid phone data should not inserts new contact in the database" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\nTest Name,abcdef,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "abcdef"}})
      assert count == 0
    end

    test "import_contact/3 with valid phone number without + prefix should be accepted" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\nTest Name,919876543210,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "919876543210"}})
      assert count == 1
    end

    test "import_contact/3 with valid phone number with + prefix should be accepted" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\nTest Name,+919876543210,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "919876543210"}})
      assert count == 1
    end

    test "import_contact/3 with language not available , contact should be added with default language" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\nName,+919989329297,klingon,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      [contact | _] = Contacts.list_contacts(%{filter: %{phone: 9_989_329_297}})
      assert contact.language_id == 1
    end

    test "import_contact/3 with available language" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,language,opt_in\nName,+919989329297,Hindi,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      [contact | _] = Contacts.list_contacts(%{filter: %{phone: 9_989_329_297}})
      assert contact.language_id == 2
    end

    test "import_contact/3 with no language" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,language,opt_in\nName,+919989329297,,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      [contact | _] = Contacts.list_contacts(%{filter: %{phone: 9_989_329_297}})
      assert contact.language_id == 1
    end

    test "import_contact/3 should not update the language of user if not given in csv" do
      file = get_tmp_file()
      [organization | _] = Partners.list_organizations()

      contact =
        Fixtures.contact_fixture(%{
          organization_id: organization.id,
          language_id: 2
        })

      [
        ~w(name phone opt_in collection),
        ["test", contact.phone, @optin_date, "collection"]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      imported_contact = Contacts.get_contact_by_phone!(contact.phone)

      assert imported_contact.language_id == 2
    end

    test "import_contact/3 logs language change for a contact if language exists",
         attrs do
      {:ok, contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))
      file = get_tmp_file()

      [
        ~w(name phone language opt_in collection),
        ["test", "#{contact.phone}", "hindi", @optin_date, "collection"]
      ]
      |> CSV.encode()
      |> Enum.each(&IO.write(file, &1))

      [organization | _] = Partners.list_organizations()
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:glific_admin])

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        file_path: get_tmp_path()
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      contact_history =
        Contacts.list_contact_history(Map.merge(attrs, %{filter: %{contact_id: contact.id}}))

      language_history =
        Enum.filter(contact_history, fn history ->
          history.event_label == "Changed contact language to Hindi from English, via import." and
            history.event_type == "contact_language_updated"
        end)

      assert length(language_history) == 1
    end

    test "get_contact_field_map/1 should return the active_profile_name if active profile is there",
         attrs do
      {:ok, contact} =
        Repo.fetch_by(Contact, %{name: "NGO Main Account", organization_id: attrs.organization_id})

      params = %{
        "name" => "Profile 2",
        "type" => "student",
        "contact_id" => contact.id
      }

      # First index will be the default profile
      Fixtures.profile_fixture(params)

      {:ok, _contact_with_profile} =
        Contacts.get_contact!(contact.id)
        |> Profiles.switch_profile("2")

      contact = Contacts.get_contact_field_map(contact.id)
      assert contact.active_profile_name == "Profile 2"

      # when no active profile is there for a contact
      {:ok, new_contact} = Contacts.create_contact(Map.merge(attrs, @valid_attrs_4))
      contact = Contacts.get_contact_field_map(new_contact.id)
      assert contact.active_profile_id == nil
      refute Map.has_key?(contact, :active_profile_name)
    end

    test "import_contact/3 csv parse error handling" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\n\"Test Name,919876543210,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "919876543210"}})
      assert count == 0
    end

    test "import_contact/3 with valid empty phone number" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data = "name,phone,Language,opt_in\nTest Name,,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)
    end
  end

  describe "import_contacts with invisible Unicode characters" do
    test "import_contact/3 strips invisible Unicode characters from phone numbers" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])

      data =
        "name,phone,Language,opt_in\nunicode_test,\u200F+91\u200B9989329297,english,2021-03-09 12:34:25\n"

      [organization | _] = Partners.list_organizations()

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data
      )

      assert_enqueued(worker: BulkImportWorker, prefix: "global")

      assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} ==
               Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      count = Contacts.count_contacts(%{filter: %{phone: "919989329297"}})
      assert count == 1
    end

    test "import_contact/3 does not create duplicate when same number has Unicode characters" do
      {:ok, user} = Repo.fetch_by(Users.User, %{name: "NGO Staff"})
      user = Map.put(user, :roles, [:admin])
      [organization | _] = Partners.list_organizations()

      data1 =
        "name,phone,Language,opt_in\nclean_contact,+919876543210,english,2021-03-09 12:34:25\n"

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data1
      )

      Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      data2 =
        "name,phone,Language,opt_in\nunicode_contact,\u200E+919876543210\u200F,english,2021-03-09 12:34:25\n"

      Import.import_contacts(
        organization.id,
        %{user: user, collection: "collection", type: :import_contact},
        data: data2
      )

      Oban.drain_queue(queue: :contact_import_bulk, with_scheduled: true)

      # Should still be only 1 contact, not duplicated
      count = Contacts.count_contacts(%{filter: %{phone: "919876543210"}})
      assert count == 1
    end
  end

  describe "contacts without a phone" do
    test "simulator_contact?/1 is false for a nil phone" do
      refute Contacts.simulator_contact?(nil)
    end

    test "fetch_by_identity/2 refuses a nil or empty identifier without querying" do
      assert {:error, :no_identifier} == Contacts.fetch_by_identity(:whatsapp, nil)
      assert {:error, :no_identifier} == Contacts.fetch_by_identity(:whatsapp, "")
    end

    test "fetch_by_identity/2 finds a WhatsApp contact by phone", %{
      organization_id: organization_id
    } do
      contact = Fixtures.contact_fixture(%{organization_id: organization_id})

      assert {:ok, %Contact{id: id}} = Contacts.fetch_by_identity(:whatsapp, contact.phone)
      assert id == contact.id
      assert {:error, :not_found} == Contacts.fetch_by_identity(:whatsapp, "919999900000")
    end

    test "fetch_by_identity/2 only finds contacts in the current organization", %{
      organization_id: organization_id
    } do
      contact = Fixtures.contact_fixture(%{organization_id: organization_id})
      other_organization = Fixtures.organization_fixture()

      Repo.put_organization_id(other_organization.id)
      assert {:error, :not_found} == Contacts.fetch_by_identity(:whatsapp, contact.phone)

      Repo.put_organization_id(organization_id)
      assert {:ok, %Contact{}} = Contacts.fetch_by_identity(:whatsapp, contact.phone)
    end

    test "whatsapp_phone/1 returns the phone only when there is one" do
      assert {:ok, "919876543211"} == Contacts.whatsapp_phone(%Contact{phone: "919876543211"})
      assert {:error, :no_phone} == Contacts.whatsapp_phone(%Contact{phone: nil})
      assert {:error, :no_phone} == Contacts.whatsapp_phone(%Contact{phone: ""})
    end

    test "maybe_create_contact/1 never resolves a nil phone to an existing contact",
         %{organization_id: organization_id} do
      Fixtures.contact_fixture(%{organization_id: organization_id})

      for phone <- [nil, ""] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 Contacts.maybe_create_contact(%{phone: phone, organization_id: organization_id})

        assert %{phone: ["can't be blank"]} = errors_on(changeset)
      end

      assert {:error, %Ecto.Changeset{}} =
               Contacts.maybe_create_contact(%{organization_id: organization_id})
    end

    test "maybe_update_contact/1 reports a missing phone" do
      assert {:error, "Phone number is missing"} ==
               Contacts.maybe_update_contact(%{phone: nil, name: "x"})
    end

    test "contact_opted_in/4 and contact_opted_out/5 refuse a nil phone",
         %{organization_id: organization_id} do
      now = DateTime.utc_now()

      assert {:error, %Ecto.Changeset{}} =
               Contacts.contact_opted_in(:whatsapp, nil, %{organization_id: organization_id},
                 utc_time: now
               )

      assert :error == Contacts.contact_opted_out(:whatsapp, nil, organization_id, now)
    end

    test "optin_contact/1 refuses a contact without a phone", %{organization_id: organization_id} do
      assert {:error, "Contact has no WhatsApp number."} ==
               Contacts.optin_contact(%{phone: nil, organization_id: organization_id})
    end

    test "can_send_message_to? refuses WhatsApp sends, and web sends until opted in on web",
         %{organization_id: organization_id} do
      contact = %Contact{
        phone: nil,
        status: :valid,
        bsp_status: :session_and_hsm,
        optin_time: DateTime.utc_now(),
        last_message_at: DateTime.utc_now(),
        organization_id: organization_id
      }

      no_number = {:error, "Contact has no WhatsApp number."}

      assert no_number == Contacts.can_send_message_to?(contact)
      assert no_number == Contacts.can_send_message_to?(contact, true)
      assert no_number == Contacts.can_send_message_to?(contact, true, %{is_optin_flow: true})
      assert no_number == Contacts.can_send_message_to?(contact, false, %{is_optin_flow: true})

      assert no_number ==
               Contacts.can_send_message_to?(contact, true, %{is_web_channel_otp: true})

      assert {:error, "Contact has not opted in on the web channel."} ==
               Contacts.can_send_message_to?(contact, false, %{channel: :web})

      web_contact =
        %{organization_id: organization_id}
        |> Fixtures.contact_without_phone_fixture()
        |> Fixtures.opt_in_to_web()

      assert {:ok, nil} == Contacts.can_send_message_to?(web_contact, false, %{channel: :web})
    end

    test "contact_blocked?/1 does not consult client block rules without a phone" do
      refute Contacts.contact_blocked?(%Contact{phone: nil, status: :valid, organization_id: 1})
      assert Contacts.contact_blocked?(%Contact{phone: nil, status: :blocked, organization_id: 1})
    end

    test "get_contact_by_phone!/1 raises a clear error for a nil phone" do
      assert_raise ArgumentError, ~r/phone number is required/, fn ->
        Contacts.get_contact_by_phone!(nil)
      end
    end

    test "file_key/1 is the phone, or the contact id when there is no phone" do
      assert "919876543211" == Contacts.file_key(%Contact{id: 7, phone: "919876543211"})
      assert "contact-7" == Contacts.file_key(%Contact{id: 7, phone: nil})
      assert "contact-7" == Contacts.file_key(%Contact{id: 7, phone: ""})
    end

    test "populate_masked_phone/1 leaves masked_phone nil when there is no phone" do
      assert %Contact{masked_phone: nil} = Contact.populate_masked_phone(%Contact{phone: nil})
    end

    test "several contacts without phone can exist in one organization", %{
      organization_id: organization_id
    } do
      first = Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})
      second = Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})

      assert [nil, nil] == Enum.map([first, second], &Repo.reload!(&1).phone)
    end

    test "a phone-less contact can be updated, blocked and deleted", %{
      organization_id: organization_id
    } do
      contact = Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})

      assert {:ok, %Contact{name: "Ravi", phone: nil}} =
               Contacts.update_contact(contact, %{name: "Ravi"})

      assert {:ok, %Contact{status: :blocked}} =
               Contacts.update_contact(contact, %{status: :blocked})

      assert {:ok, _} = Contacts.delete_contact(Repo.reload!(contact))
    end

    test "are listed and found by name, with no phone or masked phone",
         %{organization_id: organization_id} do
      contact = Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})

      assert [%Contact{phone: nil} = found] =
               Contacts.list_contacts(%{filter: %{name: contact.name}})

      assert found.id == contact.id
      assert %Contact{masked_phone: nil} = Contact.populate_masked_phone(found)
    end

    test "can be given a phone later", %{organization_id: organization_id} do
      contact = Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})

      assert {:ok, %Contact{phone: "919876543299"}} =
               Contacts.update_contact(contact, %{phone: "919876543299"})
    end

    test "a contact's phone can be changed but not removed", %{organization_id: organization_id} do
      contact = Fixtures.contact_fixture(%{organization_id: organization_id})

      for phone <- [nil, ""] do
        assert {:error, changeset} = Contacts.update_contact(contact, %{phone: phone})
        assert %{phone: ["can't be removed once set"]} = errors_on(changeset)
      end

      assert {:ok, %Contact{phone: "919876543298"}} =
               Contacts.update_contact(contact, %{phone: "919876543298"})
    end

    test "a new WhatsApp contact needs a phone, a new contact on the web channel doesn't", %{
      organization_id: organization_id
    } do
      attrs = %{name: "No phone", language_id: 1, organization_id: organization_id}

      assert %{phone: ["can't be blank"]} =
               %Contact{} |> Contact.changeset(attrs) |> errors_on()

      assert {:ok, %Contact{phone: nil}} =
               attrs |> Contacts.new_contact_changeset(:web) |> Repo.insert()
    end

    test "create_contact/1 still requires a phone", %{organization_id: organization_id} do
      assert {:error, changeset} =
               Contacts.create_contact(%{name: "No phone", organization_id: organization_id})

      assert %{phone: ["can't be blank"]} = errors_on(changeset)
    end

    test "upsert/1 refuses a missing phone instead of inserting a contact without one",
         %{organization_id: organization_id} do
      assert_raise Ecto.InvalidChangesetError, fn ->
        Contacts.upsert(%{name: "No phone", organization_id: organization_id})
      end
    end

    test "upsert/1 still matches an existing contact on phone", %{
      organization_id: organization_id
    } do
      contact = Fixtures.contact_fixture(%{organization_id: organization_id})

      assert {:ok, %Contact{id: id}} =
               Contacts.upsert(%{
                 phone: contact.phone,
                 name: "Renamed",
                 organization_id: organization_id
               })

      assert id == contact.id
    end

    test "maybe_create_contact/1 refuses a nil phone rather than resolving to one of them",
         %{organization_id: organization_id} do
      contact = Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})
      Fixtures.contact_without_phone_fixture(%{organization_id: organization_id})

      assert {:error, %Ecto.Changeset{}} =
               Contacts.maybe_create_contact(%{phone: nil, organization_id: organization_id})

      assert [] == Glific.Messages.list_messages(%{filter: %{contact_id: contact.id}})
    end
  end
end
