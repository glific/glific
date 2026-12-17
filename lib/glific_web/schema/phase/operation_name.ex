defmodule GlificWeb.Schema.Phase.OperationName do
  @moduledoc """
  Tags the GraphQL operation being run with its name: `graphql_operation` in `Logger` metadata,
  and the AppSignal trace name. The name comes from the parsed document, so it is set even when
  the client sends no `operationName`, which `absinthe_graphql_ws` never passes on. An anonymous
  operation is named after its top-level fields.
  """

  use Absinthe.Phase

  alias Absinthe.Blueprint
  alias Absinthe.Phase
  alias Absinthe.Pipeline
  alias Appsignal.Span
  alias Appsignal.Tracer

  @doc """
  The `Absinthe.Plug` pipeline (HTTP `/api`) with this phase added.
  """
  @spec plug_pipeline(map(), Keyword.t()) :: Pipeline.t()
  def plug_pipeline(config, pipeline_opts) do
    config
    |> Absinthe.Plug.default_pipeline(pipeline_opts)
    |> with_phase()
  end

  @doc """
  The `Absinthe.GraphqlWS.Socket` pipeline (websocket) with this phase added.
  """
  @spec socket_pipeline(Absinthe.Schema.t(), Keyword.t()) :: Pipeline.t()
  def socket_pipeline(schema, options) do
    schema
    |> Absinthe.Pipeline.for_document(options)
    |> with_phase()
  end

  @spec with_phase(Pipeline.t()) :: Pipeline.t()
  defp with_phase(pipeline),
    do: Pipeline.insert_after(pipeline, Phase.Document.CurrentOperation, __MODULE__)

  @impl Absinthe.Phase
  @spec run(Blueprint.t(), Keyword.t()) :: {:ok, Blueprint.t()}
  def run(blueprint, _options) do
    unless publishing?(blueprint) do
      blueprint
      |> Blueprint.current_operation()
      |> operation_name()
      |> case do
        nil -> Logger.metadata(graphql_operation: nil)
        name -> tag(name)
      end
    end

    {:ok, blueprint}
  end

  # Absinthe reruns a subscription's pipeline to publish it, in the publisher's process, where the
  # current span and Logger metadata belong to the publisher (a mutation, a job, a webhook).
  @spec publishing?(Blueprint.t()) :: boolean()
  defp publishing?(%Blueprint{initial_phases: phases}) when is_list(phases) do
    Enum.any?(phases, fn
      {Phase.Telemetry, options} -> options[:event] == [:subscription, :publish, :start]
      _phase -> false
    end)
  end

  defp publishing?(_blueprint), do: false

  # An anonymous operation is named after the top-level fields it selects, e.g. "receivedMessage".
  @spec operation_name(Blueprint.Document.Operation.t() | nil) :: String.t() | nil
  defp operation_name(%{name: name}) when is_binary(name), do: name

  defp operation_name(%{selections: selections}) do
    case for(%Blueprint.Document.Field{name: name} <- selections, do: name) do
      [] -> nil
      field_names -> Enum.join(field_names, ",")
    end
  end

  # A websocket runs every operation in one process, so with no name the previous one is cleared.
  defp operation_name(nil), do: nil

  @spec tag(String.t()) :: any()
  defp tag(name) do
    Logger.metadata(graphql_operation: name)

    # The current span is the one AppSignal's Absinthe instrumentation opened at operation start,
    # already named "graphql" when no operationName was sent. Over the websocket it is also the
    # root, so it must be renamed outright; over HTTP the root belongs to the request.
    Span.set_name(Tracer.current_span(), name)
    Span.set_name_if_nil(Tracer.root_span(), name)
  end
end
