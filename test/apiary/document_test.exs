defmodule Apiary.DocumentTest do
  @moduledoc """
  Reading an OpenAPI document into what a client needs to make a call.

  Tested against a real document rather than a fixture: a fixture
  would be shaped like the implementation's own assumptions. The one
  used here has the three things that make this non-trivial -- `$ref`
  parameters, a `{curly}` path template, and operations at several
  paths.

  What comes out is per-operation: where to send it, and a table saying
  where each parameter goes. The partitioning itself is
  `Apiary.Operation`'s job.
  """
  use ExUnit.Case, async: true

  alias Apiary.Document

  @spec_path "test/fixtures/openapi.yaml"

  setup_all do
    %{doc: Document.from_file!(@spec_path)}
  end

  describe "the operations it finds" do
    test "every one the document declares", %{doc: doc} do
      ids = doc.operations |> Map.values() |> Enum.map(& &1.operation_id) |> Enum.sort()

      assert ids == ~w[agents calendar sessions trace]a
    end

    test "and nothing from a path item's non-verb keys" do
      # `parameters`, `summary`, `servers` and the rest sit beside the
      # verbs in a path item. Each would become a bogus operation if the
      # walk did not filter by verb -- and asserting that what WAS found
      # has a valid verb does not catch that, since a mis-filtered key
      # would just be given one.
      yaml = """
      openapi: 3.1.0
      info:
        title: Tiny
        version: "1.0"
      servers:
        - url: https://example.test
      paths:
        /thing:
          summary: a thing
          description: with prose beside its verbs
          servers:
            - url: https://override.test
          parameters:
            - name: shared
              in: query
          get:
            operationId: getThing
      """

      doc = Document.from_string!(yaml, content_type: "application/yaml")

      assert %{getThing: %{operation_id: :getThing}} = doc.operations
      assert map_size(doc.operations) == 1
    end

    test "looked up by operationId", %{doc: doc} do
      assert {:ok, operation} = Document.fetch(doc, :trace)
      assert operation.operation_id == :trace
    end

    test "and an id the document does not declare is not found", %{doc: doc} do
      assert Document.fetch(doc, :definitelyNotAnOperation) == :error
    end
  end

  describe "where a call goes" do
    test "the verb and the path template, verbatim", %{doc: doc} do
      {:ok, operation} = Document.fetch(doc, :trace)

      assert operation.verb == :get
      # Left in OpenAPI's own {curly} form: Req substitutes it natively
      # with path_params_style: :curly, so nothing here has to parse it.
      assert operation.path == "/agents/{agent_id}/trace"
    end

    test "and the server the document names", %{doc: doc} do
      {:ok, operation} = Document.fetch(doc, :agents)

      assert operation.server == "/api/v1"
    end
  end

  describe "the parameter table" do
    test "resolves a $ref to the parameter it points at", %{doc: doc} do
      # Every path here declares its agent_id as
      # `$ref: "#/components/parameters/AgentId"`, so without resolution
      # there is no name and no location to route by. A required param
      # lands in the `required` table, keyed by name, valued by location.
      {:ok, operation} = Document.fetch(doc, :trace)

      assert operation.required[:agent_id] == :path
    end

    test "and reads an inline parameter's own location", %{doc: doc} do
      {:ok, operation} = Document.fetch(doc, :trace)

      assert operation.optional[:session_id] == :query
      assert operation.optional[:include_blobs] == :query
    end

    test "keyed by name, so a caller's flat map can be routed by it", %{doc: doc} do
      {:ok, operation} = Document.fetch(doc, :trace)

      names = Map.keys(operation.required) ++ Map.keys(operation.optional)

      assert Enum.sort(names) == ~w[agent_id include_blobs session_id]a
    end

    test "an operation with no parameters has an empty table", %{doc: doc} do
      {:ok, operation} = Document.fetch(doc, :agents)

      assert operation.required == %{}
      assert operation.optional == %{}
    end
  end

  describe "a request body" do
    test "is absent when the operation declares none", %{doc: doc} do
      # Every operation in the document under test is a GET.
      {:ok, operation} = Document.fetch(doc, :trace)

      refute operation.body
    end
  end

  describe "a document that cannot be read" do
    defp tiny(paths) do
      """
      openapi: 3.1.0
      info:
        title: Tiny
        version: "1.0"
      servers:
        - url: https://example.test
      paths:
      #{paths}
      """
    end

    defp read(paths), do: Document.from_string!(tiny(paths), content_type: "application/yaml")

    test "a remote $ref is refused rather than fetched" do
      # Following one would mean an HTTP request during compilation,
      # which needs a cache and a failure story of its own.
      paths = """
        /thing:
          get:
            operationId: getThing
            parameters:
              - $ref: "https://example.test/params.yaml#/Thing"
      """

      assert_raise ArgumentError, fn -> read(paths) end
    end

    test "a parameter missing its name or location says which" do
      paths = """
        /thing:
          get:
            operationId: getThing
            parameters:
              - description: no name, no in
      """

      assert_raise ArgumentError, ~r/needs a `name` and an `in`/, fn -> read(paths) end
    end

    test "a location that is not one of the four is named" do
      paths = """
        /thing:
          get:
            operationId: getThing
            parameters:
              - name: thing
                in: telepathy
      """

      assert_raise ArgumentError, ~r/unknown `in`/, fn -> read(paths) end
    end

    test "an operation with no operationId is located" do
      # Nothing could call it, so a document declaring one is a mistake
      # worth reporting with the path and verb that has it.
      paths = """
        /thing:
          get:
            description: anonymous
      """

      assert_raise ArgumentError, ~r{get at /thing}, fn -> read(paths) end
    end

    test "a document naming no server" do
      yaml = """
      openapi: 3.1.0
      info:
        title: Tiny
        version: "1.0"
      paths:
        /thing:
          get:
            operationId: getThing
      """

      assert_raise ArgumentError, ~r/at least one server/, fn ->
        Document.from_string!(yaml, content_type: "application/yaml")
      end
    end

    test "and a document with no paths at all" do
      yaml = """
      openapi: 3.1.0
      info:
        title: Tiny
        version: "1.0"
      """

      assert_raise ArgumentError, ~r/`paths`/, fn ->
        Document.from_string!(yaml, content_type: "application/yaml")
      end
    end
  end

  describe "reading a document" do
    test "from a string, when the content type says which decoder" do
      yaml = """
      openapi: 3.1.0
      info:
        title: Tiny
        version: "1.0"
      servers:
        - url: https://example.test
      paths:
        /thing:
          post:
            operationId: makeThing
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
            responses:
              "200":
                description: ok
      """

      doc = Document.from_string!(yaml, content_type: "application/yaml")

      assert {:ok, operation} = Document.fetch(doc, :makeThing)
      assert operation.verb == :post
      assert operation.server == "https://example.test"
      assert operation.body == :json
      assert operation.body_required
    end

    test "deducing the decoder from a file's extension" do
      # So a caller names a path and nothing else.
      assert %Document{} = Document.from_file!(@spec_path)
    end

    test "and refusing an extension it cannot decode" do
      # A real file, so what is tested is the extension check rather
      # than File.read! raising Enoent first.
      path = Path.join(System.tmp_dir!(), "apiary-#{System.unique_integer([:positive])}.toml")
      File.write!(path, "irrelevant = true")
      on_exit(fn -> File.rm_rf!(path) end)

      assert_raise ArgumentError, fn -> Document.from_file!(path) end
    end
  end
end
