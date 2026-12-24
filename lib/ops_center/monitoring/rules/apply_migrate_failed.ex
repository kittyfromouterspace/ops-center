defmodule OpsCenter.Monitoring.Rules.ApplyMigrateFailed do
  @moduledoc """
  B-8: **an in-place restart failed in `bin/migrate` (or before its daemon
  started), so the app is down.**

  An in-place `apply_config` stops the old app before migrate (B-5146), so a
  failed migrate leaves the placement with no app. The reconciler retries soon
  (Loop, 15/30/60 s), which heals a transient cause. A schema error keeps
  failing; this rule makes it visible at once instead of after a timeout.

  ## Detection

  The latest `:apply_config` decision per (project, server, placement) in the
  last #{15} minutes failed with `migrate_failed` or `restart_failed`. A later
  successful `:apply_config` clears it. The message carries the error's tail
  with credentials masked.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  @window_seconds 900
  @tail_chars 600
  @kinds ~w(migrate_failed restart_failed)

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Read the migrate error; fix the migration or its cause, then the next retry starts the app."
    }

  @impl true
  def runbook_path, do: "apply-migrate-failed.md"

  @impl true
  def route, do: :page

  @impl true
  def remediation_hint do
    "An in-place restart failed before the app started, so the app is down. The reconciler " <>
      "retries at 15/30/60 s; a transient cause heals there. If it keeps failing, read the " <>
      "error in the alert (and get_logs for the project), fix the migration or its cause. " <>
      "Runbook: apply-migrate-failed.md."
  end

  @impl true
  def evaluate do
    cutoff = DateTime.shift(DateTime.utc_now(), second: -@window_seconds)

    query =
      ReconcilerDecision
      |> Ash.Query.new()
      |> Ash.Query.filter(decision == :apply_config and inserted_at > ^cutoff)

    case safe_read(query) do
      {:ok, []} -> []
      {:ok, rows} -> findings(rows, server_names(), project_slugs())
      _ -> []
    end
  end

  @doc """
  Pure core: one finding per placement whose latest `:apply_config` row in
  `rows` failed in migrate/restart. `names` maps server ids to names, `slugs`
  project ids to slugs.
  """
  @spec findings([map()], map(), map()) :: [Finding.t()]
  def findings(rows, names, slugs) do
    rows
    |> Enum.filter(&(&1.decision == :apply_config))
    |> Enum.group_by(&{&1.project_id, &1.server_id, &1.placement_name})
    |> Enum.map(fn {_key, group} -> Enum.max_by(group, & &1.inserted_at, DateTime) end)
    |> Enum.flat_map(fn row ->
      case kind(row) do
        nil -> []
        kind -> [finding(row, kind, names, slugs)]
      end
    end)
    |> Enum.sort_by(& &1.scope_key)
  end

  defp kind(%{actuator_outcome: :failed, actuator_error: err}) when is_binary(err),
    do: Enum.find(@kinds, &String.contains?(err, &1))

  defp kind(_row), do: nil

  defp finding(row, kind, names, slugs) do
    server = Map.get(names, row.server_id) || "server:#{row.server_id}"
    slug = Map.get(slugs, row.project_id) || "project:#{row.project_id}"
    placement = row.placement_name || "default"
    tail = row.actuator_error |> redact() |> tail()
    what = if kind == "migrate_failed", do: "bin/migrate failed", else: "the restart failed"

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{server}/#{slug}/#{placement}",
      severity: :critical,
      message:
        "#{slug} on #{server} (#{placement}) is down: an in-place restart stopped it and #{what} " <>
          "(B-8). The reconciler retries at 15/30/60 s. Error: #{tail}",
      metadata: %{
        "server" => server,
        "project_slug" => slug,
        "placement" => placement,
        "kind" => kind,
        "failed_at" => row.inserted_at,
        "recommended_action" =>
          "Read the error; get_logs(project: \"#{slug}\", server: \"#{server}\") for the migrate " <>
            "output. Fix the migration or its cause; the next retry starts the app."
      }
    }
  end

  @doc false
  # Credentials never reach an alert: URL userinfo passwords and
  # `key|token|secret|password…: value` pairs are masked.
  def redact(text) do
    text
    |> String.replace(~r{(\w+://[^:/@\s"]+:)[^@\s"]+@}, "\\1***@")
    |> String.replace(
      ~r/((?:token|secret|password|passwd|sealed|key)\w*[:=]\s*)("[^"]*"|[^,}\s"]+)/i,
      "\\1[redacted]"
    )
  end

  defp tail(text) do
    if String.length(text) > @tail_chars,
      do: "…" <> String.slice(text, -@tail_chars, @tail_chars),
      else: text
  end

  defp server_names do
    case safe_read(Server) do
      {:ok, servers} -> Map.new(servers, &{&1.id, &1.name})
      _ -> %{}
    end
  end

  defp project_slugs do
    case safe_read(Project) do
      {:ok, projects} -> Map.new(projects, &{&1.id, &1.slug})
      _ -> %{}
    end
  end
end
