defmodule OpsCenter.Insight.SignalsTest do
  @moduledoc """
  B-2479: the signal store's emitters. A signal is recorded once per EPISODE
  (an alert opening / closing, a log finding being created), tagged with the
  entities correlation will join on, and recording one can never break the
  path it observes.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.LogAnalysis.Rule
  alias OpsCenter.LogAnalysis.Scanner
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DepVulnerable

  require Ash.Query

  defp signals(kind) do
    Signal
    |> Ash.Query.filter(kind == ^kind)
    |> Ash.read!(authorize?: false)
  end

  describe "alert entity tagging (pure)" do
    test "a dependency advisory names its project, package and advisory" do
      alert = %{
        id: "a1",
        alert_type: :dep_vulnerable,
        service_name: "blog/ash@3.37.1",
        severity: :warning,
        metadata: %{
          "project_slug" => "blog",
          "ghsa_id" => "EEF-CVE-2026-96581",
          "cvss_score" => "9.1"
        }
      }

      entities = Signals.alert_entities(alert, ["blog"])

      assert "project:blog" in entities
      assert "package:ash@3.37.1" in entities
      assert "advisory:EEF-CVE-2026-96581" in entities
      assert "alert_type:dep_vulnerable" in entities
      # The owner slug from attribution and from metadata is one ref, not two.
      assert Enum.count(entities, &(&1 == "project:blog")) == 1

      assert %{facts: %{"cvss_score" => 9.1, "severity" => "warning"}} =
               Signals.alert_fired(alert, ["blog"])
    end

    test "a host alert names its server, from metadata or from the scope" do
      by_meta = %{
        id: "a2",
        alert_type: :host_updates_pending,
        service_name: "server5",
        severity: :warning,
        metadata: %{"server" => "server5"}
      }

      by_scope = %{
        id: "a3",
        alert_type: :host_vulnerable,
        service_name: "host/server3/gdal@3.12.2",
        severity: :warning,
        metadata: %{"cves" => ["CVE-2026-1"]}
      }

      assert "server:server5" in Signals.alert_entities(by_meta, [])

      entities = Signals.alert_entities(by_scope, [])
      assert "server:server3" in entities
      assert "package:gdal@3.12.2" in entities
      assert "advisory:CVE-2026-1" in entities
    end

    test "every advisory id is collected and blanks dropped" do
      assert Signals.advisory_ids(%{
               "ghsa_id" => "G-1",
               "advisory_ids" => ["A-1", "G-1", ""],
               "cves" => nil
             }) == ["G-1", "A-1"]

      assert Signals.advisory_ids(nil) == []
    end
  end

  describe "emit/1" do
    test "writes one row" do
      :ok =
        Signals.emit(%{
          kind: :change,
          source_ref: "test:1",
          entities: ["project:blog"],
          facts: %{"n" => 1}
        })

      assert [%{source_ref: "test:1", entities: ["project:blog"]}] = signals(:change)
    end

    test "never raises and never errors on a bad signal" do
      assert :ok = Signals.emit(%{kind: :not_a_kind})
      assert :ok = Signals.emit(nil)
      assert signals(:change) == []
    end

    test "is a no-op when the store is switched off" do
      Application.put_env(:ops_center, :insight_signals, false)
      on_exit(fn -> Application.delete_env(:ops_center, :insight_signals) end)

      :ok = Signals.emit(%{kind: :change, source_ref: "test:off"})

      assert signals(:change) == []
    end
  end

  describe "Monitoring.dispatch emits per episode" do
    defp finding(scope) do
      %Finding{
        rule_module: DepVulnerable,
        scope_key: scope,
        severity: :warning,
        message: "test advisory",
        metadata: %{"ghsa_id" => "G-42"}
      }
    end

    test "a firing alert emits alert_fired once, however many ticks it stays open" do
      Monitoring.dispatch_findings([finding("blog/bandit@1.13.1")])
      Monitoring.dispatch_findings([finding("blog/bandit@1.13.1")])
      Monitoring.dispatch_findings([finding("blog/bandit@1.13.1")])

      assert [signal] = signals(:alert_fired)
      assert "advisory:G-42" in signal.entities
      assert "package:bandit@1.13.1" in signal.entities

      {:ok, [alert]} = Alert.active(authorize?: false)
      assert signal.source_ref == "alerts:#{alert.id}"
    end

    test "resolving emits alert_resolved; re-firing opens a new episode" do
      Monitoring.dispatch([finding("blog/bandit@1.13.1")])
      Monitoring.dispatch([])

      assert [resolved] = signals(:alert_resolved)
      assert is_integer(resolved.facts["duration_s"])

      Monitoring.dispatch([finding("blog/bandit@1.13.1")])

      assert length(signals(:alert_fired)) == 2
    end
  end

  describe "LogAnalysis.Scanner emits for a NEW finding only" do
    defmodule FakeVictoriaLogs do
      @moduledoc false
      def healthy?, do: true

      def query_cluster(_query, _opts) do
        {:ok, [%{"service" => "svc-signal", "_msg" => "boom"}], []}
      end
    end

    defmodule DetectRule do
      @moduledoc false
      use Rule

      @impl true
      def rule_name, do: :signal_rule

      @impl true
      def description, do: "signal emitter test rule"

      @impl true
      def runbook_path, do: nil

      @impl true
      def query, do: "fake-signal"

      @impl true
      def detect(entries) do
        for entry <- entries do
          %OpsCenter.LogAnalysis.Finding{
            rule_name: :signal_rule,
            scope_key: entry["service"],
            severity: :warning,
            message: "detected",
            evidence: [entry],
            metadata: %{"ratio" => 118.0}
          }
        end
      end
    end

    setup do
      prev = Application.get_env(:ops_center, :victoria_logs_client)
      Application.put_env(:ops_center, :victoria_logs_client, FakeVictoriaLogs)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:ops_center, :victoria_logs_client, prev),
          else: Application.delete_env(:ops_center, :victoria_logs_client)
      end)
    end

    test "the first detection emits; a re-detection of the open finding does not" do
      :ok = Scanner.run_all_rules([DetectRule])
      :ok = Scanner.run_all_rules([DetectRule])

      assert [finding] = Ash.read!(LogFinding, authorize?: false)
      assert [signal] = signals(:log_finding)
      assert signal.source_ref == "log_findings:#{finding.id}"
      assert "rule:signal_rule" in signal.entities
      assert "scope:svc-signal" in signal.entities
      assert signal.facts["ratio"] == 118.0
    end
  end
end
