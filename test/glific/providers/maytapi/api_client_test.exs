defmodule Glific.Providers.Maytapi.ApiClientTest do
  use Glific.DataCase

  import ExUnit.CaptureLog

  alias Glific.Partners
  alias Glific.Providers.Maytapi.ApiClient
  alias Glific.Seeds.SeedsDev

  @phone_id 242
  @generic_error "WhatsApp couldn't complete this action right now. Please try again in a moment."
  @cannot_add_error "Couldn't add this number to the WhatsApp group. The number may be invalid or may not allow being added to groups."

  setup do
    organization = SeedsDev.seed_organizations()

    Partners.create_credential(%{
      organization_id: organization.id,
      shortcode: "maytapi",
      keys: %{},
      secrets: %{
        "product_id" => "3fa22108-f464-41e5-81d9-d8a298854430",
        "token" => "f4f38e00-3a50-4892-99ce-a282fe24d041"
      },
      is_active: true
    })

    %{organization_id: organization.id}
  end

  defp mock_post(response), do: Tesla.Mock.mock(fn %{method: :post} -> response end)

  defp mock_get(response), do: Tesla.Mock.mock(fn %{method: :get} -> response end)

  defp ok_body(map), do: {:ok, %Tesla.Env{status: 200, body: Jason.encode!(map)}}

  describe "create_group/3" do
    test "returns the new group's data on success", %{organization_id: org_id} do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "id" => "120363@g.us",
            "participants" => ["919425010449@c.us"],
            "admins" => ["919425010449@c.us"]
          }
        })
      )

      assert {:ok,
              %{
                bsp_id: "120363@g.us",
                participants: ["919425010449@c.us"],
                admins: ["919425010449@c.us"]
              }} ==
               ApiClient.create_group(org_id, @phone_id, %{name: "Group", numbers: []})
    end

    test "surfaces the reconnect hint when create fails because the phone isn't connected",
         %{organization_id: org_id} do
      mock_post(ok_body(%{"success" => false, "message" => "phone not connected"}))

      assert {:error, message} =
               ApiClient.create_group(org_id, @phone_id, %{name: "Group", numbers: []})

      assert message =~ "isn't connected"
    end

    test "surfaces an explicit WhatsApp-side message on an opaque create failure",
         %{organization_id: org_id} do
      mock_post(ok_body(%{"success" => false, "message" => "CreateGroup could not be completed"}))

      assert {:error, message} =
               ApiClient.create_group(org_id, @phone_id, %{name: "Group", numbers: []})

      assert message =~ "WhatsApp is temporarily blocking group creation"
    end

    test "surfaces an explicit WhatsApp-side message on an unexpected create response",
         %{organization_id: org_id} do
      mock_post(ok_body(%{"success" => true, "data" => %{}}))

      assert {:error, message} =
               ApiClient.create_group(org_id, @phone_id, %{name: "Group", numbers: []})

      assert message =~ "Couldn't create the WhatsApp group"
    end
  end

  describe "remove_group_member/3 response handling" do
    @payload %{conversation_id: "120363@g.us", number: "919425010449"}

    test "returns :ok on success", %{organization_id: org_id} do
      mock_post(ok_body(%{"success" => true}))
      assert :ok == ApiClient.remove_group_member(org_id, @payload, @phone_id)
    end

    test "maps a known Maytapi failure to a readable message", %{organization_id: org_id} do
      mock_post(ok_body(%{"success" => false, "message" => "NOT_A_PARTICIPANT"}))

      assert {:error, "That contact isn't a participant in this WhatsApp group."} ==
               ApiClient.remove_group_member(org_id, @payload, @phone_id)
    end

    test "falls back to a generic message for an unrecognised failure", %{organization_id: org_id} do
      mock_post(ok_body(%{"success" => false, "message" => "SOME_OBSCURE_CODE"}))

      assert {:error, @generic_error} ==
               ApiClient.remove_group_member(org_id, @payload, @phone_id)
    end

    test "returns a generic error when success is false without a message", %{
      organization_id: org_id
    } do
      mock_post(ok_body(%{"success" => false}))

      assert {:error, @generic_error} ==
               ApiClient.remove_group_member(org_id, @payload, @phone_id)
    end

    test "returns a generic error on an unexpected response", %{organization_id: org_id} do
      mock_post(ok_body(%{"unexpected" => "shape"}))

      assert {:error, @generic_error} ==
               ApiClient.remove_group_member(org_id, @payload, @phone_id)
    end

    test "returns the error on a transport failure", %{organization_id: org_id} do
      # :closed is not a retriable reason, so this resolves immediately.
      mock_post({:error, :closed})
      assert {:error, _reason} = ApiClient.remove_group_member(org_id, @payload, @phone_id)
    end
  end

  describe "instance-not-ready (W05) retry" do
    test "retries the 'Lib not loaded' (W05) response and succeeds on a later attempt", %{
      organization_id: org_id
    } do
      # W05 comes back as HTTP 200 with success:false, so the Tesla retry must
      # inspect the body. First call is not-ready, the retry succeeds.
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Tesla.Mock.mock(fn %{method: :post} ->
        attempt = Agent.get_and_update(counter, &{&1, &1 + 1})

        if attempt == 0,
          do: ok_body(%{"success" => false, "code" => "W05", "message" => "Lib not loaded"}),
          else:
            ok_body(%{
              "success" => true,
              "data" => %{"participants" => ["919425010449@c.us"]}
            })
      end)

      payload = %{conversation_id: "120363@g.us", number: ["919425010449"]}
      assert :ok == ApiClient.add_group_member(org_id, payload, @phone_id)
      assert Agent.get(counter, & &1) >= 2
    end
  end

  describe "add_group_member/3 response handling" do
    @add_payload %{conversation_id: "120363@g.us", number: ["919425010449"]}
    @cannot_add_message "These people could not be added to your group. The numbers may be invalid or they may not allow being added to groups."

    setup do
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)
      :ok
    end

    test "returns :ok when the requested number is present in data.participants", %{
      organization_id: organization_id
    } do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "id" => "120363@g.us",
            "participants" => ["919425010449@c.us", "918888888888@c.us"]
          }
        })
      )

      assert :ok == ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
    end

    test "returns :ok when cannotAdd.cannotAdded is empty and number is in participants", %{
      organization_id: organization_id
    } do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{"cannotAdded" => [], "message" => ""},
            "participants" => ["919425010449@c.us"]
          }
        })
      )

      assert :ok == ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
    end

    test "returns :ok when Maytapi responds with data: true", %{
      organization_id: organization_id
    } do
      mock_post(ok_body(%{"success" => true, "data" => true}))
      assert :ok == ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
    end

    test "returns generic error when data is true for empty or invalid requested numbers", %{
      organization_id: organization_id
    } do
      invalid_payloads = [
        %{conversation_id: "120363@g.us", number: []},
        %{conversation_id: "120363@g.us", number: ["not-a-phone"]},
        %{conversation_id: "120363@g.us", number: ["143851234567890@lid"]},
        %{conversation_id: "120363@g.us", number: ["919425010449", "invalid"]}
      ]

      for payload <- invalid_payloads do
        mock_post(ok_body(%{"success" => true, "data" => true}))

        log =
          capture_log(fn ->
            assert {:error, @generic_error} ==
                     ApiClient.add_group_member(organization_id, payload, @phone_id)
          end)

        assert log =~ "Maytapi unexpected group/add response"
      end
    end

    test "normalizes phone formats before comparing against participants and cannotAdded", %{
      organization_id: organization_id
    } do
      formatted_payload = %{conversation_id: "120363@g.us", number: ["+91 94250-10449"]}

      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "participants" => ["919425010449@s.whatsapp.net"]
          }
        })
      )

      assert :ok == ApiClient.add_group_member(organization_id, formatted_payload, @phone_id)

      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "participants" => ["919425010449:12@S.WHATSAPP.NET"]
          }
        })
      )

      assert :ok == ApiClient.add_group_member(organization_id, formatted_payload, @phone_id)

      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{
              "cannotAdded" => ["919425010449@c.us"],
              "message" => @cannot_add_message
            },
            "participants" => ["918888888888@c.us"]
          }
        })
      )

      assert {:error, @cannot_add_message} ==
               ApiClient.add_group_member(organization_id, formatted_payload, @phone_id)

      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{
              "cannotAdded" => ["919425010449:4@C.US"],
              "message" => @cannot_add_message
            },
            "participants" => ["918888888888@c.us"]
          }
        })
      )

      assert {:error, @cannot_add_message} ==
               ApiClient.add_group_member(organization_id, formatted_payload, @phone_id)
    end

    test "handles single-string and string-keyed number payloads", %{
      organization_id: organization_id
    } do
      payloads = [
        %{conversation_id: "120363@g.us", number: "919425010449"},
        %{"conversation_id" => "120363@g.us", "number" => ["919425010449"]},
        %{"conversation_id" => "120363@g.us", "number" => "919425010449"}
      ]

      for payload <- payloads do
        mock_post(
          ok_body(%{
            "success" => true,
            "data" => %{"participants" => ["919425010449@c.us"]}
          })
        )

        assert :ok == ApiClient.add_group_member(organization_id, payload, @phone_id)

        mock_post(
          ok_body(%{
            "success" => true,
            "data" => %{
              "cannotAdd" => %{
                "cannotAdded" => ["919425010449@c.us"],
                "message" => @cannot_add_message
              },
              "participants" => []
            }
          })
        )

        assert {:error, @cannot_add_message} ==
                 ApiClient.add_group_member(organization_id, payload, @phone_id)
      end
    end

    test "returns provider error when number appears in data.cannotAdd.cannotAdded", %{
      organization_id: organization_id
    } do
      mock_post(
        ok_body(%{
          "data" => %{
            "admins" => ["918888888888@c.us"],
            "cannotAdd" => %{
              "cannotAdded" => ["919425010449@c.us"],
              "message" => @cannot_add_message
            },
            "config" => %{
              "approveNewMembers" => false,
              "disappear" => false,
              "edit" => "all",
              "membersCanAddMembers" => false,
              "send" => "all"
            },
            "id" => "120363@g.us",
            "inviteLink" => "https://chat.whatsapp.com/example",
            "name" => "test glific",
            "participants" => ["918888888888@c.us", "917777777777@c.us"]
          },
          "success" => true
        })
      )

      log =
        capture_log(fn ->
          assert {:error, @cannot_add_message} ==
                   ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
        end)

      assert log =~ "Maytapi group/add rejected member"
    end

    test "maps known Maytapi error codes in cannotAdd.message and falls back when message is blank",
         %{organization_id: organization_id} do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{
              "cannotAdded" => ["919425010449@c.us"],
              "message" => "NOT_ON_WHATSAPP"
            },
            "participants" => []
          }
        })
      )

      assert {:error, "This number isn't on WhatsApp."} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)

      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{"cannotAdded" => ["919425010449@c.us"], "message" => "   "},
            "participants" => []
          }
        })
      )

      assert {:error, @cannot_add_error} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
    end

    test "falls back to default error when cannotAdd has no message", %{
      organization_id: organization_id
    } do
      for cannot_add <- [
            %{"cannotAdded" => ["919425010449@c.us"]},
            %{"cannotAdded" => ["919425010449@c.us"], "message" => nil}
          ] do
        mock_post(
          ok_body(%{
            "success" => true,
            "data" => %{"cannotAdd" => cannot_add, "participants" => []}
          })
        )

        assert {:error, @cannot_add_error} ==
                 ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
      end
    end

    test "normalizes newlines and surrounding whitespace in cannotAdd.message", %{
      organization_id: organization_id
    } do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{
              "cannotAdded" => ["919425010449@c.us"],
              "message" => "  First line.\r\n\nSecond line.  "
            },
            "participants" => []
          }
        })
      )

      assert {:error, "First line. Second line."} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
    end

    test "returns generic error when requested number is missing from data.participants", %{
      organization_id: organization_id
    } do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "participants" => ["918888888888@c.us", "143851234567890@lid"]
          }
        })
      )

      log =
        capture_log(fn ->
          assert {:error, @generic_error} ==
                   ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
        end)

      assert log =~ "Maytapi group/add member missing from participants"
    end

    test "uses cannotAdd.message when missing from participants with non-phone cannotAdded", %{
      organization_id: organization_id
    } do
      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{
              "cannotAdded" => ["143851234567890@lid"],
              "message" => @cannot_add_message
            },
            "participants" => []
          }
        })
      )

      log =
        capture_log(fn ->
          assert {:error, @cannot_add_message} ==
                   ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
        end)

      assert log =~ "Maytapi group/add member missing from participants"
    end

    test "returns error when one number in a multi-number request is rejected", %{
      organization_id: organization_id
    } do
      batch_payload = %{
        conversation_id: "120363@g.us",
        number: ["919900112233", "919425010449"]
      }

      mock_post(
        ok_body(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{
              "cannotAdded" => ["919425010449@c.us"],
              "message" => @cannot_add_message
            },
            "participants" => ["919900112233@c.us"]
          }
        })
      )

      assert {:error, @cannot_add_message} ==
               ApiClient.add_group_member(organization_id, batch_payload, @phone_id)
    end

    test "handles missing or malformed data shapes safely without raising", %{
      organization_id: organization_id
    } do
      malformed_bodies = [
        Jason.encode!(%{"success" => true}),
        Jason.encode!(%{"success" => true, "data" => nil}),
        Jason.encode!(%{"success" => true, "data" => false}),
        Jason.encode!(%{"success" => true, "data" => "unexpected"}),
        Jason.encode!(%{"success" => true, "data" => []}),
        Jason.encode!(%{"success" => true, "data" => %{}}),
        Jason.encode!(%{"success" => true, "data" => %{"participants" => "bad"}}),
        Jason.encode!(%{
          "success" => true,
          "data" => %{"cannotAdd" => "bad", "participants" => ["919425010449@c.us"]}
        }),
        Jason.encode!(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{"cannotAdded" => "919425010449@c.us"},
            "participants" => ["919425010449@c.us"]
          }
        }),
        Jason.encode!(%{
          "success" => true,
          "data" => %{
            "cannotAdd" => %{"cannotAdded" => [123]},
            "participants" => ["919425010449@c.us"]
          }
        }),
        "not valid json"
      ]

      for body <- malformed_bodies do
        mock_post({:ok, %Tesla.Env{status: 200, body: body}})

        log =
          capture_log(fn ->
            assert {:error, @generic_error} ==
                     ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
          end)

        assert log =~ "Maytapi unexpected group/add response"
      end
    end

    test "logs and returns generic error for non-binary HTTP 200 response bodies", %{
      organization_id: organization_id
    } do
      for body <- [nil, %{"success" => true}] do
        mock_post({:ok, %Tesla.Env{status: 200, body: body}})

        log =
          capture_log(fn ->
            assert {:error, @generic_error} ==
                     ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
          end)

        assert log =~ "Maytapi unexpected group/add response"
      end
    end

    test "handles success: false, non-2xx, and transport failures", %{
      organization_id: organization_id
    } do
      mock_post(ok_body(%{"success" => false, "message" => "NOT_ON_WHATSAPP"}))

      assert {:error, "This number isn't on WhatsApp."} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)

      mock_post(ok_body(%{"success" => false, "message" => "UNKNOWN_ERROR"}))

      assert {:error, @generic_error} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)

      mock_post({:ok, %Tesla.Env{status: 500, body: "internal error"}})

      assert {:error, @generic_error} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)

      mock_post({:error, :closed})

      assert {:error, @generic_error} ==
               ApiClient.add_group_member(organization_id, @add_payload, @phone_id)
    end
  end

  describe "fetch_phone_screen/2 response handling" do
    test "returns a generic error when the non-PNG error body has no message", %{
      organization_id: org_id
    } do
      # A 200 that isn't a PNG is Maytapi's JSON error shape; without a message we
      # can't surface anything specific, so fall back to the generic error.
      mock_get(ok_body(%{"success" => false}))
      assert {:error, @generic_error} == ApiClient.fetch_phone_screen(org_id, @phone_id)
    end

    test "returns a generic error on a non-2xx response", %{organization_id: org_id} do
      mock_get({:ok, %Tesla.Env{status: 404, body: "not found"}})
      assert {:error, @generic_error} == ApiClient.fetch_phone_screen(org_id, @phone_id)
    end

    test "returns a generic error on a transport failure", %{organization_id: org_id} do
      # :closed is not a retriable reason, so this resolves immediately.
      mock_get({:error, :closed})
      assert {:error, @generic_error} == ApiClient.fetch_phone_screen(org_id, @phone_id)
    end
  end

  describe "list_wa_managed_phones/1 response handling" do
    test "returns a generic error on an unexpected (non-list) success body", %{
      organization_id: org_id
    } do
      # listPhones returns a JSON array on success; a `success: false` shape with
      # no message is neither a list nor a surfacable error → generic error.
      mock_get(ok_body(%{"success" => false}))
      assert {:error, @generic_error} == ApiClient.list_wa_managed_phones(org_id)
    end
  end
end
