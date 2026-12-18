defmodule OpsCenter.Monitoring.Rules.SecretRotationDue do
  @moduledoc """
  B-3077: a project runs on secrets nobody has rotated in a long time.

  One finding per project: how many of the secrets it is bound to (active
  `ContainerBinding`s) have not changed in `@max_age_days`, and which. A
  Secret's `updated_at` moves on every `set_secret`, so it is the last
  rotation date. That is also what the config hash fingerprints, so this rule
  sees exactly what a rotation would restart.

  Dashboard only. Old is not broken; this is the standing report that keeps
  rotation routine instead of a yearly surprise. Unbound secrets are left out:
  nothing runs on them. Retiring them is the cleanup in the runbook.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Monitoring.Finding

  @max_age_days 180

  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Rotation follows secret-rotation.md, one class at a time."}

  @impl true
  def runbook_path, do: "secret-rotation.md"

  @impl true
  def route, do: :dashboard

  @impl true
  def remediation_hint do
    "Bound secrets older than #{@max_age_days} days. Rotate per class following " <>
      "infrastructure/runbooks/secret-rotation.md; values are never shown here."
  end

  @impl true
  def evaluate do
    with {:ok, secrets} <- safe_read(Secret),
         {:ok, bindings} <- safe_read(ContainerBinding) do
      findings_for(secrets, bindings)
    else
      _ -> []
    end
  end

  @doc "Pure core: secrets + bindings → one finding per project. Public for testing."
  def findings_for(secrets, bindings, now \\ DateTime.utc_now()) do
    cutoff = DateTime.shift(now, day: -@max_age_days)
    by_ref = Map.new(secrets, &{{&1.service, &1.key}, &1})

    bindings
    |> Enum.filter(& &1.is_active)
    |> Enum.flat_map(fn b ->
      case Map.get(by_ref, {b.secret_service, b.secret_key}) do
        # B-3233: a sealed value that is not a credential (hostname, URL, path,
        # boolean) is config. It must not bury the real rotation debt.
        %{rotatable: false} ->
          []

        %{updated_at: %DateTime{} = at} = s ->
          if DateTime.before?(at, cutoff), do: [{b.project_slug, b.env_var_name, s, at}], else: []

        _ ->
          []
      end
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {project, rows} -> finding(project, rows, now) end)
  end

  defp finding(project, rows, now) do
    rows = Enum.sort_by(rows, fn {_, _, _, at} -> DateTime.to_unix(at) end)
    {_, _, _, oldest} = hd(rows)
    days = div(DateTime.diff(now, oldest, :second), 86_400)
    vars = Enum.map(rows, &elem(&1, 1))

    %Finding{
      rule_module: __MODULE__,
      scope_key: project,
      project: project,
      severity: :info,
      message:
        "#{project}: #{length(rows)} bound secret(s) not rotated in #{@max_age_days}+ days " <>
          "(oldest #{days} days): #{Enum.join(Enum.take(vars, 12), ", ")}" <>
          if(length(vars) > 12, do: ", …", else: ""),
      metadata: %{"count" => length(rows), "oldest_days" => days, "env_vars" => vars}
    }
  end
end
