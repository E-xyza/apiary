defmodule Apiary.OperationTest do
  @moduledoc """
  Assembling and issuing a request from an operation and a flat params
  map.

  Driven through Req's `plug:` option, which replaces the network with a
  function that receives the fully-built `Plug.Conn`. So these assert on
  the WIRE request -- the method, the path with its curly params
  substituted, the query string, the headers, the decoded body -- rather
  than on a `%Req.Request{}` struct. The struct is assembled before Req's
  steps run; the steps are where a path gets expanded and a step-appended
  header lands, so only the sent request shows they composed.

  The document used here carries one of each parameter location plus a
  JSON body, so a single operation exercises the whole partition.
  """
  use ExUnit.Case, async: true

  alias Apiary.Document
  alias Apiary.Operation

  @spec_yaml """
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
          - name: units
            in: query
            required: false
        requestBody:
          content:
            application/json:
              schema:
                type: object
        responses:
          "200":
            description: ok
  """

  setup do
    doc = Document.from_string!(@spec_yaml, content_type: "application/yaml")
    {:ok, operation} = Document.fetch(doc, :computeMatrix)

    # Capture the conn the plug receives, so a test can assert on it.
    test = self()

    plug = fn conn ->
      send(test, {:conn, conn})
      Plug.Conn.send_resp(conn, 200, "{}")
    end

    %{operation: operation, plug: plug, context: %Apiary.StampContext{value: "ok"}}
  end

  defp sent, do: receive(do: ({:conn, conn} -> conn))

  describe "the request that goes out" do
    test "uses the operation's verb and server", ctx do
      {:ok, _} = call(ctx, %{project: "p1", body: %{}})
      conn = sent()

      assert conn.method == "POST"
      assert conn.host == "routes.example.test"
      assert conn.scheme == :https
    end

    test "substitutes the path parameter into the template", ctx do
      {:ok, _} = call(ctx, %{project: "p1", body: %{}})

      assert sent().request_path == "/projects/p1/matrix"
    end

    test "puts a query parameter in the query string, not the path", ctx do
      {:ok, _} = call(ctx, %{project: "p1", units: "METRIC", body: %{}})
      conn = sent()

      assert conn.query_params["units"] == "METRIC"
      refute conn.request_path =~ "METRIC"
    end

    test "sends the body as JSON", ctx do
      {:ok, _} = call(ctx, %{project: "p1", body: %{"origins" => ["a"]}})
      conn = sent()

      assert conn.body_params == %{"origins" => ["a"]}
      assert ["application/json" <> _] = Plug.Conn.get_req_header(conn, "content-type")
    end

    test "omits a query parameter that was not supplied", ctx do
      {:ok, _} = call(ctx, %{project: "p1", body: %{}})

      refute Map.has_key?(sent().query_params, "units")
    end
  end

  describe "a $ref parameter" do
    # A parameter given as `$ref: "#/components/parameters/..."` says
    # nothing about itself -- no name, no `in` -- until the pointer is
    # followed to the component it names. So reading the document has to
    # resolve it before the parameter can be routed at all.
    @ref_yaml """
    openapi: 3.1.0
    info:
      title: Ref
      version: "1.0"
    servers:
      - url: https://routes.example.test
    paths:
      /agents/{agent_id}/trace:
        get:
          operationId: trace
          parameters:
            - $ref: "#/components/parameters/AgentId"
          responses:
            "200":
              description: ok
    components:
      parameters:
        AgentId:
          name: agent_id
          in: path
          required: true
          schema:
            type: string
    """

    setup do
      doc = Document.from_string!(@ref_yaml, content_type: "application/yaml")
      {:ok, operation} = Document.fetch(doc, :trace)

      test = self()

      plug = fn conn ->
        send(test, {:conn, conn})
        Plug.Conn.send_resp(conn, 200, "{}")
      end

      %{operation: operation, plug: plug, context: %Apiary.StampContext{value: "ok"}}
    end

    test "is resolved to the parameter it points at, with its location", ctx do
      # AgentId is `in: path` and required, so the resolved param lands
      # in the required table keyed by its own name, valued by location.
      assert ctx.operation.required[:agent_id] == :path
    end

    test "and the resolved param routes into the path template", ctx do
      # End to end: a path param only substitutes if resolution gave it
      # the `:path` location, so this fails too if the $ref is left raw.
      {:ok, _} = call(ctx, %{agent_id: "a1"})

      assert sent().request_path == "/agents/a1/trace"
    end
  end

  describe "the context" do
    test "gets to modify the request before it is sent", ctx do
      {:ok, _} =
        call(%{ctx | context: %Apiary.StampContext{value: "seen"}}, %{
          project: "p1",
          body: %{}
        })

      assert Plug.Conn.get_req_header(sent(), "x-apiary-stamp") == ["seen"]
    end
  end

  describe "a call it refuses before sending" do
    test "a key matching no parameter and no body field" do
      # A typo for a real parameter. Sending it would be ignored upstream
      # or rejected after billing, so it is refused here, named.
      ctx = refuse_ctx()

      assert {:error, exception} = call(ctx, %{project: "p1", unit: "METRIC"})
      assert Exception.message(exception) =~ "unit"
    end

    test "a missing required parameter" do
      ctx = refuse_ctx()

      assert {:error, error} = call(ctx, %{body: %{}})
      assert Exception.message(error) =~ "project"
    end

    test "a `body` key when the operation declares no request body" do
      # No requestBody on this operation, so a body is not its to take.
      no_body = """
      openapi: 3.1.0
      info: {title: T, version: "1.0"}
      servers: [{url: https://x.test}]
      paths:
        /thing:
          get:
            operationId: getThing
      """

      doc = Document.from_string!(no_body, content_type: "application/yaml")
      {:ok, operation} = Document.fetch(doc, :getThing)

      ctx = %{refuse_ctx() | operation: operation}

      assert {:error, error} = call(ctx, %{body: %{}})
      assert Exception.message(error) =~ "doesn't allow bodies"
    end
  end

  # Issue the call through Req's plug adapter, so nothing touches the
  # network. This mirrors the send path the generated function inlines:
  # build the request from the operation, append the context as a request
  # step, then send.
  defp call(ctx, params) do
    ctx.operation
    |> Operation.request(params)
    |> Req.Request.append_request_steps(
      apiary_context: {Apiary.Context, :prepare_req, [ctx.context]}
    )
    |> Req.request(plug: ctx.plug)
  rescue
    err -> {:error, err}
  end

  defp refuse_ctx do
    doc = Document.from_string!(@spec_yaml, content_type: "application/yaml")
    {:ok, operation} = Document.fetch(doc, :computeMatrix)
    %{operation: operation, context: %Apiary.StampContext{value: "x"}, plug: fn c -> c end}
  end
end
