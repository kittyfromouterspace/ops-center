defmodule OpsCenter.Jobs.TenantCertificatesTest do
  @moduledoc """
  B-36: a project onboarded through OpsCenter got routing but no certificate,
  and the 6-hourly check recorded the default certificate's expiry against
  the tenant's name. These tests pin the three parts of the fix.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CertExpiryCheck
  alias OpsCenter.Jobs.IssueCertificate
  alias OpsCenter.Monitoring.TlsProbe

  require Ash.Query

  defp cert_for(names) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    X509.Certificate.self_signed(key, "/CN=#{hd(names)}",
      template: :server,
      extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name(names)]
    )
  end

  describe "TlsProbe.covers?/2" do
    test "an exact name is covered" do
      assert TlsProbe.covers?(cert_for(["shop.example.org"]), "shop.example.org")
    end

    test "a wildcard covers one label" do
      assert TlsProbe.covers?(cert_for(["*.example.org"]), "shop.example.org")
    end

    test "another name is not covered (the default certificate served for a tenant)" do
      refute TlsProbe.covers?(cert_for(["ops.example.net"]), "shop.example.org")
    end
  end

  describe "CertExpiryCheck when the served certificate does not cover the name" do
    setup do
      prev = Application.get_env(:ops_center, :cert_probe_fun)
      on_exit(fn -> restore(:cert_probe_fun, prev) end)

      project =
        Factory.create!(:project, %{
          domain: "shop-#{System.unique_integer([:positive])}.example.org"
        })

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{project_id: project.id, desired_version: "v1", replica_servers: ["server1"]},
        authorize?: false
      )
      |> Ash.create!()

      %{project: project}
    end

    test "records an error, not the other certificate's expiry, and requests a certificate", %{
      project: project
    } do
      Application.put_env(:ops_center, :cert_probe_fun, fn _domain ->
        {:error, {:name_mismatch, ["ops.example.net"]}}
      end)

      assert :ok = perform_job(CertExpiryCheck, %{})

      row = row_for(project.domain)
      assert row.not_after == nil
      assert row.error =~ "name_mismatch"

      assert_enqueued(
        worker: IssueCertificate,
        args: %{domain: project.domain, project_slug: project.slug}
      )
    end

    test "a covering certificate is recorded and nothing is requested", %{project: project} do
      expiry =
        DateTime.utc_now() |> DateTime.shift(day: 60) |> DateTime.truncate(:second)

      Application.put_env(:ops_center, :cert_probe_fun, fn _domain -> {:ok, expiry, "Test CA"} end)

      assert :ok = perform_job(CertExpiryCheck, %{})

      assert row_for(project.domain).error == nil
      refute_enqueued(worker: IssueCertificate, args: %{domain: project.domain})
    end
  end

  describe "CertExpiryCheck drops the status of a domain nobody serves any more (B-100)" do
    setup do
      prev = Application.get_env(:ops_center, :cert_probe_fun)
      on_exit(fn -> restore(:cert_probe_fun, prev) end)

      expiry = DateTime.utc_now() |> DateTime.shift(day: 60) |> DateTime.truncate(:second)

      Application.put_env(:ops_center, :cert_probe_fun, fn _domain -> {:ok, expiry, "Test CA"} end)

      :ok
    end

    defp served_project do
      project =
        Factory.create!(:project, %{
          domain: "shop-#{System.unique_integer([:positive])}.example.org"
        })

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{project_id: project.id, desired_version: "v1", replica_servers: ["server1"]},
        authorize?: false
      )
      |> Ash.create!()

      project
    end

    test "the row of a domain that left the list is removed; a served domain's row stays" do
      project = served_project()
      # A project's earlier name: recorded once, never served again.
      {:ok, _} = record("old-name.example.org", nil, "{:connect, :nxdomain}")

      assert :ok = perform_job(CertExpiryCheck, %{})

      assert row_for("old-name.example.org") == nil
      assert row_for(project.domain)
    end

    test "with no served domain nothing is removed (an unreadable list must not wipe the table)" do
      {:ok, _} = record("kept.example.org", nil, "{:connect, :timeout}")

      assert :ok = perform_job(CertExpiryCheck, %{})

      assert row_for("kept.example.org")
    end
  end

  describe "Project.update requests certificates for new names" do
    test "a provisioned project's new domain is requested" do
      project = provisioned_project()
      new = "new-#{project.slug}.example.org"

      {:ok, _} = Ash.update(project, %{domain: new}, action: :update, authorize?: false)

      assert_enqueued(worker: IssueCertificate, args: %{domain: new, project_slug: project.slug})
    end

    test "an added entry in domains is requested; existing names are not" do
      project = provisioned_project()
      extra = "www-#{project.slug}.example.org"

      {:ok, _} = Ash.update(project, %{domains: [extra]}, action: :update, authorize?: false)

      assert_enqueued(worker: IssueCertificate, args: %{domain: extra})
      refute_enqueued(worker: IssueCertificate, args: %{domain: project.domain})
    end

    test "an unprovisioned project requests nothing" do
      project = Factory.create!(:project)

      {:ok, _} =
        Ash.update(project, %{domain: "x-#{project.slug}.example.org"},
          action: :update,
          authorize?: false
        )

      refute_enqueued(worker: IssueCertificate)
    end

    test "becoming provisioned requests the domain and every entry in domains" do
      project =
        Factory.create!(:project, %{domains: ["alt-x.example.org", "*.wild.example.org"]})

      {:ok, _} = Ash.update(project, %{provisioned: true}, action: :update, authorize?: false)

      assert_enqueued(worker: IssueCertificate, args: %{domain: project.domain})
      assert_enqueued(worker: IssueCertificate, args: %{domain: "alt-x.example.org"})
      refute_enqueued(worker: IssueCertificate, args: %{domain: "*.wild.example.org"})
    end
  end

  # Provisioned, with the requests that provisioning itself made cleared, so a
  # test sees only what its own update enqueued.
  defp provisioned_project do
    project = Factory.create!(:project)
    {:ok, project} = Ash.update(project, %{provisioned: true}, action: :update, authorize?: false)
    OpsCenter.Repo.delete_all(Oban.Job)
    project
  end

  defp row_for(domain) do
    CertificateStatus
    |> Ash.Query.filter(domain == ^domain)
    |> Ash.read_one!(authorize?: false)
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, value), do: Application.put_env(:ops_center, key, value)

  describe "IssueCertificate.request/2 skips what http-01 cannot or need not issue (review)" do
    test "names that cannot pass http-01" do
      for name <-
            ~w(localhost ops-center.internal app.local box.lan x.localhost a.test b.invalid c.example 10.0.0.5 ::1) do
        IssueCertificate.request(name, nil)
      end

      refute_enqueued(worker: IssueCertificate)
    end

    test "a public name is requested" do
      IssueCertificate.request("shop.example.org", nil)
      assert_enqueued(worker: IssueCertificate, args: %{domain: "shop.example.org"})
    end

    test "internal-audience and platform projects are skipped" do
      internal = Factory.create!(:project, %{audience: :internal})
      IssueCertificate.request("int.example.org", internal.slug)

      platform = Factory.create!(:project)
      {:ok, platform} = Ash.update(platform, %{}, action: :adopt_as_system, authorize?: false)
      IssueCertificate.request("plat.example.org", platform.slug)

      refute_enqueued(worker: IssueCertificate)
    end

    test "a name with a covering certificate valid for more than 30 days is skipped" do
      far = DateTime.shift(DateTime.utc_now(), day: 60)
      near = DateTime.shift(DateTime.utc_now(), day: 10)
      record("ok.example.org", far, nil)
      record("soon.example.org", near, nil)
      record("broken.example.org", far, "{:name_mismatch, []}")

      for n <- ~w(ok.example.org soon.example.org broken.example.org),
          do: IssueCertificate.request(n, nil)

      refute_enqueued(worker: IssueCertificate, args: %{domain: "ok.example.org"})
      assert_enqueued(worker: IssueCertificate, args: %{domain: "soon.example.org"})
      assert_enqueued(worker: IssueCertificate, args: %{domain: "broken.example.org"})
    end
  end

  defp record(domain, not_after, error) do
    CertificateStatus.record(
      domain,
      %{
        not_after: not_after,
        issuer: "Test CA",
        project_slug: nil,
        checked_at: DateTime.utc_now(),
        error: error
      },
      authorize?: false
    )
  end
end
