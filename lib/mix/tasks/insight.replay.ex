defmodule Mix.Tasks.Insight.Replay do
  @shortdoc "Replay the correlator + scorer over history and score it against known incidents (B-2621)"
  @moduledoc """
  Replays `OpsCenter.Insight.Replay` over the signal store and prints, per
  known incident (`OpsCenter.Insight.Replay.Incidents`), the best band its
  situation reached and the minutes to its expected band, plus situations that
  reached P1 without any incident.

      mix insight.replay --from 2026-11-04T13:01:00Z --to 2026-11-08T12:00:00Z [--step 300] [--json out.json]

  Read-only. In production the same report is `OpsCenter.Insight.Replay.report/3`
  (via `rpc`), since a release has no mix.
  """
  use Mix.Task

  alias OpsCenter.Insight.Replay

  @requirements ["app.start"]

  @impl Mix.Task
  def run(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [from: :string, to: :string, step: :integer, json: :string]
      )

    from = parse!(opts[:from] || "2026-11-04T13:01:00Z")
    to = parse!(opts[:to] || DateTime.to_iso8601(DateTime.utc_now()))
    report = Replay.report(from, to, step_s: opts[:step] || 300)

    Mix.shell().info(Replay.format(report))

    if path = opts[:json] do
      File.write!(path, Jason.encode_to_iodata!(report, pretty: true))
      Mix.shell().info("wrote #{path}")
    end
  end

  defp parse!(s) do
    {:ok, dt, _} = DateTime.from_iso8601(s)
    dt
  end
end
