defmodule OpsCenter.Monitoring.JobFiredRulesTest do
  @moduledoc """
  B-1071 — a rule whose `evaluate/0` honestly returns `[]` must not have its
  alerts resolved by absence.

  `Monitoring.dispatch/1` resolves any active alert whose scope is missing from
  the finding set. That is right for a rule that evaluates, and wrong for a
  marker rule whose findings arrive from a job: an honest `[]` reads as
  "everything recovered".

  Observed on 2026-09-07, the first time this system ever had real data: the
  first full OSV pass raised 64 `dep_vulnerable` alerts and the next monitoring
  tick resolved 63 of them **one second later**. The advisories were real and
  still applied — only the loop's inference was wrong. With zero advisories, which
  is all this feature had ever seen, the bug was unobservable.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.DepOutdated
  alias OpsCenter.Monitoring.Rules.DepVulnerable
  alias OpsCenter.Monitoring.Rules.HostSilent

  test "the dependency rules declare themselves job-fired" do
    assert DepVulnerable.job_fired?()
    assert DepOutdated.job_fired?()
  end

  test "an ordinary evaluating rule does not" do
    # HostSilent really does produce findings on the tick; its alerts SHOULD be
    # resolved by absence when the host starts reporting again.
    refute HostSilent.job_fired?()
  end

  test "every rule answers job_fired?/0 — the behaviour supplies a default" do
    for mod <- Registry.rules() do
      assert is_boolean(mod.job_fired?()), "#{inspect(mod)} must answer job_fired?/0"
    end
  end

  test "the registry lists exactly the job-fired rules" do
    listed = Registry.job_fired_rules()

    assert DepVulnerable in listed
    assert DepOutdated in listed
    refute HostSilent in listed

    # And nothing else has quietly opted in.
    assert Enum.all?(listed, & &1.job_fired?())
  end

  test "job-fired rules produce no findings of their own" do
    # If one ever starts evaluating, it should stop being job-fired — otherwise
    # its alerts could never resolve at all, which is the opposite failure.
    for mod <- Registry.job_fired_rules() do
      assert mod.evaluate() == [], "#{inspect(mod)} is job-fired but evaluates findings"
    end
  end
end
