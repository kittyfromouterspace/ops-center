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

  B-5308: the same struct also carries a tool action's own refusal
  (`{:error, "Refused: …"}`). That renders as the refusal text alone; only a
  wrapped exception gets the "internal error (unhandled)" prefix.
  """
end

defimpl AshAi.ToToolError, for: Ash.Error.Unknown.UnknownError do
  # B-5308: Splode wraps two different things in UnknownError. A tool action
  # that returns `{:error, "Refused: …"}` lands here with `error` set to that
  # string: a deliberate refusal, rendered as is (no prefix, no bread crumbs).
  # A raised exception lands here with `error` set to
  # `Exception.format(:error, e)`, which starts with "** (": a crash, rendered
  # with the B-321 prefix and its message.
  #
  # B-321: render the wrapped cause (UnknownError.message/1 → the inner
  # exception's message), bounded so a chatty error (e.g. a Jason encode dump
  # of a large payload) can't flood the response. Input is redacted at the
  # write path (Agent.Memory secret guard), so a crash message here is a
  # failure detail, not secret-bearing; the length cap is the
  # belt-and-suspenders.
  @cap 800

  def to_tool_error(%{error: error}) when is_binary(error) and error != "" do
    if String.starts_with?(error, "** ("),
      do: crash(error),
      else: String.slice(error, 0, @cap)
  end

  def to_tool_error(error), do: error |> Exception.message() |> crash()

  defp crash(detail), do: "internal error (unhandled): " <> String.slice(detail, 0, @cap)
end
