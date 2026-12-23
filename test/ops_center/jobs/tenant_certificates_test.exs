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
end
