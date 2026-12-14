defmodule GlificWeb.Resolvers.LlmCalls do
  @moduledoc """
  LLM call resolver for the assistant's conversation monitor, between the GraphQL schema and the
  `Glific.LlmCalls` context.
  """

  alias Glific.{LlmCalls, LlmCalls.LlmCall}

  @doc "The monitor's stat cards for an assistant"
  @spec llm_call_stats(Absinthe.Resolution.t(), map(), %{context: map()}) :: {:ok, map()}
  def llm_call_stats(_, args, _), do: {:ok, LlmCalls.llm_call_stats(args)}

  @doc "The monitor's threads for an assistant"
  @spec llm_call_threads(Absinthe.Resolution.t(), map(), %{context: map()}) :: {:ok, [map()]}
  def llm_call_threads(_, args, _), do: {:ok, LlmCalls.list_llm_call_threads(args)}

  @doc "The monitor's calls for an assistant"
  @spec llm_calls(Absinthe.Resolution.t(), map(), %{context: map()}) :: {:ok, [LlmCall.t()]}
  def llm_calls(_, args, _), do: {:ok, LlmCalls.list_llm_calls(args)}

  @doc "Status of an LLM call, derived at read time"
  @spec status(LlmCall.t(), map(), Absinthe.Resolution.t()) :: {:ok, atom() | nil}
  def status(llm_call, _, _), do: {:ok, LlmCalls.status(llm_call)}
end
