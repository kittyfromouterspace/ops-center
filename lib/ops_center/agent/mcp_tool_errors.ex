defmodule OpsCenter.Agent.McpToolErrors do
  @moduledoc """
  Legible MCP tool error rendering (B-321).

  AshAi converts an action error into a tool-response string via the
  `AshAi.ToToolError` protocol; for any error type with no `defimpl` it logs
  `"ToToolError not implemented for <type>, returning a generic error message"`
  and the MCP client sees a bare `"unexpected error occurred"` — with no clue
  what failed. `Ash.Error.Unknown.UnknownError` is exactly the bucket Ash uses to
  wrap a non-Ash exception raised inside (or while serializing the result of) a
  tool action — i.e. the most important one to make legible, because it's where a
  genuine bug hides. (Live example 2026-06-22: a `Jason.EncodeError` on a memory
  chunk with an invalid UTF-8 byte became an opaque `UnknownError` → the
  `search_memory` failure was undiagnosable from the client.)

  This module's whole purpose is to carry the `defimpl`s below, so the bucket
  error renders its underlying cause instead of the generic fallback.

  `Ash.Error.Query.InvalidFilterValue` was the second masked bucket (B-372):
  AshAi's `run_update`/`run_destroy` read the target record via an
  `id == arguments["id"]` filter, and a malformed id (e.g. the
  double-encoded value ash_ai 0.7.1 produced) surfaced only as the generic
  fallback — the failure that hid the whole MCP-write outage.

  That one is now upstream's. ash_ai 1.0 ships its own `InvalidFilterValue`
  impl rendering `invalid filter value <value>: <message>`, which names the
  rejected value and so satisfies B-372 at least as well as ours did. Keeping
  a local copy only produced a "redefining module" warning, so it was removed
  in favour of upstream (B-1413).

  `Ash.Error.Unknown.UnknownError` is still ours to carry. Upstream covers the
  `Ash.Error.Unknown` CLASS with `to_string(error.class)`, which renders the
  bare word "unknown" — precisely the opaque output B-321 existed to fix. The
  class and the struct are different types, so the impl below neither
  conflicts with nor is superseded by it.
  """
end

defimpl AshAi.ToToolError, for: Ash.Error.Unknown.UnknownError do
  # Render the wrapped cause (UnknownError.message/1 → the inner exception's
  # message), bounded so a chatty error (e.g. a Jason encode dump of a large
  # payload) can't flood the response. Input is redacted at the write path
  # (Agent.Memory secret guard), so a crash message here is a failure detail,
  # not secret-bearing; the length cap is the belt-and-suspenders.
  def to_tool_error(error) do
    detail =
      error
      |> Exception.message()
      |> String.slice(0, 800)

    "internal error (unhandled): #{detail}"
  end
end
