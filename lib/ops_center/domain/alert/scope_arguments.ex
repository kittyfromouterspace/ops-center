defmodule OpsCenter.Domain.Alert.ScopeArguments do
  @moduledoc """
  The `project` / `category` / `owned_only` arguments every alert board read
  takes, declared once. Applied by `Alert.Preparations.ScopeFilter`.
  """

  @doc false
  defmacro scope_arguments do
    quote do
      argument :project, :string,
        allow_nil?: true,
        description: "Project slug: alerts that project owns or is affected by (shared database, a host it runs on)."

      argument :category, :atom,
        allow_nil?: true,
        constraints: [one_of: OpsCenter.Monitoring.Category.all()],
        description:
          "What kind of work fixes it: availability, deploy, capacity, database, dependencies, host_updates, security, application, platform."

      argument :owned_only, :boolean,
        default: false,
        description: "With `project`: only alerts that project OWNS — an agent's work batch."

      prepare OpsCenter.Domain.Alert.Preparations.ScopeFilter
    end
  end
end
