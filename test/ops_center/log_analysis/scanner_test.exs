defmodule OpsCenter.LogAnalysis.ScannerTest do
  @moduledoc """
  B-1465 (MON-01): a rule's stale findings resolve only from a
  fully-successful scan that COVERED the scope. A failed query, a crashed
  detector, a partial VictoriaLogs peer result, or a failed persistence write
  must never read as "the problem went away".
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.LogAnalysis.Finding
  alias OpsCenter.LogAnalysis.Rule
  alias OpsCenter.LogAnalysis.Scanner

  setup do
    prev_client = Application.get_env(:ops_center, :victoria_logs_client)
    Application.put_env(:ops_center, :victoria_logs_client, __MODULE__.FakeVictoriaLogs)

    on_exit(fn ->
      if is_nil(prev_client) do
        Application.delete_env(:ops_center, :victoria_logs_client)
      else
        Application.put_env(:ops_center, :victoria_logs_client, prev_client)
      end
    end)

    :ok
  end

  defmodule FakeVictoriaLogs do
    @moduledoc false
    def healthy?, do: true

    def query_cluster(query, _opts) do
      case Application.get_env(:ops_center, :fake_vl_response) do
        fun when is_function(fun, 1) -> fun.(query)
        response -> response
      end
    end
  end

  defmodule SuccessRule do
    @moduledoc false
    use Rule

    @impl true
    def rule_name, do: :success_rule

    @impl true
    def query, do: "fake-success"

    @impl true
    def detect(entries) do
      for entry <- entries, Map.has_key?(entry, "detect") do
        %Finding{
          rule_name: :success_rule,
          scope_key: entry["service"],
          severity: entry["severity"] || :warning,
          message: "detected",
          evidence: [entry],
          metadata: %{}
        }
      end
    end
  end

  defmodule FailingRule do
    @moduledoc false
    use Rule

    @impl true
    def rule_name, do: :failing_rule

    @impl true
    def query, do: "fake-failure"

    @impl true
    def description, do: "test shim: failing rule"
  end

  defmodule CrashingRule do
    @moduledoc false
    use Rule

    @impl true
    def rule_name, do: :crashing_rule

    @impl true
    def query, do: "fake-crash"

    @impl true
    def description, do: "test shim: crashing rule"

    @impl true
    def detect(_entries), do: raise("detector exploded")
  end

  defp set_response(response), do: Application.put_env(:ops_center, :fake_vl_response, response)

  defp active_finding(rule_name, scope_key) do
    LogFinding
    |> Ash.Changeset.for_create(
      :create,
      %{rule_name: rule_name, scope_key: scope_key, severity: :warning, message: "stale?"},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp status_of(rule_name, scope_key) do
    require Ash.Query

    LogFinding
    |> Ash.Query.filter(rule_name == ^rule_name and scope_key == ^scope_key)
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil -> nil
      finding -> finding.status
    end
  end

  test "a failed rule does not resolve its findings while a successful rule's scopes do" do
    # {SuccessRule, "svc-a"} is covered by a clean scan with no detection → resolves.
    active_finding(:success_rule, "svc-a")
    # {FailingRule, "svc-b"} — the rule's query fails → must stay active.
    active_finding(:failing_rule, "svc-b")

    set_response(fn
      "fake-success" -> {:ok, [%{"service" => "svc-a", "_msg" => "all quiet"}], []}
      "fake-failure" -> {:error, :timeout}
    end)

    assert :ok = Scanner.run_all_rules([SuccessRule, FailingRule])

    assert status_of(:success_rule, "svc-a") == :resolved
    assert status_of(:failing_rule, "svc-b") == :new
  end

  test "a partial peer result persists detections but covers nothing" do
    require Ash.Query

    active_finding(:success_rule, "svc-c")

    set_response({:ok, [%{"service" => "svc-c", "detect" => true, "_msg" => "boom"}], ["peer-2 unreachable"]})

    assert :ok = Scanner.run_all_rules([SuccessRule])

    # The detection is real and was persisted…
    assert %{status: status} =
             LogFinding
             |> Ash.Query.filter(rule_name == :success_rule and scope_key == "svc-c")
             |> Ash.read_one!(authorize?: false)

    assert status == :new
    # …but the uncovered partial scan must not have resolved anything.
    refute status == :resolved
  end

  test "a crashed detector covers nothing" do
    active_finding(:crashing_rule, "svc-d")

    set_response({:ok, [%{"service" => "svc-d", "_msg" => "x"}], []})

    assert :ok = Scanner.run_all_rules([CrashingRule])

    assert status_of(:crashing_rule, "svc-d") == :new
  end

  test "a failed persistence write does not read as absence" do
    # severity nil → the LogFinding create fails validation; the scope was
    # covered AND "detected", so the stale finding must stay exactly as it was.
    active_finding(:success_rule, "svc-e")

    set_response({:ok, [%{"service" => "svc-e", "detect" => true, "severity" => nil, "_msg" => "x"}], []})

    # The detect override above does not set severity on the Finding struct,
    # so the persist write fails on allow_nil? false.
    assert :ok = Scanner.run_all_rules([SuccessRule])

    assert status_of(:success_rule, "svc-e") == :new
  end

  test "a covered quiet scope resolves; a covered re-detected scope stays active" do
    # Coverage = the scopes present in the scanned entries. svc-quiet emitted
    # an entry (it was observed, no detection) → resolves. svc-loud was
    # observed AND re-detected → stays active.
    active_finding(:success_rule, "svc-quiet")
    active_finding(:success_rule, "svc-loud")

    set_response(
      {:ok,
       [
         %{"service" => "svc-loud", "detect" => true, "_msg" => "still failing"},
         %{"service" => "svc-quiet", "_msg" => "all quiet here"}
       ], []}
    )

    assert :ok = Scanner.run_all_rules([SuccessRule])

    assert status_of(:success_rule, "svc-quiet") == :resolved
    assert status_of(:success_rule, "svc-loud") == :new
  end

  describe "a log rule's escalated Alert resolves with its condition (B-2192)" do
    alias OpsCenter.Domain.Alert
    alias OpsCenter.LogAnalysis.Rules.ErrorRateSpike
    alias OpsCenter.Monitoring

    defp spike_alert(service) do
      Monitoring.dispatch_findings([
        %OpsCenter.Monitoring.Finding{
          rule_module: ErrorRateSpike,
          scope_key: service,
          severity: :critical,
          message: "#{service} error rate spiked",
          metadata: %{}
        }
      ])
    end

    defp spike_active?(service) do
      {:ok, alerts} = Alert.active(authorize?: false)
      Enum.any?(alerts, &(&1.alert_type == :error_rate_spike and &1.service_name == service))
    end

    defp error_at(service, seconds_ago) do
      %{
        "service" => service,
        "_msg" => "boom #{System.unique_integer([:positive])}",
        "_time" => DateTime.utc_now() |> DateTime.shift(second: -seconds_ago) |> DateTime.to_iso8601()
      }
    end

    test "a covered service whose errors fell under the spike threshold has its alert resolved" do
      spike_alert("b2192-calm")
      spike_alert("b2192-loud")
      assert spike_active?("b2192-calm")

      # calm: one error (observed, no spike). loud: 20 in the last 5 min.
      entries = [error_at("b2192-calm", 30) | for(_ <- 1..20, do: error_at("b2192-loud", 10))]
      set_response({:ok, entries, []})

      assert :ok = Scanner.run_all_rules([ErrorRateSpike])

      refute spike_active?("b2192-calm")
      assert spike_active?("b2192-loud")
    end

    test "a failed query resolves no alert" do
      spike_alert("b2192-unseen")
      set_response({:error, :timeout})

      assert :ok = Scanner.run_all_rules([ErrorRateSpike])
      assert spike_active?("b2192-unseen")
    end
  end
end
