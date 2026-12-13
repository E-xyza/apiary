defmodule Apiary.StampContext do
  @moduledoc """
  A test `Apiary.Context` that stamps a header onto the request.

  Here in `support/` rather than inside a test file on purpose: Protoss
  generates a `defimpl`, and protocol implementations are consolidated at
  the end of compilation. A struct defined in a `_test.exs` compiles
  AFTER that, so its impl would be orphaned and `impl_for/1` would not
  find it. Support modules compile with `lib`, before consolidation.

  It only proves the protocol seam runs and sees the built request; a
  real context attaches a credential.
  """

  defstruct [:value]

  use Apiary.Context

  @impl Apiary.Context
  def prepare(%__MODULE__{value: value}, request) do
    Req.Request.put_header(request, "x-apiary-stamp", value)
  end
end
