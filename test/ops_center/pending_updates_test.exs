defmodule OpsCenter.PendingUpdatesTest do
  # B-5112: what is about to change on a project, and why it waits.
  use ExUnit.Case, async: true

  alias OpsCenter.PendingUpdates

  @now ~U[2026-12-21 16:30:00.000000Z]

  defp project(slug), do: %{id: "id-" <> slug, slug: slug}

  defp intent(slug, opts \\ []) do
    %{
      project_id: "id-" <> slug,
      desired_version: Keyword.get(opts, :version, "old-" <> slug),
      desired_source_ref: Keyword.get(opts, :source_ref, "sha-old"),
      desired_version_set_at: Keyword.get(opts, :set_at, ~U[2026-12-21 15:00:00.000000Z]),
      version_pinned: Keyword.get(opts, :pinned, false),
      max_swap_interval_seconds: Keyword.get(opts, :max_swap_interval_seconds),
      deploy_coalesce_seconds: Keyword.get(opts, :deploy_coalesce_seconds)
    }
  end

  defp replica(slug, observed, opts \\ []) do
    %{
      project_id: "id-" <> slug,
      server_id: Keyword.get(opts, :server_id, "s1"),
      observed_version: observed,
      health: :ok,
      last_apply_attempted_at: Keyword.get(opts, :applied_at)
    }
  end

  defp decision(slug, decision, at \\ @now) do
    %{project_id: "id-" <> slug, server_id: "s1", decision: decision, inserted_at: at}
  end

  defp release(state, steps) do
    %{
      version: "v1.1.15",
      state: state,
      artifacts: %{
        "fusebox" => "new-fusebox",
        "build_agent" => "new-build_agent",
        "ops_center" => "new-ops_center"
      },
      steps: steps
    }
  end

  defp platform_input(release, extra \\ %{}) do
    slugs = ~w(fusebox build_agent ops_center)

    Map.merge(
      %{
        projects: Enum.map(slugs, &project/1),
        intents: Enum.map(slugs, &intent/1),
        replicas: Enum.map(slugs, &replica(&1, "old-" <> &1)),
        decisions: [],
        release: release,
        git_states: []
      },
      extra
    )
  end

  defp pending(input, slug), do: Map.get(PendingUpdates.compute(input, @now), "id-" <> slug)

  describe "nothing pending" do
    test "a converged project with no release, GitHub change or hold has no entry" do
      assert PendingUpdates.compute(platform_input(nil), @now) == %{}
    end

    test "a finished, failed, rolled-back or notify-only release is not pending" do
      for state <- [:done, :failed, :rolled_back, :rejected, :superseded, :ready, :building] do
        assert PendingUpdates.compute(platform_input(release(state, %{})), @now) == %{},
               "#{state} must not be pending"
      end
    end
  end

  describe "release" do
    test "awaiting approval marks every platform project" do
      input = platform_input(release(:awaiting_approval, %{}))

      for slug <- ~w(fusebox build_agent ops_center) do
        assert %{kind: :release, version: "v1.1.15", step: :awaiting_approval, label: label} =
                 pending(input, slug)

        assert label == "release v1.1.15 awaiting approval"
      end
    end

    test "rolling out: done steps clear, the current step is applied, later ones wait for it" do
      steps = %{
        "fusebox" => %{"state" => "done"},
        "build_agent" => %{"state" => "applied"}
      }

      input = platform_input(release(:rolling_out, steps))

      assert pending(input, "fusebox") == nil

      assert %{step: :applied, label: "release v1.1.15 rolling out"} =
               pending(input, "build_agent")

      assert %{
               step: {:waiting_for, "build_agent"},
               label: "release v1.1.15: waiting for build_agent"
             } =
               pending(input, "ops_center")
    end

    test "the next step not yet applied is starting" do
      input = platform_input(release(:rolling_out, %{"fusebox" => %{"state" => "done"}}))
      assert %{step: :starting} = pending(input, "build_agent")
    end

    test "a project the release has no artifact for is not pending" do
      input =
        platform_input(release(:awaiting_approval, %{}), %{
          projects: [project("tenant")],
          intents: [intent("tenant")],
          replicas: [replica("tenant", "old-tenant")]
        })

      assert pending(input, "tenant") == nil
    end
  end

  describe "holds" do
    test "a swap rate-limit hold carries its end time from the reconciler's interval" do
      applied_at = ~U[2026-12-21 16:26:00.000000Z]

      input =
        platform_input(
          release(:rolling_out, %{
            "fusebox" => %{"state" => "done"},
            "build_agent" => %{"state" => "applied"}
          }),
          %{
            intents: [
              intent("fusebox"),
              intent("build_agent", version: "new-build_agent", max_swap_interval_seconds: 600),
              intent("ops_center")
            ],
            replicas: [
              replica("fusebox", "old-fusebox"),
              replica("build_agent", "old-build_agent", applied_at: applied_at),
              replica("ops_center", "old-ops_center")
            ],
            decisions: [decision("build_agent", :await_swap_ratelimit)]
          }
        )

      assert %{
               step: :applied,
               hold: %{decision: :await_swap_ratelimit, until: until},
               label: label
             } =
               pending(input, "build_agent")

      assert until == ~U[2026-12-21 16:36:00.000000Z]
      assert label == "release v1.1.15 rolling out, rate-limited until 16:36 UTC"
    end

    test "a settle hold on an ordinary deploy is pending on its own" do
      input = %{
        projects: [project("app")],
        intents: [
          intent("app",
            version: "v2",
            set_at: ~U[2026-12-21 16:29:00.000000Z],
            deploy_coalesce_seconds: 180
          )
        ],
        replicas: [replica("app", "v1")],
        decisions: [decision("app", :await_deploy_settle)],
        release: nil,
        git_states: []
      }

      assert %{
               kind: :hold,
               hold: %{decision: :await_deploy_settle, until: ~U[2026-12-21 16:32:00.000000Z]},
               label: label
             } =
               pending(input, "app")

      assert label == "deploying, settling until 16:32 UTC"
    end

    test "a hold whose replica already converged is stale and ignored" do
      input = %{
        projects: [project("app")],
        intents: [intent("app", version: "v2")],
        replicas: [replica("app", "v2")],
        decisions: [decision("app", :await_swap_ratelimit)],
        release: nil,
        git_states: []
      }

      assert pending(input, "app") == nil
    end

    test "only the latest decision of a replica counts" do
      input = %{
        projects: [project("app")],
        intents: [intent("app", version: "v2")],
        replicas: [replica("app", "v1")],
        decisions: [
          decision("app", :apply_version, ~U[2026-12-21 16:29:00.000000Z]),
          decision("app", :await_swap_ratelimit, ~U[2026-12-21 16:20:00.000000Z])
        ],
        release: nil,
        git_states: []
      }

      assert pending(input, "app") == nil
    end
  end

  describe "GitHub" do
    defp git(slug, sha, checked_at), do: %{project_id: "id-" <> slug, github_sha: sha, checked_at: checked_at}

    defp github_input(intent_opts, git_state) do
      %{
        projects: [project("app")],
        intents: [intent("app", intent_opts)],
        replicas: [replica("app", "old-app")],
        decisions: [],
        release: nil,
        git_states: [git_state]
      }
    end

    test "a newer head checked after the desired version was set is pending" do
      input = github_input([], git("app", "abcdef1234567890", ~U[2026-12-21 16:25:00.000000Z]))

      assert %{kind: :github, sha: "abcdef1234567890", label: "GitHub ahead: abcdef1"} =
               pending(input, "app")
    end

    test "a head checked before the desired version was set is stale, not ahead" do
      input =
        github_input(
          [set_at: ~U[2026-12-21 16:28:00.000000Z]],
          git("app", "abcdef1234567890", ~U[2026-12-21 16:25:00.000000Z])
        )

      assert pending(input, "app") == nil
    end

    test "a version-pinned intent does not follow GitHub, so nothing is pending" do
      input = github_input([pinned: true], git("app", "abcdef1234567890", @now))
      assert pending(input, "app") == nil
    end

    test "the same head is not pending" do
      input = github_input([source_ref: "abcdef1234567890"], git("app", "abcdef1234567890", @now))
      assert pending(input, "app") == nil
    end
  end
end
