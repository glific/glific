defmodule Glific.Providers.Gupshup.Enterprise.MessageTest do
  use Glific.DataCase

  alias Glific.{
    Contacts.Contact,
    Fixtures,
    Messages.Message,
    Partners,
    Partners.Credential,
    Partners.Provider,
    Providers.Gupshup.Enterprise,
    Repo
  }

  test "send_text/2 refuses a receiver without a phone instead of calling the BSP",
       %{organization_id: organization_id} do
    message = %Message{
      body: "hello",
      is_hsm: false,
      uuid: Ecto.UUID.generate(),
      organization_id: organization_id,
      receiver: %Contact{phone: nil}
    }

    assert {:error, :no_phone} == Enterprise.Message.send_text(message)
  end

  describe "post_text/2 and post_template/3" do
    @template %{
      body: "{{1}} is your verification code.",
      number_parameters: 1,
      has_buttons: false
    }

    setup do
      provider = Repo.get_by!(Provider, shortcode: "gupshup_enterprise")

      organization =
        Fixtures.organization_fixture(%{shortcode: "enterprise_org", bsp_id: provider.id})

      Credential
      |> Repo.get_by!(
        [provider_id: provider.id, organization_id: organization.id],
        skip_organization_id: true
      )
      |> Ecto.Changeset.change(is_active: true)
      |> Repo.update!()

      Partners.fill_cache(organization)
      mock_provider(200, "success")

      %{contact: %Contact{phone: "919876500000", organization_id: organization.id}}
    end

    defp mock_provider(http_status, status) do
      test_pid = self()

      Tesla.Mock.mock(fn %{method: :post, body: body} ->
        send(test_pid, {:provider_request, URI.decode_query(body)})

        %Tesla.Env{
          status: http_status,
          body: Jason.encode!(%{"response" => %{"status" => status, "id" => "1"}})
        }
      end)
    end

    test "send the text to the contact's phone", %{contact: contact} do
      assert {:ok, _body} = Enterprise.Message.post_text(contact, "hello")

      assert_received {:provider_request,
                       %{"send_to" => "919876500000", "msg" => "hello", "msg_type" => "DATA_TEXT"}}
    end

    test "send the template rendered with its parameters", %{contact: contact} do
      assert {:ok, _body} = Enterprise.Message.post_template(contact, @template, ["112233"])

      assert_received {:provider_request,
                       %{
                         "send_to" => "919876500000",
                         "msg" => "112233 is your verification code.",
                         "msg_type" => "HSM"
                       }}
    end

    test "return an error for a refusal reported inside a 200 response", %{contact: contact} do
      mock_provider(200, "error")

      assert {:error, _body} = Enterprise.Message.post_text(contact, "hello")
    end

    test "return an error for a failed request", %{contact: contact} do
      mock_provider(401, "error")
      assert {:error, _body} = Enterprise.Message.post_text(contact, "hello")

      Tesla.Mock.mock(fn %{method: :post} -> {:error, :timeout} end)
      assert {:error, :timeout} == Enterprise.Message.post_template(contact, @template, ["1"])
    end

    test "refuse a contact without a phone", %{contact: contact} do
      contact = %{contact | phone: nil}

      assert {:error, :no_phone} == Enterprise.Message.post_text(contact, "hello")
      assert {:error, :no_phone} == Enterprise.Message.post_template(contact, @template, ["1"])
    end
  end
end
