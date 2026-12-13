defmodule ApiaryTest do
  @moduledoc """
  The macro: one function per `operationId`, emitted into the calling
  module.

  This is the whole caller-facing surface. A module invokes
  `functions_from_string/2` (or `functions_from_file/2`) and gets a
  function named exactly as the document spells the operation --
  `computeMatrix`, camelCase kept, because that is the API's own name
  for the thing and an agent sends it as written.

  Each generated function is a thin wrapper over `Apiary.Request.issue/4`
  with the operation baked in, so these tests assert the wrapper reaches
  the right operation by driving it through Req's `plug:` adapter and
  checking the wire request -- the verb, the substituted path, the body.
  The assembly itself is covered by `Apiary.RequestTest`; what is new
  here is that the macro wired the right operation to the right name.
  """
  use ExUnit.Case, async: true

  defmodule Client do
    @moduledoc false
    require Apiary

    Apiary.functions_from_string(
      """
      openapi: 3.1.0
      info:
        title: Matrix
        version: "1.0"
      servers:
        - url: https://routes.example.test
      paths:
        /projects/{project}/matrix:
          post:
            operationId: computeMatrix
            parameters:
              - name: project
                in: path
                required: true
            requestBody:
              content:
                application/json:
                  schema:
                    type: object
            responses:
              "200":
                description: ok
        /ping:
          get:
            operationId: ping
            responses:
              "200":
                description: ok
      """,
      content_type: "application/yaml"
    )
  end

  defmodule CheckedClient do
    @moduledoc false
    require Apiary

    Apiary.functions_from_string(
      """
      openapi: 3.1.0
      info:
        title: Checked
        version: "1.0"
      servers:
        - url: https://routes.example.test
      paths:
        /matrix:
          post:
            operationId: computeMatrix
            parameters:
              - name: units
                in: query
                schema:
                  enum: [metric, imperial]
              - name: note
                in: query
              - $ref: "#/components/parameters/Limit"
            requestBody:
              content:
                application/json:
                  schema:
                    $ref: "#/components/schemas/Matrix"
            responses:
              "200":
                description: ok
      components:
        parameters:
          Limit:
            name: limit
            in: query
            schema:
              type: integer
              maximum: 100
        schemas:
          Matrix:
            type: object
            required: [origins]
            properties:
              origins:
                type: array
                items:
                  type: string
      """,
      content_type: "application/yaml"
    )
  end

  setup do
    test = self()

    plug = fn conn ->
      send(test, {:conn, conn})
      Plug.Conn.send_resp(conn, 200, "{}")
    end

    %{plug: plug, context: %Apiary.StampContext{value: "ok"}}
  end

  defp sent, do: receive(do: ({:conn, conn} -> conn))

  describe "a generated function" do
    test "is named exactly as the document spells the operationId", %{
      plug: plug,
      context: context
    } do
      # camelCase kept. compute_matrix would be a different name than the
      # API uses, and an agent writes the API's name.
      {:ok, _} = Client.computeMatrix(context, %{project: "p1", body: %{}}, plug: plug)

      assert sent().method == "POST"
    end

    test "carries its operation's verb, path and body", %{plug: plug, context: context} do
      {:ok, _} =
        Client.computeMatrix(context, %{project: "p1", body: %{"origins" => ["a"]}}, plug: plug)

      conn = sent()

      assert conn.method == "POST"
      assert conn.request_path == "/projects/p1/matrix"
      assert conn.body_params == %{"origins" => ["a"]}
    end

    test "is emitted once per operation in the document", %{plug: plug, context: context} do
      # Two operations in the spec means two functions; ping is the
      # second, proving the macro iterated rather than emitted one.
      {:ok, _} = Client.ping(context, %{}, plug: plug)

      assert sent().method == "GET"
    end

    test "lets the context prepare the request it wraps", %{plug: plug} do
      {:ok, _} =
        Client.computeMatrix(
          %Apiary.StampContext{value: "seen"},
          %{project: "p1", body: %{}},
          plug: plug
        )

      assert Plug.Conn.get_req_header(sent(), "x-apiary-stamp") == ["seen"]
    end

    test "refuses bad params the same way issue/4 does", %{plug: plug, context: context} do
      assert {:error, exception} =
               Client.computeMatrix(context, %{nope: "x", project: "foo", body: %{}}, plug: plug)

      assert Exception.message(exception) =~ "nope"
    end
  end

  describe "schema checking" do
    # A request that the document already says is wrong would only be
    # refused upstream, possibly after billing. So it is refused here,
    # before anything is sent.

    test "sends a body and query params that match their schemas", %{
      plug: plug,
      context: context
    } do
      {:ok, _} =
        CheckedClient.computeMatrix(
          context,
          %{units: "metric", body: %{"origins" => ["a"]}},
          plug: plug
        )

      assert sent().body_params == %{"origins" => ["a"]}
    end

    test "refuses a body that does not match, following its $ref", %{
      plug: plug,
      context: context
    } do
      assert {:error, exception} =
               CheckedClient.computeMatrix(context, %{body: %{"origins" => "a"}}, plug: plug)

      assert Exception.message(exception) =~ "body"
      refute_received {:conn, _}
    end

    test "refuses a query param that does not match", %{plug: plug, context: context} do
      assert {:error, exception} =
               CheckedClient.computeMatrix(
                 context,
                 %{units: "furlongs", body: %{"origins" => []}},
                 plug: plug
               )

      assert Exception.message(exception) =~ "units"
      refute_received {:conn, _}
    end

    test "checks a query param defined by $ref against its schema", %{
      plug: plug,
      context: context
    } do
      # The schema lives under the components entry the $ref names, not
      # under the operation, so finding it means following the ref.
      {:ok, _} =
        CheckedClient.computeMatrix(context, %{limit: 10, body: %{"origins" => []}}, plug: plug)

      assert sent().query_params == %{"limit" => "10"}

      assert {:error, exception} =
               CheckedClient.computeMatrix(
                 context,
                 %{limit: 500, body: %{"origins" => []}},
                 plug: plug
               )

      assert Exception.message(exception) =~ "limit"
      refute_received {:conn, _}
    end

    test "leaves a query param with no schema unchecked", %{plug: plug, context: context} do
      {:ok, _} =
        CheckedClient.computeMatrix(context, %{note: 42, body: %{"origins" => []}}, plug: plug)

      assert sent().query_params == %{"note" => "42"}
    end
  end
end
