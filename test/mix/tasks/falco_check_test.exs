defmodule Mix.Tasks.Falco.CheckTest do
  @moduledoc """
  B-1444: the pre-push gate for Falco overrides.

  A gate nobody tests is a gate that silently stops gating, and both of these
  checks are the kind that fail open — they find nothing when they are broken,
  which looks exactly like finding nothing because everything is fine.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Falco.Check

  @stock """
  - macro: user_known_read_sensitive_files_activities
    condition: (never_true)

  - macro: systemd_sensitive_file_readers
    condition: >
      ((proc.pname=systemd and proc.exepath=/usr/lib/systemd/systemd-executor))

  - rule: Create Hardlink Over Sensitive Files
    condition: evt.type=link
    output: x
  """

  describe "orphaned_appends/2 — the breakage a ruleset refresh can cause" do
    test "an append onto a name upstream still defines is fine" do
      overrides = """
      - macro: user_known_read_sensitive_files_activities
        condition: >
          or (proc.exepath startswith /opt/fusebox)
        append: true
      """

      assert Check.orphaned_appends(@stock, overrides) == []
    end

    test "an append onto a name upstream RENAMED is an error" do
      # Falco treats this as a hard load error at startup — correct, but found
      # on the host after deploy, by a restart that then has no rules.
      overrides = """
      - macro: user_known_read_sensitive_files_gone
        condition: >
          or (proc.exepath startswith /opt/fusebox)
        append: true
      """

      assert [msg] = Check.orphaned_appends(@stock, overrides)
      assert msg =~ "user_known_read_sensitive_files_gone"
      assert msg =~ "no longer defined upstream"
    end

    test "a rule append is checked too, not just macros" do
      overrides = """
      - rule: Create Hardlink Over Sensitive Files
        condition: and not (proc.name = adduser)
        append: true

      - rule: Some Rule Upstream Dropped
        condition: and not (proc.name = x)
        append: true
      """

      assert [msg] = Check.orphaned_appends(@stock, overrides)
      assert msg =~ "Some Rule Upstream Dropped"
    end

    test "a rule we DEFINE ourselves is not an append and is never orphaned" do
      # Our own custom rules do not exist upstream by design. Treating them as
      # orphaned appends would make the gate cry wolf on every custom rule.
      overrides = """
      - rule: Unexpected process started on host
        condition: spawned_process
        output: x
        priority: WARNING
      """

      assert Check.orphaned_appends(@stock, overrides) == []
    end

    test "a comment mentioning append does not make a definition look like one" do
      # Our overrides file discusses `append: true` at length in prose. Matching
      # that would classify a definition as an append and report it orphaned.
      overrides = """
      - rule: Unexpected process started on host
        # `append: true` concatenates onto the stock condition, so the text
        # MUST start with a boolean operator.
        condition: spawned_process
        output: x
      """

      assert Check.orphaned_appends(@stock, overrides) == []
    end
  end

  describe "absorbed_exceptions/2 — upstream taking over one of ours" do
    test "flags an exepath upstream now reasons about" do
      # The real 5.1.0 -> 5.2.0 case: upstream adopted our systemd-executor
      # exception, scoped tighter. We only noticed by reading the diff by hand.
      overrides = """
      - macro: user_known_read_sensitive_files_activities
        condition: >
          or (proc.exepath = /usr/lib/systemd/systemd-executor)
        append: true
      """

      assert [msg] = Check.absorbed_exceptions(@stock, overrides)
      assert msg =~ "/usr/lib/systemd/systemd-executor"
      assert msg =~ "may be redundant"
      # Deliberately hedged: upstream may condition it differently.
      assert msg =~ "confirm against a real event"
    end

    test "an exepath upstream has never heard of is not flagged" do
      overrides = """
      - macro: user_known_read_sensitive_files_activities
        condition: >
          or (proc.exepath startswith /opt/fusebox)
        append: true
      """

      assert Check.absorbed_exceptions(@stock, overrides) == []
    end

    test "paths mentioned only in OUR comments are ignored" do
      # The comment explaining why we removed a clause names the path. Flagging
      # that would re-raise a warning about an exception we already deleted.
      overrides = """
      - macro: user_known_read_sensitive_files_activities
        # B-1441: the /usr/lib/systemd/systemd-executor clause is GONE — upstream
        # adopted it. Left here as the reason, not as a condition.
        condition: >
          or (proc.exepath startswith /opt/fusebox)
        append: true
      """

      assert Check.absorbed_exceptions(@stock, overrides) == []
    end
  end

  describe "defined_names/1" do
    test "reads macros and rules upstream defines" do
      names = @stock |> Check.defined_names() |> Enum.map(fn {_kind, name} -> name end)

      assert "user_known_read_sensitive_files_activities" in names
      assert "systemd_sensitive_file_readers" in names
      assert "Create Hardlink Over Sensitive Files" in names
    end
  end
end
