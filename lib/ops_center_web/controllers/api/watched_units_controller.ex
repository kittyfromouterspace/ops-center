defmodule OpsCenterWeb.Api.WatchedUnitsController do
  @moduledoc """
  Tells a host which systemd units it should report the state of (B-824).

  ## Why this exists

  The watch-list used to be `@default_watched_units` — a hardcoded six-entry
  attribute in **fusebox source**. It is the declaration of which host services
  matter, and it lived in the daemon rather than the database, so adding one unit
  meant editing fusebox, building it, and rolling it across four hosts.

  That is a plain §1.1 violation, and it was not merely awkward: the list was
  *wrong* the whole time. `meilisearch.service` was absent on all four hosts while
  several hosts carried real index data, as were `falco-modern-bpf` and the
  project pull tunnels. Nobody chose that — the list simply had not been
  edited since B-698 created it.

  Now the declaration is `ManagedService` rows of kind `:host_unit` (B-823), and
  this endpoint is how a host reads its own slice. ops_center declares, fusebox
  observes — the same split every other part of the system already uses (§4
  invariant 1).

  ## Contract

      GET /api/internal/watched_units/:server_name
      -> {"units": ["haproxy.service", "meilisearch.service", ...]}

  Only `enabled` rows whose `hosts` contain this server. Auth is the same
  `INTERNAL_API_TOKEN` bearer as every other internal endpoint.

  **An unknown server returns an empty list, not a 404.** The caller must treat
  "no declarations for me" and "I could not ask" as different things: the first
  is a legitimate answer meaning watch nothing extra, the second must fall back
  to the daemon's built-in list. A 404 would blur them.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.ManagedService

  def index(conn, %{"server_name" => server_name}) do
    # authz: internal API (VerifyInternalToken); host agent reads its unit list
    units =
      case Ash.read(ManagedService, authorize?: false) do
        {:ok, rows} ->
          rows
          |> Enum.filter(fn r ->
            r.enabled and r.kind == :host_unit and server_name in (r.hosts || [])
          end)
          |> Enum.map(& &1.name)
          |> Enum.sort()

        _ ->
          []
      end

    json(conn, %{units: units})
  end
end
