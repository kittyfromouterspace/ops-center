defmodule OpsCenterWeb.Api.ProjectDomainsController do
  @moduledoc """
  B-1335 phase 1: runtime custom-domain onboarding for a project — the ops_center
  half of community domains (other_app's admin enters
  `community.example.org`, this wires edge routing + TLS with no Ansible run
  and no operator at a console).

  A POST appends the name (plus its `www.` variant) to `Project.domains` — the
  single source the HAProxyDeriver / HAProxyConfigSync already derive routing
  from — kicks an immediate routing sync, and enqueues `IssueCertificate` (same
  certbot flow the Ansible haproxy role runs, via `CertIssuer`). A DELETE is the
  takedown path: names leave `Project.domains`, routing is re-synced, and the
  certificate lineage + pems are scrubbed best-effort.

  Auth (B-1971): ONLY the project's own `:project_domains` capability grant
  (`OPS_CENTER_DOMAINS_TOKEN`, delivered by EnvBuilder to projects with
  `"DOMAIN_ONBOARDING" => "enabled"`). The `:internal_api` pipeline verifies it
  and assigns `:internal_grant`; `authorize_project/2` (a plug, so it runs
  before any action) then requires its `slug` to be the URL's `:project_slug`
  and its capabilities to include `:domains_write`. The shared
  `INTERNAL_API_TOKEN` bearer is refused here with 403: every VM holds it, and
  it let coding_agent's VM (running other_app's test suite) add and
  remove other_app's production domains and certificates (2026-10-07..11).
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.CertIssuer
  alias OpsCenter.Infrastructure.HAProxyConfigSync
  alias OpsCenter.Jobs.IssueCertificate

  require Ash.Query
  require Logger

  plug :authorize_project

  @doc false
  # `www.` pair policy: the UrlMapper in the serving app strips a `www.` prefix
  # before lookup, and a bare name routes fine — but a visitor typing `www.<apex>`
  # needs BOTH the HAProxy map entry and a certificate covering that exact name,
  # so every apex we register is registered as the pair [apex, "www." <> apex].
  def index(conn, %{"project_slug" => slug}) do
    case fetch_project(slug) do
      {:ok, project} ->
        domains = HAProxyConfigSync.all_domains(project)
        rows = cert_rows(domains)

        json(conn, %{
          project: slug,
          domains:
            Enum.map(domains, fn domain ->
              row = Map.get(rows, domain)

              %{
                domain: domain,
                primary: domain == project.domain,
                dns: CertIssuer.dns_ready?(domain),
                certificate: cert_view(row)
              }
            end)
        })

      {:error, :not_found} ->
        not_found(conn)
    end
  end

  def create(conn, %{"project_slug" => slug, "domain" => domain}) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, d} <- normalize(domain) do
      names = domain_pair(d)
      existing = HAProxyConfigSync.all_domains(project)
      new = Enum.reject(names, &(&1 in existing))

      if new == [] do
        json(conn, %{status: "already_present", domains: existing, added: []})
      else
        {:ok, updated} =
          Ash.update(project, %{domains: (project.domains || []) ++ new},
            action: :update,
            # authz: internal API, caller is this project's domains grant (authorize_project plug)
            authorize?: false
          )

        queue_routing_sync(updated)

        # Enqueue for the WHOLE pair, not just the new names: a name that was
        # already present (added by hand, or by an earlier call) may still lack
        # a certificate — enqueue_certificate/2 skips it only when a healthy,
        # fresh cert row already exists.
        enqueue_state = Map.new(names, &{&1, enqueue_certificate(slug, &1)})

        Logger.info(
          "ProjectDomains: #{slug} added #{inspect(new)} (request: #{d}); routing sync queued, certs #{inspect(enqueue_state)}"
        )

        conn
        |> put_status(:created)
        |> json(%{
          status: "added",
          added: new,
          domains: HAProxyConfigSync.all_domains(updated),
          dns: CertIssuer.dns_ready?(d),
          certificates: enqueue_state
        })
      end
    else
      {:error, :not_found} -> not_found(conn)
      {:error, :invalid_domain} -> invalid_domain(conn, domain)
      {:error, :http01_cannot_validate} -> http01_rejected(conn, domain)
    end
  end

  def delete(conn, %{"project_slug" => slug, "domain" => domain}) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, d} <- normalize(domain),
         :ok <- ensure_not_primary(project, d) do
      names = Enum.filter(domain_pair(d), &(&1 in (project.domains || [])))

      if names == [] do
        json(conn, %{
          status: "not_present",
          domains: HAProxyConfigSync.all_domains(project),
          removed: []
        })
      else
        remaining = Enum.reject(project.domains || [], &(&1 in names))

        # authz: internal API, caller is this project's domains grant (authorize_project plug)
        {:ok, updated} =
          Ash.update(project, %{domains: remaining}, action: :update, authorize?: false)

        queue_routing_sync(updated)
        queue_cert_revoke(names)
        drop_cert_rows(names)

        Logger.info(
          "ProjectDomains: #{slug} removed #{inspect(names)} (request: #{d}); routing sync + cert revoke queued"
        )

        json(conn, %{
          status: "removed",
          removed: names,
          domains: HAProxyConfigSync.all_domains(updated)
        })
      end
    else
      {:error, :not_found} ->
        not_found(conn)

      {:error, :invalid_domain} ->
        invalid_domain(conn, domain)

      {:error, :http01_cannot_validate} ->
        http01_rejected(conn, domain)

      {:error, :primary_domain} ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          error: "primary_domain",
          message: "the project's primary domain cannot be removed here"
        })
    end
  end

  # ── Authorization ───────────────────────────────────────────────────────

  @doc false
  def authorize_project(conn, _opts) do
    slug = conn.path_params["project_slug"]

    case conn.assigns[:internal_grant] do
      %{grant_type: :project_domains, slug: ^slug, capabilities: caps} = grant
      when is_binary(slug) ->
        if :domains_write in (caps || []), do: conn, else: forbidden(conn, slug, grant.subject)

      %{subject: subject} ->
        forbidden(conn, slug, subject)

      nil ->
        forbidden(conn, slug, "shared-bearer")
    end
  end

  defp forbidden(conn, slug, subject) do
    Logger.warning(
      "ProjectDomains: refused #{conn.method} for #{slug} — credential #{subject} is not #{slug}'s domains grant"
    )

    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: "requires this project's domains capability grant"})
    |> halt()
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp fetch_project(slug) do
    # authz: internal API, caller is this project's domains grant (authorize_project plug)
    case Project.by_slug(slug, authorize?: false) do
      {:ok, project} ->
        {:ok, project}

      _ ->
        {:error, :not_found}
    end
  end

  defp normalize(domain) do
    case CertIssuer.normalize_domain(domain) do
      {:ok, d} ->
        {:ok, d}

      {:error, :http01_cannot_validate} ->
        {:error, :http01_cannot_validate}

      {:error, _} ->
        {:error, :invalid_domain}
    end
  end

  defp domain_pair(apex), do: Enum.uniq([apex, "www." <> apex])

  defp ensure_not_primary(project, d) do
    if d == project.domain do
      {:error, :primary_domain}
    else
      :ok
    end
  end

  # Same fire-and-forget as Mission Control's domains edit: the request stays
  # snappy, and the HAProxyDeriver's 30s tick guarantees convergence even if
  # the task dies.
  defp queue_routing_sync(updated) do
    Task.start(fn -> HAProxyConfigSync.sync_domains(updated) end)
  end

  defp queue_cert_revoke(names) do
    Task.start(fn -> Enum.each(names, &CertIssuer.revoke/1) end)
  end

  # The revoke above scrubs pems on the hosts but never the CertificateStatus
  # rows, which then live on as orphaned TLS monitors for names no project
  # routes (B-1971). Drop them with the domain.
  defp drop_cert_rows(names) do
    CertificateStatus
    |> Ash.Query.filter(domain in ^names)
    # authz: internal API, caller is this project's domains grant (authorize_project plug)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&Ash.destroy!(&1, authorize?: false))
  end

  # Skips the queue when a healthy, RECENT row already exists — an admin
  # re-saving the same domain must not re-run certbot for fun. The Oban unique
  # window bounds duplicate enqueues from concurrent calls either way.
  @fresh_within to_timeout(day: 1)

  defp enqueue_certificate(slug, name) do
    case cert_rows([name])[name] do
      %{error: nil, not_after: %DateTime{} = not_after, checked_at: %DateTime{} = checked_at} ->
        if DateTime.diff(DateTime.utc_now(), checked_at) < @fresh_within and
             DateTime.after?(not_after, DateTime.utc_now()) do
          "current"
        else
          do_enqueue(slug, name, "expiring_or_stale_row")
          "enqueued"
        end

      _ ->
        do_enqueue(slug, name, "no_row")
        "enqueued"
    end
  end

  defp do_enqueue(slug, name, reason) do
    case %{domain: name, project_slug: slug} |> IssueCertificate.new() |> Oban.insert() do
      {:ok, _job} ->
        Logger.info("ProjectDomains: cert issuance enqueued for #{name} (#{reason})")

      {:error, changeset} ->
        Logger.warning("ProjectDomains: Oban insert failed for #{name}: #{inspect(changeset)}")
    end
  end

  defp cert_rows(domains) do
    CertificateStatus
    |> Ash.Query.filter(domain in ^domains)
    # authz: internal API, caller is this project's domains grant (authorize_project plug)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} -> Map.new(rows, &{&1.domain, &1})
      _ -> %{}
    end
  end

  defp cert_view(nil), do: nil

  defp cert_view(row), do: %{not_after: row.not_after, issuer: row.issuer, checked_at: row.checked_at, error: row.error}

  defp not_found(conn) do
    conn |> put_status(:not_found) |> json(%{error: "project_not_found"})
  end

  defp invalid_domain(conn, domain) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: "invalid_domain",
      message: inspect(domain) <> " is not a routable host name"
    })
  end

  defp http01_rejected(conn, domain) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: "http01_cannot_validate",
      message:
        inspect(domain) <>
          " is a wildcard or DNS-helper name — http-01 can only issue for concrete host names"
    })
  end
end
