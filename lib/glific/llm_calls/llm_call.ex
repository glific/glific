defmodule Glific.LlmCalls.LlmCall do
  @moduledoc """
  A Kaapi LLM call made from a flow node, inserted when it is sent and completed when Kaapi
  posts its callback.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias __MODULE__

  alias Glific.{
    Assistants.Assistant,
    Assistants.AssistantConfigVersion,
    Contacts.Contact,
    Flows.Flow,
    Partners.Organization
  }

  @required_fields [:organization_id, :flow_id, :contact_id]
  @optional_fields [
    :success,
    :error,
    :provider_response_id,
    :conversation_id,
    :provider,
    :model,
    :input_from_user,
    :input_to_llm,
    :output_from_llm,
    :output_to_user,
    :input_guardrail,
    :output_guardrail,
    :tokens,
    :assistant_id,
    :assistant_config_version_id,
    :latency,
    :input_guardrail_triggered,
    :output_guardrail_triggered
  ]

  @type t() :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: non_neg_integer | nil,
          success: boolean() | nil,
          error: String.t() | nil,
          provider_response_id: String.t() | nil,
          conversation_id: String.t() | nil,
          provider: String.t() | nil,
          model: String.t() | nil,
          input_from_user: String.t() | nil,
          input_to_llm: String.t() | nil,
          output_from_llm: String.t() | nil,
          output_to_user: String.t() | nil,
          input_guardrail: [map()] | nil,
          output_guardrail: [map()] | nil,
          tokens: map() | nil,
          latency: non_neg_integer() | nil,
          input_guardrail_triggered: boolean(),
          output_guardrail_triggered: boolean(),
          assistant_id: non_neg_integer | nil,
          assistant: Assistant.t() | Ecto.Association.NotLoaded.t() | nil,
          assistant_config_version_id: non_neg_integer | nil,
          assistant_config_version:
            AssistantConfigVersion.t() | Ecto.Association.NotLoaded.t() | nil,
          flow_id: non_neg_integer | nil,
          flow: Flow.t() | Ecto.Association.NotLoaded.t() | nil,
          contact_id: non_neg_integer | nil,
          contact: Contact.t() | Ecto.Association.NotLoaded.t() | nil,
          organization_id: non_neg_integer | nil,
          organization: Organization.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "llm_calls" do
    field :success, :boolean
    field :error, :string
    field :provider_response_id, :string
    field :conversation_id, :string
    field :provider, :string
    field :model, :string
    field :input_from_user, :string
    field :input_to_llm, :string
    field :output_from_llm, :string
    field :output_to_user, :string
    field :input_guardrail, {:array, :map}
    field :output_guardrail, {:array, :map}
    field :tokens, :map
    field :latency, :integer
    field :input_guardrail_triggered, :boolean, default: false
    field :output_guardrail_triggered, :boolean, default: false

    belongs_to :assistant, Assistant
    belongs_to :assistant_config_version, AssistantConfigVersion
    belongs_to :flow, Flow
    belongs_to :contact, Contact
    belongs_to :organization, Organization

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Standard changeset pattern we use for all data types"
  @spec changeset(LlmCall.t(), map()) :: Ecto.Changeset.t()
  def changeset(llm_call, attrs) do
    llm_call
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> foreign_key_constraint(:assistant_id)
    |> foreign_key_constraint(:assistant_config_version_id)
    |> foreign_key_constraint(:flow_id)
    |> foreign_key_constraint(:contact_id)
    |> foreign_key_constraint(:organization_id)
  end
end
