defmodule OpsCenter.Agent.ImageRebuildAuto do
  @moduledoc """
  B-1599: a `rebuild_guest_image` proposal approved by policy, for a project
  that answers a stale-image alert and has a second live replica to serve
  through the swap.

  Operator decision 2026-11-03: ungate it by policy rather than by count.
  The soak asked for 5 clean human-approved, stale-image-triggered rebuilds
  and could not collect them: routine deploys keep every image under the
  14-day threshold, so no `guest_image_stale` alert fired from 2026-10-01 on.
  The evidence that exists is 2 clean runs (2026-09-26 third_app
  and build_agent, both alerts resolved). The two auto-approved runs that went
  wrong (10-18 missing VM, 10-19 DuckDB permissions) were not stale-image
  rebuilds; `ImageRebuild` has refused that use since 10-21.

  An eligible proposal:

    * `tool_name` is `rebuild_guest_image`, with `project` set;
    * the project has an open `guest_image_stale` alert
      (`ImageRebuild.image_stale?/1`, the same check the dispatch fence makes);
    * the project has live replicas (health ok / degraded / divergent) on at
      least two servers. A single-homed project goes fully down for the swap
      (build_agent today), so that rebuild stays with a human who picks
      the window. This settles the ticket's open question.

  `ImageRebuild`'s dispatch fences stay the safety net: no pinned intent, no
  push or build in flight, never bare metal, and the stale alert re-checked.
  `AutoApprove.policy_approved?/1` re-runs this rule at dispatch, so a project
  that lost a replica or whose alert resolved in between falls back to a human.

  Unknown is not eligible: a failed read counts as zero servers.

  `AutoApprove` honours `image_rebuild: false` in `:agent_auto_approve`.
  """

  alias OpsCenter.Maintenance.ImageRebuild
  alias OpsCenter.Repo

  @min_live_servers 2

  @doc "Live servers a project needs before its rebuild is approved by policy."
  def min_live_servers, do: @min_live_servers

  @doc "True for an eligible rebuild (reads alerts and replica_states; never raises)."
  @spec eligible?(String.t() | atom(), map() | nil) :: boolean()
  def eligible?(tool_name, %{} = args) do
    with "rebuild_guest_image" <- to_string(tool_name),
         slug when is_binary(slug) and slug != "" <-
           Map.get(args, "project") || Map.get(args, :project),
         true <- ImageRebuild.image_stale?(slug) do
      live_server_count(slug) >= @min_live_servers
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def eligible?(_tool_name, _args), do: false

  @doc """
  Distinct servers holding a LIVE replica of `slug` (health ok / degraded /
  divergent, the `Project.live_replica_count` filter). A replica that is down
  will not serve while the other one swaps, so it does not count. 0 on a
  failed read.
  """
  @spec live_server_count(String.t()) :: non_neg_integer()
  def live_server_count(slug) when is_binary(slug) do
    """
    SELECT COUNT(DISTINCT rs.server_id)
    FROM replica_states rs
    JOIN projects p ON p.id = rs.project_id
    WHERE p.slug = $1
      AND rs.server_id IS NOT NULL
      AND rs.health IN ('ok', 'degraded', 'divergent')
    """
    |> Repo.query([slug])
    |> case do
      {:ok, %{rows: [[n]]}} when is_integer(n) -> n
      _ -> 0
    end
  end
end
