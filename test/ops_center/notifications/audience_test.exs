defmodule OpsCenter.Notifications.AudienceTest do
  @moduledoc """
  B-2317: who is pushed about an alert.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Notifications.Audience

  describe "decide/4 (pure)" do
    defp c(id, opts),
      do: %{user_id: id, admin?: Keyword.get(opts, :admin, false), via: Map.new(Keyword.get(opts, :via, []))}

    defp alert(attrs \\ %{}), do: Map.merge(%{project_id: "p1", category: :dependencies}, attrs)

    defp pref(attrs),
      do: Map.merge(%{project_id: nil, min_tier: :notify, categories: nil, include_affected: false}, attrs)

    test "owners and admins are pushed by default; host-affected members are not" do
      cands = [
        c("admin", admin: true),
        c("owner", via: [{"p1", :owner}]),
        c("neighbour", via: [{"p2", :host}])
      ]

      assert Audience.decide(cands, %{}, alert(), :notify) == ["admin", "owner"]
    end

    test "include_affected opts a member into host alerts" do
      cands = [c("neighbour", via: [{"p2", :host}])]
      prefs = %{"neighbour" => [pref(%{include_affected: true})]}
      assert Audience.decide(cands, prefs, alert(), :notify) == ["neighbour"]
    end

    test "min_tier :page drops :notify alerts; :off drops everything" do
      cands = [c("pager", via: [{"p1", :owner}]), c("muted", via: [{"p1", :owner}])]
      prefs = %{"pager" => [pref(%{min_tier: :page})], "muted" => [pref(%{min_tier: :off})]}

      assert Audience.decide(cands, prefs, alert(), :notify) == []
      assert Audience.decide(cands, prefs, alert(), :page) == ["pager"]
    end

    test "categories narrow what is pushed" do
      cands = [c("u", via: [{"p1", :owner}])]
      prefs = %{"u" => [pref(%{categories: [:availability]})]}

      assert Audience.decide(cands, prefs, alert(%{category: :dependencies}), :notify) == []
      assert Audience.decide(cands, prefs, alert(%{category: :availability}), :notify) == ["u"]
    end

    test "a project row beats the default row" do
      cands = [c("u", via: [{"p1", :owner}])]
      prefs = %{"u" => [pref(%{min_tier: :off}), pref(%{project_id: "p1", min_tier: :notify})]}
      assert Audience.decide(cands, prefs, alert(), :notify) == ["u"]
    end

    test "an admin can mute themselves too" do
      prefs = %{"admin" => [pref(%{min_tier: :off})]}
      assert Audience.decide([c("admin", admin: true)], prefs, alert(), :page) == []
    end
  end

  describe "user_ids_for/2" do
    defp member!(project, role) do
      user = Factory.create!(:user)

      ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: role},
        authorize?: false
      )

      user
    end

    test "admins + non-viewer members of affected projects; viewers and outsiders never" do
      project = Factory.create!(:project)
      admin = Factory.create!(:admin)
      member = member!(project, :member)
      _viewer = member!(project, :viewer)
      _outsider = Factory.create!(:user)

      alert =
        Alert.create!(
          %{
            service_name: "x",
            alert_type: :dep_outdated,
            project_id: project.id,
            category: :dependencies
          },
          authorize?: false
        )

      Ash.create!(
        AlertAffectedProject,
        %{alert_id: alert.id, project_id: project.id, via: :owner},
        authorize?: false
      )

      ids = alert |> Audience.user_ids_for(:notify) |> MapSet.new()
      assert MapSet.member?(ids, admin.id)
      assert MapSet.member?(ids, member.id)

      expected =
        User
        |> Ash.read!(authorize?: false)
        |> Enum.filter(&(&1.platform_role == :admin))
        |> Enum.map(& &1.id)

      assert MapSet.equal?(ids, MapSet.new([member.id | expected]))
    end

    test "a member's preference is honoured end to end" do
      project = Factory.create!(:project)
      member = member!(project, :member)
      NotificationPreference.set!(%{min_tier: :off}, actor: member)

      alert =
        Alert.create!(
          %{
            service_name: "y",
            alert_type: :dep_outdated,
            project_id: project.id,
            category: :dependencies
          },
          authorize?: false
        )

      Ash.create!(
        AlertAffectedProject,
        %{alert_id: alert.id, project_id: project.id, via: :owner},
        authorize?: false
      )

      refute member.id in Audience.user_ids_for(alert, :notify)
    end
  end
end
