defmodule Apiary.Document do
  @moduledoc """
  An OpenAPI document, read into what a client needs to make a call.

  The reading half of `Apiary`. Where `Apical` walks the same document to
  build a router -- routes, parameter extraction, dispatch -- this walks
  it to answer the outbound questions: which verb and path, against which
  server, and **where does each parameter go**.

  That last one is the whole job. `Req` wants values already sorted by
  destination (`path_params:`, `params:`, headers, body); only the
  document knows which is which. So each operation carries a table
  keyed by parameter name, and `Apiary.Request` routes a caller's flat
  map through it.

  ## What it resolves

  **`$ref` parameters**, which must be followed before a `name` or `in`
  is readable at all -- `#/components/parameters/AgentId` says nothing
  about itself until resolved. Local refs only: a remote one raises
  rather than silently fetching over the network at compile time.

  **Path-level parameters**, which a path item declares once and every
  operation under it inherits. An operation-level parameter of the same
  `{name, in}` overrides it, which is the spec's own rule.

  Non-verb keys of a path item (`parameters`, `summary`, `servers`) are
  not operations and are skipped.
  """

  @enforce_keys [:operations, :server]
  defstruct @enforce_keys

  alias Apiary.Operation

  @type t :: %__MODULE__{
          operations: %{optional(atom) => Operation.t()},
          server: term
        }

  @decoders %{"application/yaml" => YamlElixir, "application/json" => JSON}

  @doc """
  Read the document at `path`.

  The decoder is deduced from the extension: `.yaml`, `.yml` or
  `.json`. Anything else raises -- guessing at a format would mean a
  confusing failure further in.
  """
  def from_file!(path) do
    path
    |> File.read!()
    |> from_string!(content_type: content_type!(path))
  end

  @doc "Read a document already in memory. `:content_type` says which decoder."
  def from_string!(string, opts) do
    content_type = Keyword.fetch!(opts, :content_type)

    string
    |> decode!(content_type)
    |> from_map!()
  end

  @doc "Read an already-decoded document."
  def from_map!(%{"paths" => paths} = schema) do
    server = server!(schema)

    operations =
      for {path, path_item} <- paths,
          {verb_string, _operation} <- path_item,
          # A path item's non-verb keys (parameters, summary, servers)
          # sit beside the verbs but are not operations.
          Operation.verb?(verb_string),
          into: %{} do
        # The pointer to this operation's sub-schema. `path` is one map
        # key -- slashes and all -- so it is a single segment, not split.
        pointer = JsonPtr.join([], ["paths", path, verb_string])
        op_struct = Operation.new(server, path, verb_string, schema, pointer)
        {op_struct.operation_id, op_struct}
      end

    %__MODULE__{operations: operations, server: server}
  end

  def from_map!(_no_paths) do
    raise ArgumentError, "an OpenAPI document must have a `paths` object"
  end

  @doc """
  One operation by its `operationId`, or `:error`.

  The id is kept exactly as the document spells it -- `computeRouteMatrix`,
  not `compute_route_matrix`. It is the API's own name for the thing.
  """
  def fetch(document, operation_id) do
    Map.fetch(document.operations, operation_id)
  end

  # The first server's url. A document with none is relative to wherever
  # it is served from, which a client cannot know.
  defp server!(%{"servers" => [%{"url" => url} | _rest]}), do: url

  defp server!(_none) do
    raise ArgumentError, "an OpenAPI document Apiary calls must name at least one server"
  end

  defp content_type!(path) do
    case Path.extname(path) do
      ".yaml" -> "application/yaml"
      ".yml" -> "application/yaml"
      ".json" -> "application/json"
      other -> raise ArgumentError, "Apiary cannot read #{inspect(other)} documents"
    end
  end

  defp decode!(string, content_type) do
    case Map.fetch(@decoders, content_type) do
      {:ok, YamlElixir} -> YamlElixir.read_from_string!(string)
      {:ok, JSON} -> JSON.decode!(string)
      :error -> raise ArgumentError, "no decoder for #{inspect(content_type)}"
    end
  end
end
