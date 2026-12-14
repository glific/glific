defmodule GlificWeb.Schema.LlmCallTypes do
  @moduledoc """
  GraphQL types and queries for the assistant's conversation monitor over recorded LLM calls.
  """

  use Absinthe.Schema.Notation
  import Absinthe.Resolution.Helpers, only: [dataloader: 1]

  alias Glific.Repo
  alias GlificWeb.Resolvers
  alias GlificWeb.Schema.Middleware.Authorize

  object :llm_call do
    field :id, :id

    field :status, :llm_call_status_enum do
      resolve(&Resolvers.LlmCalls.status/3)
    end

    field :error, :string
    field :conversation_id, :string
    field :input_from_user, :string
    field :input_to_llm, :string
    field :output_from_llm, :string
    field :output_to_user, :string
    field :input_guardrail, :json
    field :output_guardrail, :json
    field :input_guardrail_triggered, :boolean
    field :output_guardrail_triggered, :boolean

    @desc "Milliseconds from sending the call to Kaapi to its callback"
    field :latency, :integer

    field :contact, :contact do
      resolve(dataloader(Repo))
    end

    field :assistant_config_version, :assistant_config_version do
      resolve(dataloader(Repo))
    end

    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :llm_call_thread do
    field :conversation_id, :string
    field :contact, :contact
    field :last_message_at, :datetime
    field :messages_count, :integer
    field :guardrail_triggered_count, :integer

    @desc "Average latency of the thread's calls, in milliseconds"
    field :latency_avg, :integer

    @desc "Assistant config version that served the thread's latest call"
    field :assistant_config_version, :assistant_config_version

    @desc "The thread's latest 25 calls, oldest first; messagesCount has the full count"
    field :messages, list_of(:llm_call)
  end

  object :llm_call_stats do
    field :incoming_count, :integer
    field :outgoing_count, :integer
    field :input_guardrail_triggered_count, :integer
    field :output_guardrail_triggered_count, :integer
    field :unique_contacts_count, :integer

    @desc "90th percentile latency of calls that got a callback, in milliseconds"
    field :latency_p90, :integer
  end

  input_object :llm_call_filter do
    field :date_range, :date_range_input

    @desc "Match the contact by name or phone"
    field :term, :string

    @desc "Only calls where the input or output guardrail triggered"
    field :guardrail_triggered, :boolean

    @desc "Only calls that failed or got no response"
    field :has_error, :boolean
  end

  object :llm_call_queries do
    @desc "Stat cards of an assistant's conversation monitor"
    field :llm_call_stats, :llm_call_stats do
      arg(:assistant_id, non_null(:id))
      arg(:filter, :llm_call_filter)
      middleware(Authorize, :manager)
      resolve(&Resolvers.LlmCalls.llm_call_stats/3)
    end

    @desc "An assistant's LLM calls grouped by conversation, most recently active first"
    field :llm_call_threads, list_of(:llm_call_thread) do
      arg(:assistant_id, non_null(:id))
      arg(:filter, :llm_call_filter)
      arg(:opts, :opts)
      middleware(Authorize, :manager)
      resolve(&Resolvers.LlmCalls.llm_call_threads/3)
    end

    @desc "An assistant's LLM calls, newest first"
    field :llm_calls, list_of(:llm_call) do
      arg(:assistant_id, non_null(:id))
      arg(:filter, :llm_call_filter)
      arg(:opts, :opts)
      middleware(Authorize, :manager)
      resolve(&Resolvers.LlmCalls.llm_calls/3)
    end
  end
end
