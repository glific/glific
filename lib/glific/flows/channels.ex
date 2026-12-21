defmodule Glific.Flows.Channels do
  @moduledoc """
  Dispatches flow validation to the module that owns a channel's refusals.

  `Node` and `Action` call this; they never name a channel implementation. A channel with no
  module registered refuses nothing, so the enum can grow ahead of its rules.
  """

  alias Glific.Flows.Channels.Web

  @channels %{web: Web}

  @doc """
  Refuses the work on this node that the flow's channel cannot run.
  """
  @spec validate(atom(), map(), list()) :: list()
  def validate(channel, node, errors) do
    case Map.get(@channels, channel) do
      nil -> errors
      module -> module.validate_node(node, errors)
    end
  end

  @doc """
  Refuses the work across a flow's nodes that the channel cannot run, running no other validation.
  """
  @spec validate_nodes(atom(), list()) :: list()
  def validate_nodes(channel, nodes) do
    if Map.has_key?(@channels, channel),
      do: Enum.reduce(nodes, [], &validate(channel, &1, &2)),
      else: []
  end

  @doc """
  Refuses the work in a saved flow definition that the channel cannot run.

  Reads the raw definition rather than loading the flow, because loading processes templates and
  records a notification for each missing one: an advisory check must not write.
  """
  @spec validate_definition(atom(), map()) :: list()
  def validate_definition(channel, definition) do
    nodes = Enum.map(definition["nodes"] || [], &node_from_definition/1)
    validate_nodes(channel, nodes)
  end

  @spec node_from_definition(map()) :: map()
  defp node_from_definition(node) do
    %{
      uuid: node["uuid"],
      actions: Enum.map(node["actions"] || [], &action_from_definition(&1, node["uuid"])),
      router: node["router"] && %{operand: node["router"]["operand"]}
    }
  end

  @spec action_from_definition(map(), Ecto.UUID.t() | nil) :: map()
  defp action_from_definition(action, node_uuid) do
    %{
      type: action["type"],
      url: action["url"],
      is_template: is_map(action["templating"]) and map_size(action["templating"]) > 0,
      node_uuid: node_uuid
    }
  end
end
