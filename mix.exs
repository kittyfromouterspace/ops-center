defmodule OpsCenter.MixProject do
  use Mix.Project

  def version do
    {epoch, _} = System.cmd("git", ~w|log -1 --date=raw --format=%cd|, stderr_to_stdout: true)

    {sec, tz} =
      case String.split(epoch, ~r/\s+/, trim: true) do
        [s, t] -> {String.to_integer(s), String.to_integer(t)}
        _ -> {0, 0}
      end

    "0.1.#{sec + tz * 36}"
  end

  def project do
    [
      app: :ops_center,
      version: version(),
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      consolidate_protocols: Mix.env() != :dev,
      releases: [
        ops_center: [
          include_executables_for: [:unix],
          applications: [ops_center: :permanent, runtime_tools: :permanent],
          steps: [:assemble, :tar],
          validate_compile_env: false
        ]
      ]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {OpsCenter.Application, []},
      # :os_mon removed (2026-06-05): cpu_sup/memsup port programs crash the BEAM
      # under load (B-095). LocalMetrics reads /proc + df instead.
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:ash_authentication_oauth2_server, ">= 0.3.1"},
      {:bcrypt_elixir, "~> 3.0"},
      {:picosat_elixir, "~> 0.2"},
      {:sourceror, "~> 1.8", only: [:dev, :test]},
      {:oban, "~> 2.0"},
      {:ash_cloak, "~> 0.3"},
      {:cloak, "~> 1.0"},
      {:ash_ai, "~> 1.0"},
      {:tidewave, "~> 0.5", only: [:dev]},
      {:live_debugger, "~> 1.0", only: [:dev]},
      {:ash_state_machine, "~> 0.2"},
      {:oban_web, "~> 2.0"},
      {:ash_oban, "~> 0.8"},
      {:ash_authentication_phoenix, "~> 3.0.0-rc"},
      {:ash_authentication, "~> 5.0.0-rc"},
      {:ash_postgres, "~> 2.0"},
      {:ash_phoenix, "~> 2.0"},
      {:ash_json_api, "~> 1.0"},
      {:ash, "~> 3.0"},
      {:igniter, "~> 0.8", only: [:dev, :test]},
      {:phoenix, "~> 1.8"},
      {:phoenix_ecto, "~> 4.7"},
      {:ecto_sql, "~> 3.14"},
      {:postgrex, ">= 0.0.0"},
      {:pgvector, "~> 0.3"},
      # Recollect is ours (kittyfromouterspace/recollect), published on hex;
      # mix.lock holds the exact version (1.0.3 since B-56). Its own priv
      # migrations never run in a host: bump the version + mirror any new
      # upstream migration together (docs/upgrading.md in the recollect repo
      # lists them per release). Drift check: mix recollect.migration_status
      # (MEM-037).
      {:recollect, "~> 1.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.1"},
      # B-5403: the ops-center-ui 1.2.0 branch head, for review. It becomes
      # tag: "v1.2.0" once that tag is cut; never merge with a ref pin.
      {:ops_center_ui, github: "kittyfromouterspace/ops-center-ui", ref: "acb957bdeb961111dd943ccebb4b265888c5f16c"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.8"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.4", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons", tag: "v2.2.0", sparse: "optimized", app: false, compile: false, depth: 1},
      {:swoosh, "~> 1.19"},
      {:req, "~> 0.5"},
      # B-21: time zone database for per-cron schedules (DST-correct slots).
      {:tz, "~> 0.28"},
      # B-4732: MariaDB host-service admin/monitoring client (PostgresMonitor
      # is the direct-connection precedent on the other engine).
      {:myxql, "~> 0.6"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      # B-5263: .opscenter/anonymise.yml (already locked via reactor).
      {:yaml_elixir, "~> 2.11"},
      {:cors_plug, "~> 3.0"},
      {:libcluster, "~> 3.5"},
      {:bandit, "~> 1.5"},
      {:ex_check, "~> 0.16", only: [:dev], runtime: false},
      {:sobelow, "~> 0.13", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev], runtime: false},
      {:styler, ">= 0.11.0", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:doctor, "~> 0.23", only: [:dev], runtime: false},
      {:hammer, "~> 7.0"},
      {:nimble_totp, "~> 1.0"},
      {:eqrcode, "~> 0.2"},
      {:remote_ip, "~> 1.2"},
      # override: ops_center_ui still pins an older runtime tag; it uses none
      # of what changed since (B-5143 added OpsCenter.Runtime.SshKey).
      {:ops_center_runtime, github: "kittyfromouterspace/opscenter-runtime", tag: "v1.1.3", override: true}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ash.setup", "assets.setup", "assets.build", "run priv/repo/seeds.exs"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ash.setup --quiet", "test"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind ops_center", "esbuild ops_center"],
      "assets.deploy": [
        "tailwind ops_center --minify",
        "esbuild ops_center --minify",
        "phx.digest"
      ]
    ]
  end
end
