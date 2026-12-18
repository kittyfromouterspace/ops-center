defmodule OpsCenter.Planning.SeedWorker do
  @moduledoc """
  Runs `OpsCenter.Planning.Seed.seed_all/0` as an Oban job (B-295 docs deploy
  backfill; backlog markdown seeding was deleted in B-4728). Prod-runnable
  trigger that needs no `mix` and no filesystem — the document corpus is
  compile-baked into the release. Enqueue it from the admin "Backfill"
  control on `/backlog`, or over RPC:

      bin/ops_center rpc 'Oban.insert(OpsCenter.Planning.SeedWorker.new(%{}))'

  Idempotent (Seed upserts), so re-running is safe. `unique` stops a double-tap
  from queuing two concurrent full seeds.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 300, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias OpsCenter.Planning.Seed

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    summary = Seed.seed_all()
    Logger.info("Planning.SeedWorker complete: #{inspect(summary)}")
    :ok
  end
end
