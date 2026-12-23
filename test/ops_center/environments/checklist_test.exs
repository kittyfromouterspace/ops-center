defmodule OpsCenter.Environments.ChecklistTest do
  @moduledoc """
  B-5261: an environment counts as ready when it is provisioned, every secret
  has a value and an active binding, every domain resolves and has a valid
  certificate, and an instance per server is healthy.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Environments.Checklist
  alias OpsCenter.Factory

  setup do
    project =
      Factory.create!(:project, %{
        slug: "shop",
        domain: "shop.example.org",
        domains: ["www.shop.example.org"],
        target_servers: ["alpha", "beta"],
        environment: :live
      })

    %{project: project}
  end

  defp binding!(env, service, key, active) do
    ContainerBinding
    |> Ash.Changeset.for_create(:create, %{
      project_slug: "shop",
      env_var_name: env,
      secret_service: service,
      secret_key: key,
      is_active: active
    })
    |> Ash.create!(authorize?: false)
  end

  defp cert!(domain, not_after, error \\ nil) do
    CertificateStatus
    |> Ash.Changeset.for_create(:record, %{
      domain: domain,
      project_slug: "shop",
      not_after: not_after,
      checked_at: DateTime.truncate(DateTime.utc_now(), :second),
      error: error
    })
    |> Ash.create!(authorize?: false)
  end

  defp item(list, id), do: Enum.find(list.items, &(&1.id == id))

  defp resolves(names), do: fn name -> name in names end

  test "a fresh live project lists everything that is still open", %{project: p} do
    binding!("STRIPE_SECRET", "shop", "stripe_secret", false)

    list = Checklist.for_project(p, resolves: resolves([]), healthy: fn _ -> 0 end)

    refute list.complete?
    assert item(list, :provisioned).ok? == false
    assert item(list, {:secret, "STRIPE_SECRET"}).detail =~ "no value"
    assert item(list, {:domain, "shop.example.org"}).detail =~ "does not resolve"
    assert item(list, :instances).detail =~ "0 of 2"
  end

  test "a value set but a staged binding says to activate it", %{project: p} do
    binding!("STRIPE_SECRET", "shop", "stripe_secret", false)

    Secret.set_secret("shop", "stripe_secret", "placeholder-value-for-tests", "test", authorize?: false)

    list = Checklist.for_project(p, resolves: resolves([]), healthy: fn _ -> 0 end)
    secret = item(list, {:secret, "STRIPE_SECRET"})
    refute secret.ok?
    assert secret.detail =~ "activate"
  end

  test "a domain that resolves without a certificate is still open", %{project: p} do
    list =
      Checklist.for_project(p, resolves: resolves(["shop.example.org"]), healthy: fn _ -> 2 end)

    assert item(list, {:domain, "shop.example.org"}).detail =~ "certificate"
  end

  test "everything done is complete", %{project: p} do
    {:ok, p} =
      p
      |> Ash.Changeset.for_update(:update, %{provisioned: true}, authorize?: false)
      |> Ash.update()

    binding!("STRIPE_SECRET", "shop", "stripe_secret", true)

    Secret.set_secret("shop", "stripe_secret", "placeholder-value-for-tests", "test", authorize?: false)

    later = DateTime.utc_now() |> DateTime.shift(day: 60) |> DateTime.truncate(:second)
    cert!("shop.example.org", later)
    cert!("www.shop.example.org", later)

    list =
      Checklist.for_project(p,
        resolves: resolves(["shop.example.org", "www.shop.example.org"]),
        healthy: fn _ -> 2 end
      )

    assert Enum.all?(list.items, & &1.ok?), inspect(Enum.reject(list.items, & &1.ok?))
    assert list.complete?
  end

  test "a certificate with an error or one that expired doesn't count", %{project: p} do
    cert!(
      "shop.example.org",
      DateTime.utc_now() |> DateTime.shift(day: -1) |> DateTime.truncate(:second)
    )

    cert!("www.shop.example.org", nil, "{:name_mismatch, []}")

    list =
      Checklist.for_project(p,
        resolves: resolves(["shop.example.org", "www.shop.example.org"]),
        healthy: fn _ -> 2 end
      )

    refute item(list, {:domain, "shop.example.org"}).ok?
    refute item(list, {:domain, "www.shop.example.org"}).ok?
  end
end
