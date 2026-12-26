# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# Seeds a single EXAMPLE project so a fresh install boots with something
# visible. Real projects are created through the UI/MCP project-onboarding
# flow (stack profile, database, secrets, domains) — never by editing this
# file with your organisation's values. Those belong in your
# ops-center-mgmt fork / your OpsCenter instance.
#
# The host agent (ops-center-host, formerly fusebox) is deployed by Ansible
# on the host, not seeded as a project.

alias OpsCenter.Domain.Project

projects = [
  %{
    name: "Demo",
    slug: "demo",
    repo: "example-org/demo",
    branch: "main",
    domain: "demo.example.org",
    database_name: "demo",
    memory_mb: 512,
    cpu_units: 1,
    health_path: "/health",
    port: 4000,
    release_module: "Demo.Release",
    release_name: "demo",
    deploy_strategy: :rolling,
    project_type: :standard
    # target_servers intentionally unset: state your hosts explicitly
    # (e.g. ["compute1", "compute2"]) once your fleet exists.
  }
]

for attrs <- projects do
  case Project.by_slug(attrs.slug, authorize?: false, not_found_error?: false) do
    # B-5396: a lookup that finds nothing is {:ok, nil}, not an error.
    {:ok, %Project{}} ->
      IO.puts("Project #{attrs.slug} already exists, skipping.")

    {:error, error} ->
      IO.puts("Could not look up #{attrs.slug}: #{Exception.message(error)}")

    {:ok, nil} ->
      case Project.create(attrs, authorize?: false) do
        {:ok, project} ->
          IO.puts("Created project #{project.slug} (#{project.name})")

        {:error, error} ->
          IO.puts("Failed to create #{attrs.slug}: #{inspect(error)}")
      end
  end
end
