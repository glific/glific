defmodule GlificWeb.Schema.Phase.OperationNameTest do
  use GlificWeb.ConnCase

  import Mock

  require Logger

  alias Absinthe.Subscription.Local
  alias GlificWeb.Schema.Phase.OperationName

  setup do
    Logger.reset_metadata()
    :ok
  end

  describe "over HTTP /api" do
    defp post_graphql(conn, user, body) do
      conn
      |> api_auth_conn(user)
      |> post("/api", body)
      |> json_response(200)
    end

    test "puts the operation name parsed from the document into Logger metadata", %{
      conn: conn,
      manager: manager
    } do
      post_graphql(conn, manager, %{query: "query listTags { tags { id } }"})

      assert Logger.metadata()[:graphql_operation] == "listTags"
    end

    test "uses the operation selected by operationName", %{conn: conn, manager: manager} do
      post_graphql(conn, manager, %{
        query: "query first { __typename } query second { __typename }",
        operationName: "second"
      })

      assert Logger.metadata()[:graphql_operation] == "second"
    end

    test "names an anonymous operation after its top-level field, not its alias", %{
      conn: conn,
      manager: manager
    } do
      post_graphql(conn, manager, %{query: "{ myTags: tags { id } }"})

      assert Logger.metadata()[:graphql_operation] == "tags"
    end
  end

  describe "AppSignal trace name over the websocket pipeline" do
    defp span_names(document, pipeline \\ OperationName.socket_pipeline(GlificWeb.Schema, [])) do
      with_mocks [
        {Appsignal.Tracer, [:passthrough],
         current_span: fn -> :operation_span end, root_span: fn -> :root_span end},
        {Appsignal.Span, [:passthrough],
         set_name: fn span, _name ->
           send(self(), {:named_with_metadata, Logger.metadata()[:graphql_operation]})
           span
         end,
         set_name_if_nil: fn span, _name -> span end}
      ] do
        Absinthe.Pipeline.run(document, pipeline)

        for {_pid, {Appsignal.Span, function, [span, name]}, _result} <-
              call_history(Appsignal.Span),
            function in [:set_name, :set_name_if_nil],
            do: {function, span, name}
      end
    end

    test "renames the operation span and names the root span only if unnamed" do
      assert span_names("query socketQuery { __typename }") == [
               {:set_name, :operation_span, "socketQuery"},
               {:set_name_if_nil, :root_span, "socketQuery"}
             ]

      assert_received {:named_with_metadata, "socketQuery"}
    end

    test "clears the name once the operation finishes, so the next one is not logged under it" do
      span_names("query first { __typename }")
      assert Logger.metadata()[:graphql_operation] == nil

      span_names("query second { __typename }")
      assert_received {:named_with_metadata, "second"}
      assert Logger.metadata()[:graphql_operation] == nil
    end

    test "names a subscription's span without leaving its name in Logger metadata", %{
      manager: manager
    } do
      Logger.metadata(graphql_operation: "previousOperation")

      subscribe_pipeline =
        OperationName.socket_pipeline(GlificWeb.Schema,
          context: %{pubsub: GlificWeb.Endpoint, current_user: manager}
        )

      document =
        ~s|subscription { sentMessage(organizationId: "#{manager.organization_id}") { id } }|

      assert span_names(document, subscribe_pipeline) == [
               {:set_name, :operation_span, "sentMessage"},
               {:set_name_if_nil, :root_span, "sentMessage"}
             ]

      assert_received {:named_with_metadata, nil}
      assert Logger.metadata()[:graphql_operation] == nil
    end

    test "names an anonymous operation after its top-level fields" do
      assert span_names("{ __typename __schema { queryType { name } } }") == [
               {:set_name, :operation_span, "__typename,__schema"},
               {:set_name_if_nil, :root_span, "__typename,__schema"}
             ]
    end

    test "leaves an operation with no top-level field alone and clears a previous name" do
      Logger.metadata(graphql_operation: "previousOperation")

      assert span_names("{ ... on RootQueryType { __typename } }") == []
      assert Logger.metadata()[:graphql_operation] == nil
    end

    test "leaves a document that does not parse alone, clearing a previous name" do
      Logger.metadata(graphql_operation: "previousOperation")

      assert span_names("query broken {") == []
      assert Logger.metadata()[:graphql_operation] == nil
    end

    test "leaves the publisher's span and metadata alone when a subscription is published" do
      Logger.metadata(graphql_operation: "createAndSendMessage")

      subscription_document = %{
        initial_phases: OperationName.socket_pipeline(GlificWeb.Schema, [])
      }

      publish_pipeline = Local.pipeline(subscription_document, %{})

      assert span_names("query socketQuery { __typename }", publish_pipeline) == []
      assert Logger.metadata()[:graphql_operation] == "createAndSendMessage"
    end
  end
end
