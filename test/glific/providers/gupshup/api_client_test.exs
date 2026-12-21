defmodule Glific.Providers.Gupshup.ApiClientTest do
  use Glific.DataCase

  alias Glific.Caches
  alias Glific.Providers.Gupshup.ApiClient

  @message_url "https://api.gupshup.io/wa/api/v1/msg"
  @payload %{"source" => "917834811114", "destination" => "917834811115"}

  describe "send_message/2" do
    test "sends the universal token as a Bearer value and no API key",
         %{organization_id: organization_id} do
      Caches.set(0, "universal_token", "cached-ut")
      test_pid = self()

      Tesla.Mock.mock(fn %{method: :post, url: @message_url, headers: headers} ->
        send(test_pid, {:headers, headers})
        %Tesla.Env{status: 200, body: "{}"}
      end)

      assert {:ok, %Tesla.Env{status: 200}} = ApiClient.send_message(organization_id, @payload)

      assert_received {:headers, headers}
      assert {"Authorization", "Bearer cached-ut"} in headers
      refute List.keymember?(headers, "apikey", 0)
    end

    test "returns an error without calling Gupshup when no universal token is available",
         %{organization_id: organization_id} do
      Caches.remove(0, ["universal_token"])
      Tesla.Mock.mock(fn request -> flunk("unexpected Gupshup request #{request.url}") end)

      assert {:error, :universal_token_not_configured} =
               ApiClient.send_message(organization_id, @payload)
    end
  end

  describe "download_media_content/2" do
    test "returns base64 encoded content and content-type on successful download" do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://example.com/media/audio.mp3"} ->
          %Tesla.Env{
            status: 200,
            body: <<0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46>>,
            headers: [{"content-type", "audio/mpeg"}]
          }
      end)

      assert {:ok, encoded, "audio/mpeg"} =
               ApiClient.download_media_content("https://example.com/media/audio.mp3", 1)

      assert encoded ==
               Base.encode64(<<0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46>>)
    end

    test "returns nil content-type when the server omits the header" do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://example.com/media/audio.mp3"} ->
          %Tesla.Env{status: 200, body: <<0xFF, 0xD8>>}
      end)

      assert {:ok, _encoded, nil} =
               ApiClient.download_media_content("https://example.com/media/audio.mp3", 1)
    end

    test "returns error on non-200 status code" do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://example.com/media/missing.mp3"} ->
          %Tesla.Env{status: 404, body: "Not Found"}
      end)

      assert {:error, :download_failed} =
               ApiClient.download_media_content("https://example.com/media/missing.mp3", 1)
    end

    test "returns error on 500 status code" do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://example.com/media/error.mp3"} ->
          %Tesla.Env{status: 500, body: "Internal Server Error"}
      end)

      assert {:error, :download_failed} =
               ApiClient.download_media_content("https://example.com/media/error.mp3", 1)
    end

    test "returns error on network failure" do
      Tesla.Mock.mock(fn
        %{method: :get, url: "https://example.com/media/timeout.mp3"} ->
          {:error, :timeout}
      end)

      assert {:error, :download_failed} =
               ApiClient.download_media_content("https://example.com/media/timeout.mp3", 1)
    end
  end
end
