defmodule Glific.SafeLog do
  @moduledoc """
  Safe logging helpers that prevent credentials and sensitive runtime state
  from being written to logs.

  ## Why value-based, not path-based

  Filtering by field path ("strip :authorization from headers") breaks the
  moment a library renames a field or nests a struct differently. Instead,
  this module targets *types* of values that are always unsafe to log,
  regardless of where they appear in a data structure.

  The primary target is `%Tesla.Env{}`: its `__client__` field holds the
  middleware chain, which includes `Tesla.Middleware.Headers` pre-processors
  that carry live `Authorization: Bearer …` tokens. Stripping that one field
  is sufficient to make any Tesla response safe to inspect. Results are often
  logged still wrapped as `{:ok, env}` or `{:error, env}`, so those are stripped too.

  `Tesla.Middleware.KeepRequest` copies the request headers (e.g. `x-maytapi-key`)
  and body into `opts[:req_headers]` / `opts[:req_body]`, so those are dropped, and
  any header whose name looks like a credential has its value redacted.

  `%Req.Response{}` needs no stripping: it holds only the status, the response
  headers and body, and Req's private data. The request and its `authorization`
  header live in `%Req.Request{}`, which never reaches a logged result.

  ## Usage

      # In any module that logs Tesla errors:
      alias Glific.SafeLog

      {:error, env} -> Logger.warning("API failed: \#{SafeLog.safe_inspect(env)}")
  """

  require Logger

  @doc """
  Like `inspect/1` but, for a `%Tesla.Env{}` bare or wrapped in a result tuple, strips
  `__client__`, the request copy kept by `Tesla.Middleware.KeepRequest` and the values
  of credential headers before formatting, so tokens and API keys are never logged.

  All other terms pass through unchanged.

  ## Examples

      iex> SafeLog.safe_inspect("plain string")
      ~s("plain string")

      iex> env = %Tesla.Env{status: 429, __client__: %Tesla.Client{}}
      iex> SafeLog.safe_inspect(env) =~ "429"
      true
      iex> SafeLog.safe_inspect(env) =~ "Bearer"
      false

  """
  @spec safe_inspect(term()) :: String.t()
  def safe_inspect(%Tesla.Env{} = env), do: inspect(strip_env(env))
  def safe_inspect({tag, %Tesla.Env{} = env}), do: inspect({tag, strip_env(env)})
  def safe_inspect(term), do: inspect(term)

  @sensitive_headers ["authorization", "proxy-authorization", "cookie", "set-cookie"]

  @spec strip_env(Tesla.Env.t()) :: Tesla.Env.t()
  defp strip_env(env) do
    %{
      env
      | __client__: nil,
        headers: redact_headers(env.headers),
        opts: Keyword.drop(env.opts, [:req_headers, :req_body])
    }
  end

  @spec redact_headers(list()) :: list()
  defp redact_headers(headers) when is_list(headers) do
    Enum.map(headers, fn
      {name, value} when is_binary(name) ->
        if sensitive_header?(name), do: {name, "[REDACTED]"}, else: {name, value}

      header ->
        header
    end)
  end

  defp redact_headers(headers), do: headers

  @spec sensitive_header?(String.t()) :: boolean()
  defp sensitive_header?(name) do
    name = String.downcase(name)
    name in @sensitive_headers or String.contains?(name, ["key", "token", "secret"])
  end
end
