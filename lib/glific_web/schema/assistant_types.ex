defmodule GlificWeb.Schema.AssistantTypes do
  @moduledoc """
  GraphQL Representation of Glific's Assistant DataType
  """
  use Absinthe.Schema.Notation

  alias GlificWeb.Resolvers
  alias GlificWeb.Schema.Middleware.Authorize

  object :knowledge_base_result do
    field :knowledge_base, :vector_store
    field :errors, list_of(:input_error)
  end

  object :vector_store do
    field :id, :id
    field :knowledge_base_version_id, :string
    field :vector_store_id, :string
    field :name, :string

    field :files, list_of(:file_info) do
      resolve(&Resolvers.Assistants.list_files/3)
    end

    field :size, :string do
      resolve(&Resolvers.Assistants.calculate_vector_store_size/3)
    end

    field :status, :string
    field :legacy, :boolean

    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :file_info do
    field :id, :string
    field :name, :string
    field :uploaded_at, :string
    field :file_size, :integer
  end

  object :file_result do
    field :file_id, :string
    field :filename, :string
    field :uploaded_at, :string
    field :file_size, :integer
    field :signed_url, :string
    field :errors, list_of(:input_error)
  end

  object :kaapi_assistant_result do
    field :assistant, :kaapi_assistant
    field :errors, list_of(:input_error)
  end

  object :kaapi_assistant do
    field :id, :id
    field :name, :string
    field :description, :string
    field :kaapi_uuid, :string
    field :assistant_display_id, :string
    field :assistant_id, :string
    field :active_config_version_id, :string
    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :assistant_result do
    field :assistant, :assistant
    field :errors, list_of(:input_error)
  end

  object :assistant_config_version do
    field :id, :id
    field :major_version, :integer
    field :minor_version, :integer

    field :version_label, :string do
      resolve(&Resolvers.Assistants.version_label/3)
    end

    field :model, :string
    field :prompt, :string
    field :settings, :json
    field :input_guardrails, :json
    field :output_guardrails, :json
    field :status, :string
    field :is_live, :boolean
    field :description, :string
    field :deprecated_at, :datetime
    field :deprecation_reason, :string

    field :vector_store, :vector_store do
      resolve(&Resolvers.Assistants.resolve_vector_store/3)
    end

    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :set_live_version_result do
    field :assistant, :live_version_assistant
    field :errors, list_of(:input_error)
  end

  object :live_version_assistant do
    field :id, :id
    field :active_config_version_id, :id
    field :live_version_label, :string
  end

  object :assistant do
    field :id, :id
    field :assistant_display_id, :string
    field :name, :string
    field :assistant_id, :string
    field :model, :string
    field :instructions, :string
    field :temperature, :float
    field :effort, :string
    field :settings, :json
    field :input_guardrails, :json
    field :output_guardrails, :json
    field :status, :string
    field :new_version_in_progress, :boolean
    field :live_version_label, :string
    field :legacy, :boolean
    field :clone_status, :string
    field :active_config_version_id, :id
    field :last_evaluation_summary, :json

    field :vector_store, :vector_store do
      resolve(&Resolvers.Assistants.resolve_vector_store/3)
    end

    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :clone_result do
    field :message, :string
    field :errors, list_of(:input_error)
  end

  input_object :vector_store_input do
    field :name, :string
  end

  input_object :assistant_input do
    field :name, :string
    field :model, :string
    field :instructions, :string
    field :description, :string
    field :temperature, :float
    field :effort, :string
    field :settings, :json
    field :input_guardrails, :json
    field :output_guardrails, :json
    field :knowledge_base_version_id, :string
  end

  input_object :file_info_input do
    field :file_id, :string
    field :filename, :string
    field :uploaded_at, :string
    field :file_size, :integer
  end

  @desc "Filtering options for VectorStore"
  input_object :vector_store_filter do
    @desc "Match the name"
    field(:name, :string)
  end

  @desc "Filtering options for Assistants"
  input_object :assistant_filter do
    @desc "Match the name"
    field(:name, :string)

    @desc "Match the name or assistant display ID"
    field(:name_or_assistant_id, :string)
  end

  object :knowledge_base_version_update do
    field :id, :id
    field :knowledge_base_id, :id
    field :version_number, :integer
    field :status, :string
    field :size, :integer
    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :assistant_config_version_for_evals do
    field :id, :id
    field :assistant_id, :id
    field :kaapi_uuid, :string
    field :major_version, :integer
    field :minor_version, :integer
    field :kaapi_version_number, :integer
    field :description, :string
    field :prompt, :string
    field :provider, :string
    field :model, :string
    field :settings, :json
    field :input_guardrails, :json
    field :output_guardrails, :json
    field :status, :string
    field :assistant_name, :string
    field :failure_reason, :string
    field :deprecated_at, :datetime
    field :deprecation_reason, :string
    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :assistant_mutations do
    @desc "Upload filesearch file"
    field :upload_filesearch_file, :file_result do
      arg(:media, non_null(:upload))
      arg(:target_format, :string)
      arg(:callback_url, :string)
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.upload_file/3)
    end

    @desc "Create Assistant"
    field :create_assistant, :kaapi_assistant_result do
      arg(:input, :assistant_input)
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.create_assistant/3)
    end

    @desc "Delete Assistant"
    field :delete_assistant, :kaapi_assistant_result do
      arg(:id, non_null(:id))
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.delete_assistant/3)
    end

    @desc "Create a Knowledge Base Version"
    field :create_knowledge_base, :knowledge_base_result do
      arg(:media_info, non_null(list_of(non_null(:file_info_input))))
      arg(:id, :id)
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.create_knowledge_base/3)
    end

    @desc "Update Assistant"
    field :update_assistant, :assistant_result do
      arg(:input, :assistant_input)
      arg(:id, non_null(:id))
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.update_assistant/3)
    end

    @desc "Clone an existing Assistant"
    field :clone_assistant, :clone_result do
      arg(:id, non_null(:id))
      arg(:version_id, :id)
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.clone_assistant/3)
    end

    @desc "Set a config version as the live version for an assistant"
    field :set_live_version, :set_live_version_result do
      arg(:assistant_id, non_null(:id))
      arg(:version_id, non_null(:id))
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.set_live_version/3)
    end
  end

  object :assistant_queries do
    @desc "Get Assistant"
    field :assistant, :assistant_result do
      arg(:id, non_null(:id))
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.get_assistant/3)
    end

    @desc "List Assistants"
    field :assistants, list_of(:assistant) do
      arg(:filter, :assistant_filter)
      arg(:opts, :opts)
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.list_assistants/3)
    end

    @desc "List Assistant Config Versions"
    field :assistant_config_versions, list_of(:assistant_config_version_for_evals) do
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.list_assistant_config_versions/3)
    end

    @desc "Get a count of all assistants filtered by various criteria"
    field :count_assistants, :integer do
      arg(:filter, :assistant_filter)
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.count_assistants/3)
    end

    @desc "List all config versions for an assistant"
    field :assistant_versions, list_of(:assistant_config_version) do
      arg(:assistant_id, non_null(:id))
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.list_assistant_versions/3)
    end

    @desc "Get a knowledge base file's metadata and signed download URL"
    field :get_file, :file_result do
      arg(:file_id, non_null(:string))
      middleware(Authorize, :manager)
      resolve(&Resolvers.Assistants.get_file/3)
    end
  end

  object :assistant_subscriptions do
    @desc "Delivers an assistant config version's status as it changes (e.g. once Kaapi's sync completes)."
    field :assistant_config_version_updated, :assistant_config_version do
      middleware(Authorize, :manager)

      config(fn _args, %{context: %{current_user: user}} ->
        {:ok, topic: "#{user.organization_id}"}
      end)

      resolve(fn config_version, _args, _resolution -> {:ok, config_version} end)
    end

    @desc "Delivers a knowledge base version's status as it changes (e.g. once Kaapi's indexing callback arrives)."
    field :knowledge_base_version_updated, :knowledge_base_version_update do
      middleware(Authorize, :manager)

      config(fn _args, %{context: %{current_user: user}} ->
        {:ok, topic: "#{user.organization_id}"}
      end)

      resolve(fn knowledge_base_version, _args, _resolution -> {:ok, knowledge_base_version} end)
    end
  end
end
