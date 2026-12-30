defmodule GlificWeb.Schema.AIEvaluationTest do
  @moduledoc """
  Role checks for the AI evaluation queries and mutations, which back manager-only screens.
  """

  use GlificWeb.ConnCase
  use Wormwood.GQLCase

  load_gql(:list, GlificWeb.Schema, "assets/gql/ai_evaluations/list_ai_evaluations.gql")
  load_gql(:count, GlificWeb.Schema, "assets/gql/ai_evaluations/count_ai_evaluations.gql")
  load_gql(:scores, GlificWeb.Schema, "assets/gql/ai_evaluations/get_evaluation_scores.gql")
  load_gql(:golden_qas, GlificWeb.Schema, "assets/gql/ai_evaluations/list_golden_qas.gql")
  load_gql(:golden_qa, GlificWeb.Schema, "assets/gql/ai_evaluations/get_golden_qa_dataset.gql")
  load_gql(:kaapi_models, GlificWeb.Schema, "assets/gql/ai_evaluations/list_kaapi_models.gql")
  load_gql(:create_golden_qa, GlificWeb.Schema, "assets/gql/ai_evaluations/create_golden_qa.gql")

  load_gql(
    :create_evaluation,
    GlificWeb.Schema,
    "assets/gql/ai_evaluations/create_evaluation.gql"
  )

  load_gql(:improve_prompt, GlificWeb.Schema, "assets/gql/ai_evaluations/improve_prompt.gql")

  @upload %Plug.Upload{path: "/dev/null", filename: "golden.csv", content_type: "text/csv"}

  defp assert_unauthorized({:ok, query_data}) do
    assert [%{message: "Unauthorized"}] = query_data[:errors]
  end

  test "staff and users without a role are refused every AI evaluation operation", %{
    staff: staff
  } do
    no_role = Glific.Fixtures.user_fixture(%{roles: ["none"]})

    for user <- [staff, no_role] do
      assert_unauthorized(auth_query_gql_by(:list, user, variables: %{}))
      assert_unauthorized(auth_query_gql_by(:count, user, variables: %{}))
      assert_unauthorized(auth_query_gql_by(:scores, user, variables: %{"id" => 1}))
      assert_unauthorized(auth_query_gql_by(:golden_qas, user, variables: %{}))
      assert_unauthorized(auth_query_gql_by(:golden_qa, user, variables: %{"id" => 1}))
      assert_unauthorized(auth_query_gql_by(:kaapi_models, user, variables: %{}))

      assert_unauthorized(
        query_gql_by(:create_golden_qa,
          variables: %{
            "input" => %{"name" => "set", "file" => "golden", "duplicationFactor" => 1}
          },
          context: %{
            current_user: user,
            __absinthe_plug__: %{uploads: %{"golden" => @upload}}
          }
        )
      )

      assert_unauthorized(
        auth_query_gql_by(:create_evaluation, user,
          variables: %{
            "input" => %{"goldenQaId" => 1, "evaluationName" => "run", "configId" => 1}
          }
        )
      )

      assert_unauthorized(
        auth_query_gql_by(:improve_prompt, user, variables: %{"evaluationId" => 1})
      )
    end
  end

  test "a manager can list AI evaluations", %{manager: manager} do
    assert {:ok, query_data} = auth_query_gql_by(:list, manager, variables: %{})
    assert query_data[:errors] == nil
    assert is_list(get_in(query_data, [:data, "aiEvaluations"]))
  end
end
