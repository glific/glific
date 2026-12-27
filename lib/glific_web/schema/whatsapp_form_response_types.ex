defmodule GlificWeb.Schema.WhatsappFormResponseTypes do
  @moduledoc """
  GraphQL Representation of Glific's WhatsApp Form Response DataType
  """
  use Absinthe.Schema.Notation

  alias GlificWeb.Resolvers

  object :whatsapp_form_response do
    field :id, :id
    field :contact_id, :id

    field :raw_response, :json do
      resolve(&Resolvers.Messages.signed_media_content/3)
    end

    field :whatsapp_form_id, :id
    field :submitted_at, :string
    field :inserted_at, :datetime
    field :updated_at, :datetime
  end
end
