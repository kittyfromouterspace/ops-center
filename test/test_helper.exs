# Integration tests (`@moduletag :integration`) spin up :peer nodes via
# Erlang distribution and need EPMD plus a named node — neither holds in
# the default `mix test` runner. Exclude by default; opt in via
# `mix test --include integration` in dedicated CI lanes.
#
# External-container tests (`@moduletag :external_containers`) need live
# infra the default runner must not assume (podman containers on host
# networking). Same default-exclude treatment, different reason — keep
# the tags distinct so IntegrationTagMeaningTest stays meaningful.
#
# Review probes (`@tag :review_probe`, B-1474) assert the DESIRED behaviour for
# the 2026-09 review findings and are EXPECTED to fail until their owning
# ticket ships. Excluded so the epic doesn't hold the suite red; the
# `--only review_probe` scoreboard is the epic's remaining-work number.
review_probe_requested? =
  Enum.any?(System.argv(), fn arg -> arg =~ "review_probe" end)

if !review_probe_requested? do
  IO.puts(":review_probe probes excluded (B-1474 scoreboard) — run `mix test --only review_probe`")
end

# Dedicated supervisor for Recollect's async tasks (see config/test.exs and
# DataCase.setup_sandbox/1), parented by the app tree so it outlives this script.
{:ok, _} =
  Supervisor.start_child(
    OpsCenter.Supervisor,
    {Task.Supervisor, name: OpsCenter.Test.RecollectTasks}
  )

ExUnit.start(exclude: [:review_probe, :integration, :external_containers])
Ecto.Adapters.SQL.Sandbox.mode(OpsCenter.Repo, :manual)
