defmodule OpsCenter.Security.EventHandler do
  @moduledoc """
  Ingests security events from Fusebox and dispatches alerts.

  All CRITICAL and WARNING events dispatch out-of-band via
  AlertManager.submit_findings/1. The rule module is selected based on
  the event's `rule` field.

  CRITICAL events → page-tier rule (HostCriticalEvent)
  WARNING events → notify-tier rule (mapped by rule name)
  INFO events → logged, no alert dispatch

  Maintains an in-memory ring buffer of recent events (last 200) that
  LiveViews can query via list_events/1 and subscribe to in real time
  via the `:security` PubSub topic.
  """

  use GenServer

  alias OpsCenter.Insight.Signals
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.HostCriticalEvent
  alias OpsCenter.Monitoring.Rules.HostSecurityWarning
  alias OpsCenter.Monitoring.Rules.HostUnexpectedOutbound
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @max_events 200

  @rule_modules %{
    "unexpected_process_on_host" => OpsCenter.Monitoring.Rules.HostUnexpectedProcess,
    "host_new_listener" => OpsCenter.Monitoring.Rules.HostNewListener,
    "host_unexpected_outbound" => HostUnexpectedOutbound,
    "host_file_integrity_drift" => OpsCenter.Monitoring.Rules.HostFileIntegrityDrift,
    "host_config_drift" => OpsCenter.Monitoring.Rules.HostConfigDrift,
    "ssh_brute_force" => OpsCenter.Monitoring.Rules.SshBruteForce,
    "falco_silent" => OpsCenter.Monitoring.Rules.FalcoSilent,
    # B-2723 (H11): the witness's external port scan found a public port open
    # outside the host's allowlist. Mapped to its own module (NOT the
    # HostCriticalEvent default): that rule is registry-registered, so the
    # dispatch sweep resolved its alerts on the next tick — a 3-second page for
    # a state that persists. UnexpectedPublicPort is event-sourced with a TTL.
    "unexpected_public_port" => OpsCenter.Monitoring.Rules.UnexpectedPublicPort,
    # B-2753: the per-host sandbox guard found a VMM outside the declared
    # posture. Dedicated module for the same lifetime reason (the registry
    # default resolves a state's page on the next tick).
    "vm_sandbox_regression" => OpsCenter.Monitoring.Rules.VmSandboxRegression,
    # B-2723 (H11): the internal path canary found a should-be-closed
    # guest-isolation path SUCCEEDING from a real guest vantage. Dedicated
    # module for the same state-lifetime reason.
    "guest_path_open" => OpsCenter.Monitoring.Rules.GuestPathOpen,
    "critical_config_write" => HostCriticalEvent,
    "critical_config_rename_or_delete" => HostCriticalEvent,
    "unexpected_privilege_escalation" => HostCriticalEvent,
    "unexpected_host_outbound" => HostUnexpectedOutbound,
    "kernel_module_loaded" => HostCriticalEvent,
    "unexpected_bpf_load" => HostCriticalEvent,
    "potential_crypto_miner" => HostCriticalEvent
  }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns recent security events from the in-memory ring buffer.

  Supports optional filters: `:limit`, `:source`, `:severity`, `:host`.
  """
  def list_events(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    source = Keyword.get(opts, :source)
    severity = Keyword.get(opts, :severity)
    host = Keyword.get(opts, :host)

    events = GenServer.call(__MODULE__, {:list_events, source, severity, host})

    Enum.take(events, limit)
  end

  @doc """
  Returns the timestamp of the last falco event received, or nil.
  """
  def last_falco_event_at do
    GenServer.call(__MODULE__, :last_falco_event_at)
  end

  def ingest(events) when is_list(events) do
    GenServer.cast(__MODULE__, {:ingest, events})
  end

  @doc """
  The rule module an event's `rule` name dispatches to, or `nil` when unmapped
  (the caller then falls back to the severity default). Public for the mapping
  tests — the map itself stays private.
  """
  def rule_module_for(rule_name), do: Map.get(@rule_modules, rule_name)

  @impl true
  def init(_opts) do
    {:ok, %{events: :queue.new(), last_falco_event_at: nil, event_count: 0}}
  end

  @impl true
  def handle_call({:list_events, source, severity, host}, _from, state) do
    filtered =
      state.events
      |> :queue.to_list()
      |> Enum.filter(fn event ->
        (is_nil(source) || event["source"] == source) &&
          (is_nil(severity) || event["severity"] == severity) &&
          (is_nil(host) || event["host"] == host)
      end)

    {:reply, filtered, state}
  end

  def handle_call(:last_falco_event_at, _from, state) do
    {:reply, state.last_falco_event_at, state}
  end

  @impl true
  def handle_cast({:ingest, events}, state) do
    now = DateTime.utc_now()

    {new_state, ingested_count} =
      Enum.reduce(events, {state, 0}, fn event, {acc, count} ->
        :telemetry.execute(
          [:ops_center, :security, :event_ingested],
          %{count: 1},
          %{
            source: event["source"],
            severity: event["severity"],
            rule: event["rule"],
            host: event["host"]
          }
        )

        # B-2484: every security event lands in the P0 signal store — the
        # SecurityBurst rule groups repeats into ONE situation and the scorer
        # ranks them against ops work. Best-effort.
        Signals.emit(Signals.security_event(event, now))

        dispatch_event(event)

        event_with_recv = Map.put(event, "_received_at", DateTime.to_iso8601(now))

        buffer = :queue.in(event_with_recv, acc.events)
        buffer = maybe_drop(buffer)

        falco_updated =
          if event["source"] == "falco" do
            %{acc | last_falco_event_at: now}
          else
            acc
          end

        {%{falco_updated | events: buffer, event_count: acc.event_count + 1}, count + 1}
      end)

    if ingested_count > 0 do
      Broadcaster.broadcast(:security, %{count: ingested_count})
    end

    {:noreply, new_state}
  end

  # CRITICAL-severity events default to the page-tier HostCriticalEvent.
  defp dispatch_event(%{"severity" => "critical"} = event) do
    submit_event(event, HostCriticalEvent)
  end

  # WARNING-severity events default to the notify-tier HostSecurityWarning — NOT
  # page (2026-06-29). The previous code defaulted every unmapped WARNING rule to
  # HostCriticalEvent, so a benign stock rule like "Read sensitive file untrusted"
  # paged on every systemd unit start. Rules that should escalate a WARNING to a
  # page are mapped explicitly in @rule_modules.
  defp dispatch_event(%{"severity" => "warning"} = event) do
    submit_event(event, HostSecurityWarning)
  end

  defp dispatch_event(%{"severity" => "info"} = event) do
    Logger.info("Host security info: #{event["rule"]} on #{event["host"]}",
      rule: event["rule"],
      host: event["host"],
      source: event["source"]
    )
  end

  defp dispatch_event(_event), do: :ok

  defp submit_event(event, default_module) do
    rule_module = Map.get(@rule_modules, event["rule"], default_module)

    finding = %Finding{
      rule_module: rule_module,
      scope_key: event["host"],
      severity: parse_severity(event["severity"]),
      message: "[HOST SECURITY] #{event["rule"]}: #{event["message"]}",
      metadata: %{
        "source" => event["source"],
        "rule" => event["rule"],
        "host" => event["host"],
        "timestamp" => event["timestamp"],
        "event_metadata" => event["metadata"] || %{}
      }
    }

    AlertManager.submit_findings([finding])
  end

  defp parse_severity("critical"), do: :critical
  defp parse_severity("warning"), do: :warning
  defp parse_severity(_), do: :info

  defp maybe_drop(buffer) do
    if :queue.len(buffer) > @max_events do
      {:value, _dropped, new_buffer} = :queue.out(buffer)
      new_buffer
    else
      buffer
    end
  end
end
