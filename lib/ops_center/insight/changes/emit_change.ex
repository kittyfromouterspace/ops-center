defmodule OpsCenter.Insight.Changes.EmitChange do
  @moduledoc """
  B-2479 follow-up: Ash `after_action` change on the Project / Secret /
  ContainerBinding write actions. Records a `ChangeEvent` (names only) and a
  `:change` signal per affected project.

  Best-effort and post-commit: it never fails, rolls back or slows the write it
  observes beyond one insert per affected project; any error is logged.

  `opts[:kind]` is `:config` (Project), `:secret` or `:binding`.

    * `:config` — only when a key of `Project.config` was added, removed or
      changed (or composition / domains / target_servers moved). Subjects are the
      changed key NAMES; the values are never read into the event.
    * `:secret` — subject `service/key`; one event per project with an active
      binding to it. The value and ciphertext are never touched.
    * `:binding` — subject the env var name; the project the binding belongs to.
  """

  use Ash.Resource.Change

  alias OpsCenter.Insight.ChangeEvent
  alias OpsCenter.Insight.Signals

  require Logger

  # B-30: repo and branch decide which code runs with the project's secrets, so a
  # change is on the timeline (field names only, like every subject here).
  @project_shape_fields [:composition, :domains, :target_servers, :repo, :branch]

  @impl true
  def change(changeset, opts, context) do
    kind = Keyword.fetch!(opts, :kind)
    before = changeset.data

    Ash.Changeset.after_action(changeset, fn changeset, result ->
      record(kind, changeset.action_type, before, result, actor_name(context.actor))
      {:ok, result}
    end)
  end

  @doc false
  def record(kind, action_type, before, result, actor) do
    for {slug, subjects} <- targets(kind, before, result), subjects != [] do
      {:ok, event} =
        ChangeEvent.create(
          %{
            kind: kind,
            action: action_type,
            project_slug: slug,
            subjects: subjects,
            actor: actor
          },
          authorize?: false
        )

      Signals.emit(%{
        kind: :change,
        source_ref: "change_events:#{event.id}",
        entities: ["project:#{slug}"],
        facts: %{
          "change" => to_string(kind),
          "action" => to_string(action_type),
          "subjects" => subjects
        },
        observed_at: event.occurred_at
      })
    end

    :ok
  rescue
    e ->
      Logger.warning("Insight.EmitChange #{kind} failed: #{Exception.message(e)}")
      :ok
  end

  @doc "Config keys (names) whose value differs between two maps (pure)."
  @spec changed_keys(map() | nil, map() | nil) :: [String.t()]
  def changed_keys(a, b) do
    a = stringify(a)
    b = stringify(b)

    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.reject(&(Map.get(a, &1) == Map.get(b, &1)))
    |> Enum.sort()
  end

  defp targets(:config, before, project) do
    keys = changed_keys(before && Map.get(before, :config), project.config)

    shape =
      for f <- @project_shape_fields,
          before && Map.get(before, f) != Map.get(project, f),
          do: Atom.to_string(f)

    [{project.slug, keys ++ shape}]
  end

  defp targets(:secret, _before, secret) do
    require Ash.Query

    subject = "#{secret.service}/#{secret.key}"

    OpsCenter.Domain.ContainerBinding
    |> Ash.Query.filter(secret_service == ^secret.service and secret_key == ^secret.key and is_active == true)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.project_slug)
    |> Enum.uniq()
    |> Enum.map(&{&1, [subject]})
  end

  defp targets(:binding, _before, binding), do: [{binding.project_slug, [binding.env_var_name]}]

  defp stringify(nil), do: %{}
  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp actor_name(nil), do: nil

  defp actor_name(actor) do
    Enum.find_value([:email, :name, :id], fn k -> (v = Map.get(actor, k)) && to_string(v) end)
  end
end
