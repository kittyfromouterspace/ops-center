defmodule OpsCenter.Monitoring.PublicEndpointProbeTest do
  @moduledoc """
  B-1000: `CertExpiryCheck` sourced its domain list from the UPTIME probe's skip
  list. `ops-center.example.org` is excluded there on purpose (B-118 — it is not a web endpoint
  worth polling), but HAProxy terminates TLS for it regardless, so it served a
  certificate that had expired 2026-06-25 for ~6 weeks on both edges while
  `tls_certificate_expiring` had no row to fire on.

  "Worth an uptime probe" and "needs a valid certificate" are different questions.
  These tests pin them apart.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Monitoring.PublicEndpointProbe

  defp project_with_domains!(domain, domains) do
    project = OpsCenter.Factory.create!(:project, %{domain: domain, domains: domains})

    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: project.id}, authorize?: false)
    |> Ash.create!()

    project
  end

  defp domains_for(purpose) do
    purpose |> PublicEndpointProbe.list_domains() |> MapSet.new(& &1.domain)
  end

  describe "the :http and :tls domain sets are different questions" do
    test "a name excluded from uptime probing is still checked for its certificate" do
      # ops-center.example.org is the real @default_skip_domains entry that caused the incident.
      project_with_domains!("blog.example.org", ["ops-center.example.org"])

      http = domains_for(:http)
      tls = domains_for(:tls)

      # Unchanged: it is still not worth an uptime probe.
      refute MapSet.member?(http, "ops-center.example.org")

      # The fix: it DOES terminate TLS, so it must be certificate-checked.
      assert MapSet.member?(tls, "ops-center.example.org")

      # The primary domain is in both, as before.
      assert MapSet.member?(http, "blog.example.org")
      assert MapSet.member?(tls, "blog.example.org")
    end

    test "an mta-sts name is TLS-checked but not uptime-probed" do
      project_with_domains!("app.example.com", ["mta-sts.app.example.com"])

      refute MapSet.member?(domains_for(:http), "mta-sts.app.example.com")

      # MTA-STS policy is served over HTTPS, so its certificate matters even
      # though an uptime probe of it is meaningless.
      assert MapSet.member?(domains_for(:tls), "mta-sts.app.example.com")
    end

    test "B-2839: an .internal name is TLS-checked but not uptime-probed" do
      project_with_domains!("ops-center.ops-center.example.org", ["build-agent.internal"])

      refute MapSet.member?(domains_for(:http), "build-agent.internal")

      # The edge still terminates TLS for the name (B-1470), so its expiry
      # is checked even though the name cannot be probed from outside.
      assert MapSet.member?(domains_for(:tls), "build-agent.internal")
    end

    test "the :tls set is a superset of the :http set" do
      project_with_domains!("blog.example.org", ["ops-center.example.org", "mta-sts.example.com"])

      assert MapSet.subset?(domains_for(:http), domains_for(:tls))
    end
  end

  describe "unprobeable names are excluded from BOTH" do
    test "a wildcard is not a host, for either question" do
      project_with_domains!("other.example.org", ["*.other.example.org", "*.llf.sh"])

      for purpose <- [:http, :tls] do
        set = domains_for(purpose)
        refute MapSet.member?(set, "*.other.example.org")
        refute MapSet.member?(set, "*.llf.sh")
      end

      # The apex it was issued for is still covered.
      assert MapSet.member?(domains_for(:tls), "other.example.org")
    end

    test "a _-prefixed DNS helper has no listener and no certificate" do
      project_with_domains!("example.com", ["_dmarc.example.com"])

      for purpose <- [:http, :tls] do
        refute MapSet.member?(domains_for(purpose), "_dmarc.example.com")
      end
    end
  end

  describe "backwards compatibility" do
    test "list_domains/0 still answers the :http question" do
      project_with_domains!("blog.example.org", ["ops-center.example.org"])

      zero_arity = MapSet.new(PublicEndpointProbe.list_domains(), & &1.domain)

      assert MapSet.equal?(zero_arity, domains_for(:http))
    end
  end

  describe "the probe path (B-2836)" do
    test "probes /health, not the domain root" do
      assert PublicEndpointProbe.probe_url("blog.example.org") ==
               "https://blog.example.org/health"

      assert PublicEndpointProbe.probe_url("app.example.com") == "https://app.example.com/health"
    end
  end
end
