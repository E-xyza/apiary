defmodule Apiary do
  @moduledoc """
  An HTTP client generated from an OpenAPI document.

  The reverse of `Apical`: where that reads a document to build a server
  -- routes, parameter extraction, dispatch -- `Apiary` reads the same
  document to build a client. A module calls `functions_from_file/2` (or
  `functions_from_string/2`) and gets one function per `operationId`;
  the caller names the operation by calling it, passing its parameters
  as one flat map.

  ## The surface

      defmodule Maps do
        require Apiary
        Apiary.functions_from_file("priv/openapi/google_maps.yaml")
      end

      Maps.computeRouteMatrix(context, %{"body" => %{...}})
      #=> {:ok, %Req.Response{}} | {:error, exception}

  There is no caller-facing request function on this module. The
  generated functions are the whole surface; each is a thin wrapper over
  `Apiary.Request.issue/4`, which assembles, prepares and sends.

  ## The context

  Every call carries a context -- an `Apiary.Context` -- which gets to
  modify the request before it goes out: auth, tenancy, a signature.
  Dispatch is on the context struct, so a credential reaches only the
  requests its own context prepares.
  """

  alias Apiary.Document

  @doc """
  Emit one function per `operationId` in the document at `path`.

  `path` is read at compile time -- it must be a literal, since the
  macro expands before a module attribute would resolve -- and relative
  to the compiling process's working directory. `@external_resource`
  makes an edit to the file recompile the calling module.

      defmodule Maps do
        require Apiary
        Apiary.functions_from_file("priv/openapi/google_maps.yaml")
      end

  See `functions_from_string/2` for the functions emitted.
  """
  defmacro functions_from_file(path) do
    content_type = content_type!(path)
    string = File.read!(path)

    quote do
      @external_resource unquote(path)
      Apiary.functions_from_string(unquote(string), content_type: unquote(content_type))
    end
  end

  @doc """
  Emit one function per `operationId` in `string`.

  `:content_type` says which decoder to use (`"application/yaml"` or
  `"application/json"`). Each operation becomes a function named exactly
  as the document spells its `operationId` -- camelCase kept, because it
  is the API's own name and a caller sends it as written:

      Maps.computeRouteMatrix(context, %{"body" => %{...}})
      #=> {:ok, %Req.Response{}} | {:error, exception}

  The function takes a context, the flat params map, and optional `opts`
  passed through to `Req.request/2`. It is a thin wrapper over
  `Apiary.Request.issue/4` with the operation baked in; see there for
  how params are partitioned and refused.

  Unlike `functions_from_file/2`, a composed string has no
  `@external_resource`, so there is nothing for a recompile to key on --
  the caller recompiles when its own source changes.
  """
  defmacro functions_from_string(string, opts) do
    content_type = Keyword.fetch!(opts, :content_type)
    document = Document.from_string!(string, content_type: content_type)

    for {operation_id, operation} <- document.operations do
      # One Exonerate validator per checked key, named after its operation
      # and key. Each starts at its schema's pointer inside the WHOLE
      # document, so a `$ref` to `#/components/...` resolves.
      checks =
        for {key, pointer} <- operation.schemas do
          {key, :"#{operation_id}/#{key}", pointer}
        end

      validators =
        for {_key, name, pointer} <- checks do
          quote do
            Exonerate.function_from_string(:defp, unquote(name), unquote(string),
              entrypoint: unquote(pointer),
              content_type: unquote(content_type),
              decoders: [{"application/yaml", :yamerl}]
            )
          end
        end

      # Only a supplied value is checked. A missing required one is
      # refused by Apiary.Operation.request/2 instead.
      calls =
        for {key, name, _pointer} <- checks do
          quote do
            if Map.has_key?(params, unquote(key)) do
              Apiary.Operation.check!(
                unquote(key),
                unquote(name)(Map.fetch!(params, unquote(key)))
              )
            end
          end
        end

      quote do
        require Exonerate
        unquote_splicing(validators)

        def unquote(operation_id)(context, params \\ %{}, opts \\ []) do
          unquote_splicing(calls)
          operation = unquote(Macro.escape(operation))

          operation
          |> Apiary.Operation.request(params)
          |> Req.Request.append_request_steps(
            apiary_context: {Apiary.Context, :prepare_req, [context]}
          )
          |> Req.request(opts)
        rescue
          err ->
            {:error, err}
        end
      end
    end
  end

  # Mirror of Document's own extension-to-decoder rule, needed here at
  # macro-expansion time to pass the right content_type through to
  # functions_from_string.
  defp content_type!(path) do
    case Path.extname(path) do
      ".yaml" -> "application/yaml"
      ".yml" -> "application/yaml"
      ".json" -> "application/json"
      other -> raise ArgumentError, "Apiary cannot read #{inspect(other)} documents"
    end
  end
end
