defmodule OpsCenter.Domain.ProjectIntent.Validations.ControlPlaneAdoption do
  @moduledoc """
  Keeps OpsCenter from taking itself over before it can configure itself (B-5043).

  After a bring-up the control plane runs from an env file written by Ansible,
  and its own project is paused. Resuming the project makes the reconciler
  restart it with the env that `EnvBuilder` generates from the secret bindings.
  If a value it needs to boot is not bound yet, the new control plane never
  comes up, and nothing is left to repair it. So resuming is refused, naming
  what is missing, until the generated env is complete.
  """

  use Ash.Resource.Validation

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.Project

  # config/runtime.exs raises, or the node cannot join its cluster, without these.
  @required ~w(DATABASE_URL SECRET_KEY_BASE CLOAK_KEYS TOKEN_SIGNING_SECRET OAUTH2_SIGNING_SECRET
               FUSEBOX_COOKIE INTERNAL_API_TOKEN FLEET_SERVERS PHX_HOST)

  @impl true
  def validate(%{data: %{paused: true} = intent} = changeset, _opts, _context) do
    with false <- Ash.Changeset.get_attribute(changeset, :paused),
         {:ok, %{system: true, slug: "ops_center"} = project} <-
           Ash.get(Project, intent.project_id, authorize?: false),
         [_ | _] = missing <- missing(project, servers(changeset, project)) do
      {:error,
       field: :paused, message: "OpsCenter cannot manage itself yet: bind #{Enum.join(missing, ", ")} to it first"}
    else
      _ -> :ok
    end
  end

  def validate(_changeset, _opts, _context), do: :ok

  defp servers(changeset, project) do
    case Ash.Changeset.get_attribute(changeset, :replica_servers) || [] do
      [] ->
        if project.target_servers in [nil, []],
          do: [OpsCenter.Topology.default_server()],
          else: project.target_servers

      servers ->
        servers
    end
  end

  @doc "The boot settings `EnvBuilder` cannot render yet for any of `servers` (names only)."
  @spec missing(map(), [String.t()]) :: [String.t()]
  def missing(project, servers) do
    servers
    |> Enum.flat_map(fn server ->
      env = EnvBuilder.build_map(project, server)
      Enum.filter(@required, &(Map.get(env, &1) in [nil, ""]))
    end)
    |> Enum.uniq()
  end
end
