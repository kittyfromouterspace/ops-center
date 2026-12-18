defmodule OpsCenter.Planning.Changes.StampCodeReality do
  @moduledoc """
  Stamps `code_reality_checked_at` whenever `code_reality` is written (B-747).

  The timestamp is set by the system, never accepted from the caller. A
  code-reality claim is only worth anything if you know when it was checked,
  and a date the author can supply is a date the author can get wrong — or
  quietly copy forward from a stale ticket.

  So: state the claim, and the clock is stamped for you. Re-state it and it
  re-stamps. Clear it and the stamp clears with it, because a date attached to
  no claim is worse than no date at all.

  Deliberately NOT stamped by any other edit. Retitling a ticket, moving its
  status, or appending to the body says nothing about whether anyone re-read
  the code — and refreshing the date on those edits would make a year-old
  reading look current, which is the exact failure this field exists to
  prevent.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :code_reality) do
      {:ok, value} when is_binary(value) and value != "" ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :code_reality_checked_at,
          DateTime.utc_now()
        )

      # Explicitly cleared (nil or blank) — drop the stamp too.
      {:ok, _blank} ->
        Ash.Changeset.force_change_attribute(changeset, :code_reality_checked_at, nil)

      # Untouched by this edit — leave the existing stamp exactly as it is.
      :error ->
        changeset
    end
  end
end
