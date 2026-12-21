defmodule GlificWeb.Schema.WrappedTypes do
  @moduledoc """
  GraphQL Representation of an organization's year in review
  """
  use Absinthe.Schema.Notation

  alias GlificWeb.{
    Resolvers,
    Schema.Middleware.Authorize
  }

  object :wrapped_flow do
    field :id, :id
    field :name, :string
    field :contacts, :integer
    field :messages, :integer
  end

  object :wrapped_template do
    field :label, :string
    field :sends, :integer
  end

  object :wrapped_person do
    field :name, :string
    field :phone, :string
    field :messages, :integer
  end

  object :wrapped do
    field :year, :integer
    field :source, :string
    field :complete, :boolean

    field :messages, :integer
    field :inbound, :integer
    field :outbound, :integer
    field :hsm, :integer
    field :new_contacts, :integer
    field :flows_started, :integer
    field :flows_completed, :integer
    field :messages_percentile, :integer

    field :busiest_month, :date
    field :busiest_month_messages, :integer
    field :busiest_day, :date
    field :busiest_day_messages, :integer
    field :busiest_hour, :integer

    field :contacts_reached, :integer
    field :contacts_responded, :integer
    field :top_flows, list_of(:wrapped_flow)
    field :top_templates, list_of(:wrapped_template)
    field :top_contact, :wrapped_person
    field :top_staff, :wrapped_person
  end

  object :glific_wrapped_queries do
    @desc "Get the organization's year in review"
    field :wrapped, :wrapped do
      arg(:year, :integer)
      middleware(Authorize, :staff)
      resolve(&Resolvers.Wrapped.wrapped/3)
    end
  end
end
