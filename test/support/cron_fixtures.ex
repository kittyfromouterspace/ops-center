defmodule OpsCenter.CronFixtures do
  @moduledoc "B-21 test fixtures: a project with replicas, a trigger secret, and crons."

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  def uniq(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  def project!(attrs \\ %{}) do
    Factory.create!(
      :project,
      Map.merge(%{slug: uniq("cronp"), port: 3000, health_check_strategy: :http}, attrs)
    )
  end

  def server!, do: Factory.create!(:server, %{name: uniq("cron-srv")})

  def replica!(project, server, ip, attrs \\ %{}) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      Map.merge(
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: uniq("vm"),
          health: :ok,
          observed_ip: ip,
          last_heartbeat_at: DateTime.utc_now()
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!()
  end

  @doc "A binding to a freshly generated secret value; returns the value for assertions."
  def trigger_secret!(project, env \\ "CRON_SECRET") do
    value = Base.encode16(:crypto.strong_rand_bytes(16))
    key = uniq("cron_secret_")
    :ok = Secret.set_secret(project.slug, key, value, "test", authorize?: false)

    ContainerBinding.create_binding!(
      %{
        project_slug: project.slug,
        env_var_name: env,
        secret_service: project.slug,
        secret_key: key,
        via: :bundle
      },
      authorize?: false
    )

    value
  end

  def cron!(project, attrs \\ %{}) do
    Cron.upsert!(
      Map.merge(
        %{
          project_id: project.id,
          name: uniq("job-"),
          schedule: "*/10 * * * *",
          path: "/api/cron/x"
        },
        attrs
      ),
      authorize?: false
    )
  end
end
