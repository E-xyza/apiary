defmodule Apiary.Operation do
  @moduledoc """
  One operation, as a client needs it.

  `parameters` is `%{name => %{location: atom, required: boolean}}`.
  `body` is the request body's media type, or nil when the operation
  declares none.  Currently only application/json and application/x-www-urlencoded
  are supported.

  `schemas` maps a key of the caller's params -- a query parameter's name,
  or `:body` -- to the JSON pointer of the schema it must match. Only the
  JSON body and query parameters that declare a `schema` appear here.
  """

  @enforce_keys ~w[operation_id verb path server required optional body body_required schemas]a
  defstruct @enforce_keys

  @type verb :: :get | :put | :post | :delete | :options | :head | :patch | :trace
  @type location :: :path | :query | :header
  @type param_spec :: %{optional(atom) => location}

  @type t :: %__MODULE__{
          operation_id: atom(),
          verb: verb(),
          path: Path.t(),
          server: String.t(),
          required: param_spec(),
          optional: param_spec(),
          body: nil | :json | :urlencoded | :binary,
          body_required: boolean,
          schemas: %{optional(atom) => String.t()}
        }

  @type params :: %{optional(atom) => term}

  @verbs Map.new(~w[get put post delete options head patch trace]a, &{"#{&1}", &1})
  @locations Map.new(~w[path query header]a, &{"#{&1}", &1})

  @doc """
  Whether `key` is an HTTP verb a path item can carry an operation under.

  A path item's other keys -- `parameters`, `summary`, `servers` -- sit
  beside the verbs but are not operations, so a reader filters on this
  before treating a key as one.
  """
  def verb?(key), do: is_map_key(@verbs, key)

  def new(server, path, verb_string, schema, json_ptr) do
    case JsonPtr.resolve_json!(schema, json_ptr) do
      %{"operationId" => operation_id} = op_schema ->
        {required, optional} =
          op_schema
          |> Map.get("parameters", [])
          |> Enum.reduce({%{}, %{}}, &locate_param(&1, schema, &2))

        {body, body_required} = find_request_body(op_schema)

        %__MODULE__{
          operation_id: String.to_atom(operation_id),
          verb: Map.fetch!(@verbs, verb_string),
          path: path,
          server: server,
          required: required,
          optional: optional,
          body: body,
          body_required: body_required,
          schemas:
            Map.merge(
              query_schemas(op_schema, schema, json_ptr),
              body_schema(op_schema, json_ptr)
            )
        }

      _ ->
        raise ArgumentError, "the #{verb_string} at #{path} has no operationId"
    end
  end

  # A parameter may be given inline, or as a `$ref` pointing at a
  # components entry. A ref says nothing about itself -- no name, no
  # `in` -- so it is followed to the parameter it names, then re-entered
  # as if it had been written inline here.
  defp locate_param(%{"$ref" => ref}, schema, acc) do
    resolved = JsonPtr.resolve_json!(schema, JsonPtr.from_uri(ref))
    locate_param(resolved, schema, acc)
  end

  defp locate_param(%{"in" => where, "name" => name} = param_spec, _schema, {required, optional}) do
    location =
      Map.get(@locations, where) ||
        raise ArgumentError, "parameter #{inspect(name)} has an unknown `in` of #{inspect(where)}"

    param_name = String.to_atom(name)

    if param_spec["required"] do
      {Map.put(required, param_name, location), optional}
    else
      {required, Map.put(optional, param_name, location)}
    end
  end

  # Both are required of every parameter object. A $ref that was not followed is the likeliest
  # way to arrive here without them, so the message says what is actually missing.
  defp locate_param(param, _schema, _acc) do
    raise ArgumentError, "a parameter object needs a `name` and an `in` (got #{inspect(param)})"
  end

  # Where each query parameter's schema lives, for the ones that declare
  # one. The pointer goes to the parameter as written -- through its $ref
  # if it has one -- so a $ref inside the schema still resolves against
  # the whole document.
  defp query_schemas(op_schema, schema, op_ptr) do
    op_schema
    |> Map.get("parameters", [])
    |> Enum.with_index()
    |> Enum.flat_map(fn {param, index} ->
      ptr = JsonPtr.join(op_ptr, ["parameters", "#{index}"])

      case follow_ref(param, schema, ptr) do
        {%{"in" => "query", "name" => name, "schema" => _}, ptr} ->
          [{String.to_atom(name), JsonPtr.to_path(JsonPtr.join(ptr, "schema"))}]

        _ ->
          []
      end
    end)
    |> Map.new()
  end

  defp follow_ref(%{"$ref" => ref}, schema, _ptr) do
    ptr = JsonPtr.from_uri(ref)
    follow_ref(JsonPtr.resolve_json!(schema, ptr), schema, ptr)
  end

  defp follow_ref(param, _schema, ptr), do: {param, ptr}

  @body_schema ["requestBody", "content", "application/json", "schema"]

  defp body_schema(op_schema, op_ptr) do
    if get_in(op_schema, @body_schema) do
      %{body: JsonPtr.to_path(JsonPtr.join(op_ptr, @body_schema))}
    else
      %{}
    end
  end

  defp find_request_body(%{"requestBody" => %{"content" => content} = request_body}) do
    body_type =
      cond do
        is_map_key(content, "application/json") ->
          :json

        is_map_key(content, "application/x-www-form-urlencoded") ->
          :form

        :else ->
          :binary
      end

    {body_type, !!Map.get(request_body, "required")}
  end

  defp find_request_body(_), do: {nil, false}

  @doc false
  # Called by generated functions with a validator's result. Raising
  # keeps it with the other refusals, which the generated function turns
  # into `{:error, exception}`.
  def check!(_key, :ok), do: :ok

  def check!(key, {:error, error}) do
    raise ArgumentError, "#{key} does not match its schema: #{inspect(error)}"
  end

  @spec request(t, map) :: {:ok, Req.Request.t()} | {:error, term}
  @doc """
  Build the `Req.Request` for `operation` from `params`, or refuse it.

  `{:ok, %Req.Request{}}` once every supplied key has a home and every
  required parameter a value; `{:error, message}` naming the first
  problem otherwise -- an unknown key, or a missing required one.

  The request is built, not sent. A generated function sends it.
  """
  def request(operation, params) do
    # make sure all required params are there.
    Enum.each(operation.required, fn {name, _} ->
      # TODO: make this a proper error.
      if !is_map_key(params, name), do: raise("required parameter #{name} missing")
    end)

    # base req opts for this request.
    all_params = Map.merge(operation.required, operation.optional)

    # Seed the collections Req expects so Keyword.update/4's function runs
    # on the FIRST param of each kind -- without these keys present, the
    # first update would insert the empty default and drop the value.
    base_opts = [
      url: Path.join(operation.server, operation.path),
      method: operation.verb,
      path_params_style: :curly,
      path_params: [],
      params: [],
      headers: %{}
    ]

    params
    |> Enum.reduce(base_opts, fn
      # ignore body
      {:body, _}, req_opts ->
        req_opts

      {name, data}, req_opts ->
        # TODO: make this a proper error.
        if !is_map_key(all_params, name),
          do: raise("supplied parameter #{name} is not a declared parameter")

        location = Map.fetch!(all_params, name)
        process_opts(location, name, data, req_opts)
    end)
    |> put_body(params, operation)
    |> Req.new()
  end

  @spec process_opts(location, atom, term, keyword) :: keyword
  defp process_opts(:path, name, data, opts) do
    Keyword.update(opts, :path_params, [], &Keyword.put(&1, name, data))
  end

  defp process_opts(:query, name, data, opts) do
    Keyword.update(opts, :params, [], &Keyword.put(&1, name, data))
  end

  defp process_opts(:header, name, data, opts) do
    Keyword.update(opts, :headers, %{}, &Map.put(&1, name, data))
  end

  @spec put_body(keyword, params, t) :: keyword
  defp put_body(req_opts, %{body: body}, %{body: :json}) do
    Keyword.put(req_opts, :json, body)
  end

  defp put_body(req_opts, %{body: body}, %{body: :urlencoded}) do
    Keyword.put(req_opts, :form, body)
  end

  defp put_body(_, %{body: _}, %{body: nil}) do
    raise "operation doesn't allow bodies"
  end

  defp put_body(req_opts, _, _), do: req_opts
end
