defmodule OpsCenter.Domain.AlertClaimTest do
  @moduledoc """
  B-2318: an agent claims a {project, category} alert batch.
  """
  # async: false — mutates the global :user_role_scope app env (B-4846).
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.AlertClaim
  alias OpsCenter.Factory
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DepVulnerable

  require Ash.Query

  # B-4846: these keys act fleet-wide (the single-team model). The tenant
  # boundary itself is covered by OpsCenter.TenantIsolationTest.
  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.put_env(:ops_center, :user_role_scope, :fleet)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    :ok
  end

  defp run(action, args, actor) do
    AlertClaim
    |> Ash.ActionInput.for_action(action, args, actor: actor)
    |> Ash.run_action()
  end

  defp dep_alert!(project, pkg, attrs \\ %{}) do
    alert =
      Alert.create!(
        Map.merge(
          %{
            service_name: "#{project.slug}/#{pkg}",
            alert_type: :dep_outdated,
            status: :active,
            project_id: project.id,
            category: :dependencies,
            metadata: %{"package_name" => pkg}
          },
          attrs
        ),
        authorize?: false
      )

    Ash.create!(AlertAffectedProject, %{alert_id: alert.id, project_id: project.id, via: :owner}, authorize?: false)

    alert
  end

  setup do
    project = Factory.create!(:project)
    dep_alert!(project, "phoenix")
    dep_alert!(project, "ecto")
    dep_alert!(project, "jason")

    _other =
      Alert.create!(
        %{
          service_name: "#{project.slug}",
          alert_type: :app_degraded,
          project_id: project.id,
          category: :availability
        },
        authorize?: false
      )

    %{project: project, agent: Factory.create!(:user)}
  end

  test "work_batch returns exactly the project's owned alerts in that category", %{
    project: p,
    agent: a
  } do
    {:ok, batch} = run(:work_batch, %{project: p.slug, category: :dependencies}, a)

    assert batch["alerts"] |> Enum.map(& &1["metadata"]["package_name"]) |> Enum.sort() == [
             "ecto",
             "jason",
             "phoenix"
           ]

    assert batch["claimed"] == false
  end

  test "claim returns the batch; a second claimant is forked, not refused", %{
    project: p,
    agent: a
  } do
    args = %{project: p.slug, category: :dependencies, agent: "coding_agent", host: "server5"}

    {:ok, first} = run(:claim_batch, args, a)
    assert first["forked"] == false
    assert length(first["batch"]["alerts"]) == 3

    {:ok, second} = run(:claim_batch, %{args | host: "laptop"}, a)
    assert second["forked"] == true
    assert [%{"claimant" => "coding_agent@server5"}] = second["other_claimants"]
  end

  test "re-claiming from the same agent+host renews in place", %{project: p, agent: a} do
    args = %{project: p.slug, category: :dependencies, agent: "coding_agent", host: "server5"}
    {:ok, _} = run(:claim_batch, args, a)
    {:ok, again} = run(:claim_batch, args, a)

    assert again["forked"] == false
    assert {:ok, [_]} = AlertClaim.live(%{project: p.slug}, authorize?: false)
  end

  test "release ends the claim and reports what is still open", %{project: p, agent: a} do
    args = %{project: p.slug, category: :dependencies, agent: "coding_agent", host: "server5"}
    {:ok, _} = run(:claim_batch, args, a)
    {:ok, released} = run(:release_batch, args, a)

    assert released["still_open"] == 3
    refute AlertClaim.claimed?(p.id, :dependencies)
  end

  test "an alert that fires after the claim is flagged", %{project: p, agent: a} do
    {:ok, _} =
      run(:claim_batch, %{project: p.slug, category: :dependencies, agent: "x", host: "h"}, a)

    dep_alert!(p, "plug", %{first_failed_at: DateTime.shift(DateTime.utc_now(), minute: 1)})

    {:ok, batch} = run(:work_batch, %{project: p.slug, category: :dependencies}, a)

    flagged =
      for r <- batch["alerts"], r["arrived_after_claim"], do: r["metadata"]["package_name"]

    assert flagged == ["plug"]
  end

  test "a claimed batch does not notify; its alerts still land on the board", %{
    project: p,
    agent: a
  } do
    {:ok, _} =
      run(:claim_batch, %{project: p.slug, category: :dependencies, agent: "x", host: "h"}, a)

    scope = "#{p.slug}/cowlib@2.0.0"

    :ok =
      Monitoring.dispatch_findings([
        %Finding{
          rule_module: DepVulnerable,
          scope_key: scope,
          severity: :warning,
          message: "advisory"
        }
      ])

    alert = Alert |> Ash.Query.filter(service_name == ^scope) |> Ash.read_one!(authorize?: false)
    assert alert.status == :active
    assert alert.notified_at == nil
  end

  test "without a claim the same finding notifies", %{project: p} do
    # B-2621 flip: prod config is :authoritative (the per-alert announce
    # stands down) — this test is about the claim/no-claim distinction on
    # the per-alert path, so pin the shadow mode it was written for.
    Application.put_env(:ops_center, :situation_notifications, :shadow)
    on_exit(fn -> Application.delete_env(:ops_center, :situation_notifications) end)

    scope = "#{p.slug}/cowlib@2.0.0"

    :ok =
      Monitoring.dispatch_findings([
        %Finding{
          rule_module: DepVulnerable,
          scope_key: scope,
          severity: :warning,
          message: "advisory"
        }
      ])

    alert = Alert |> Ash.Query.filter(service_name == ^scope) |> Ash.read_one!(authorize?: false)
    assert %DateTime{} = alert.notified_at
  end
end
