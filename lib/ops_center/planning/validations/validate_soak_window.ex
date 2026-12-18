defmodule OpsCenter.Planning.Validations.ValidateSoakWindow do
  @moduledoc """
  B-835: a soaking ticket's `soak_until` must agree with the thing it names.

  When `soak_rule` names a loaded module that exports `shadow_until/0` — an
  alert rule — that callback is the authoritative date, because it is what the
  running system actually obeys. A ticket claiming a different date is not a
  harmless annotation: it is a second copy of a fact with nothing comparing the
  two, which is the precise shape that let `build_server: "server6"` survive
  nine days after the role moved to a build host (B-664/B-833). Config said one
  thing, code said another, and the disagreement was invisible because nobody
  had written the comparison down.

  So it is written down here, as a write-time validation rather than a test. A
  test only guards the tickets a test knows about; this guards every row anyone
  ever writes, in production, including by hand over MCP.

  ## What it deliberately does NOT do

  * **It does not require `soak_rule`.** Convergers and mode flags soak too
    (`:shadow` -> `:authoritative`), and they carry no `shadow_until/0`. A soak
    with no machine-checkable reference is still a legitimate soak.
  * **It fails open on an unresolvable module.** A `soak_rule` naming something
    not loaded (a rule since renamed or removed, or a plain config key like
    `"config :ops_center, :reconciler_mode"`) is accepted. Refusing would block
    legitimate bookkeeping on ambiguity, and the failure mode we care about is
    two dates that DISAGREE — not one that cannot be checked.
  * **It does not compare when `soak_until` is nil.** An open-ended soak is
    allowed; it simply never appears in `soak_due`.
  """
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    status = Ash.Changeset.get_attribute(changeset, :status)
    soak_until = Ash.Changeset.get_attribute(changeset, :soak_until)
    soak_rule = Ash.Changeset.get_attribute(changeset, :soak_rule)

    with :soak <- status,
         %DateTime{} <- soak_until,
         {:ok, module} <- resolve(soak_rule),
         {:ok, declared} <- declared_shadow_until(module) do
      compare(soak_until, declared, soak_rule)
    else
      _ -> :ok
    end
  end

  # `to_existing_atom` (not `to_atom`) so a typo cannot mint an atom, and so an
  # unloaded module resolves to :error rather than a name that never existed.
  defp resolve(name) when is_binary(name) do
    module = String.to_existing_atom("Elixir." <> name)
    if Code.ensure_loaded?(module), do: {:ok, module}, else: :error
  rescue
    ArgumentError -> :error
  end

  defp resolve(_), do: :error

  defp declared_shadow_until(module) do
    if function_exported?(module, :shadow_until, 0) do
      case module.shadow_until() do
        %DateTime{} = dt -> {:ok, dt}
        _ -> :error
      end
    else
      :error
    end
  end

  defp compare(soak_until, declared, soak_rule) do
    if DateTime.compare(soak_until, declared) == :eq do
      :ok
    else
      # Both dates are interpolated directly rather than via Ash's `vars:`, which
      # is not substituted on every error path — a message reading literally
      # "soak_until (%{given})" tells the reader nothing, and this message exists
      # precisely so the fix is obvious without opening the code.
      {:error,
       field: :soak_until,
       message:
         "soak_until (#{DateTime.to_iso8601(soak_until)}) disagrees with " <>
           "#{soak_rule}.shadow_until() (#{DateTime.to_iso8601(declared)}). " <>
           "The rule's callback is what the running system obeys, so the ticket is " <>
           "the copy that is wrong. Either correct soak_until to match, or change " <>
           "shadow_until/0 and redeploy — but do not leave two dates disagreeing. See B-835."}
    end
  end
end
