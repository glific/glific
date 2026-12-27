defmodule Glific.PublicHttpStub do
  @moduledoc """
  Stubs the responses of requests built with `Glific.PinnedAdapter.public_request/2`, which tests
  send to the `Req.Test` plug named `Glific.PinnedAdapter`.
  """

  @doc "Answers every public request with `status`, `body` and `headers`."
  @spec respond(non_neg_integer(), String.t(), [{String.t(), String.t()}]) :: :ok
  def respond(status, body \\ "", headers \\ []) do
    Req.Test.stub(Glific.PinnedAdapter, fn conn ->
      headers
      |> Enum.reduce(conn, fn {name, value}, conn ->
        Plug.Conn.put_resp_header(conn, name, value)
      end)
      |> Plug.Conn.send_resp(status, body)
    end)
  end
end
