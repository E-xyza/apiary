use Protoss

defprotocol Apiary.Context do
  @moduledoc """
  The last word on a request before it is sent.

  `Apiary` assembles a request from the document and the caller's params,
  but it does not know how a particular call is authorized, or against
  which tenant, or with whose key. That is what a context carries, and
  this is where it gets to act: `prepare/2` receives the fully-assembled
  `Req.Request` and returns it modified -- an auth header added, a query
  param appended, a base URL overridden, whatever that context means.

  Dispatch is on the context struct, which is the point. A credential
  belongs to one context and reaches only the requests that context
  prepares, so there is no path by which one service's token rides out
  on another service's call -- the failure Req's own plugin guidance
  warns against.

  It runs as an APPENDED request step, after the built-in steps that
  expand the path template and fold in query params. So `request.url`
  is already the final URL when `prepare/2` sees it, should a context
  need to sign or inspect it.
  """

  @doc "Return the request this context is making, modified as it requires."
  def prepare(context, request)
after
  @doc false
  # Req invokes a request step `{mod, fun, args}` as `apply(mod, fun,
  # [request | args])` -- so it calls `prepare_req(request, context)`.
  # The protocol dispatches on its FIRST argument, which must be the
  # context, so this flips the two before dispatching.
  def prepare_req(request, context), do: prepare(context, request)
end
