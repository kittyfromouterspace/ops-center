defmodule OpsCenter.Planning.Changes.AllocateNumber do
  @moduledoc """
  Assigns the next `B-NNN` when a ticket is filed without one (B-802).

  Runs as a `before_action` hook so the number is in the changeset by the time
  the insert happens. Since B-849 the allocation itself takes no lock — it draws
  from a sequence — so it no longer matters *where* in the transaction it runs;
  what mattered before was that the hook was inside the transaction the advisory
  lock was scoped to, and that is exactly what made the lock's hold time the
  whole create.

  A number supplied by the caller is left alone. Importing, backfilling, and
  filing a deliberately-chosen number are all real, so "optional" here means
  optional, not ignored. A supplied number does raise the sequence floor
  (`after_action`, so only a row that actually inserted moves it), or the
  sequence would keep drawing values below a hand-filed ticket.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.NumberAllocator

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :number) do
      nil ->
        Ash.Changeset.before_action(changeset, fn cs ->
          Ash.Changeset.force_change_attribute(cs, :number, NumberAllocator.next_number())
        end)

      supplied ->
        Ash.Changeset.after_action(changeset, fn _cs, item ->
          NumberAllocator.ensure_floor(supplied)
          {:ok, item}
        end)
    end
  end
end
