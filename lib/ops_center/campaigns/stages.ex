defmodule OpsCenter.Campaigns.Stages do
  @moduledoc """
  Pure stage machine for campaigns (B-3260).

  Stages are distinct from backlog statuses: "the ticket is shipped" is not
  "the campaign is live". Every transition carries an entry gate and an actor
  class, so an agent can propose but a human approves and graduates.

  `next/3` is deliberately side-effect free. `OpsCenter.Campaigns.advance/3`
  is the only writer; it persists the new stage and appends the activity row.
  """

  @stages OpsCenter.Domain.Campaign.stages()

  @transitions %{
    draft: [:proposed, :abandoned],
    proposed: [:gated, :abandoned],
    gated: [:ready, :abandoned],
    ready: [:live, :abandoned],
    live: [:observing, :abandoned],
    observing: [:evaluating, :abandoned],
    evaluating: [:graduated, :observing, :abandoned],
    graduated: [],
    abandoned: []
  }

  @doc "Allowed forward transitions from a stage."
  def transitions(stage) when is_atom(stage), do: Map.get(@transitions, stage, [])

  @doc "Whether `to` is an allowed transition from `from`."
  def can_transition?(from, to), do: to in transitions(from)

  @doc """
  Validate a stage transition against its entry gate.

  `context` is a map with the fields the gate needs:

    * `draft -> proposed`: `hypothesis`, `project_slug`, `primary_metric_key`
    * `proposed -> gated`: `session_id` or `approval_id`
    * `gated -> ready`: `approval` == `:approved`, `payload_hash` matching
      `approved_payload_hash`, and `actor_class` == `:human`
    * `ready -> live`: `mode` in `[:propose, :authoritative]`
    * `live -> observing`: `closed_buckets` >= 1
    * `observing -> evaluating`: `window_closed?` true
    * `evaluating -> graduated`: `actor_class` == `:human` and `signals` non-empty

  Returns `{:ok, to}` or `{:error, reason}`. `:paused` and `:blocked` are
  orthogonal flags handled by `pause/1` and `unblock/1`, not stages.
  """
  def next(from, to, context \\ %{})

  def next(from, to, _context) when not is_atom(from) or not is_atom(to) do
    {:error, :invalid_stage}
  end

  def next(from, to, _context) when from not in @stages or to not in @stages do
    {:error, :invalid_stage}
  end

  def next(:draft, :proposed, context) do
    required = [:hypothesis, :project_slug, :primary_metric_key]

    case missing(context, required) do
      [] -> {:ok, :proposed}
      fields -> {:error, {:missing_fields, fields}}
    end
  end

  def next(:proposed, :gated, context) do
    if present?(context[:session_id]) or present?(context[:approval_id]) do
      {:ok, :gated}
    else
      {:error, :approval_reference_required}
    end
  end

  def next(:gated, :ready, context) do
    cond do
      context[:actor_class] != :human ->
        {:error, :human_approval_required}

      context[:approval] != :approved ->
        {:error, :approval_not_granted}

      not present?(context[:payload_hash]) ->
        {:error, :payload_hash_required}

      context[:payload_hash] != context[:approved_payload_hash] ->
        {:error, :payload_hash_mismatch}

      true ->
        {:ok, :ready}
    end
  end

  def next(:ready, :live, context) do
    if context[:mode] in [:propose, :authoritative] do
      {:ok, :live}
    else
      {:error, :mode_off}
    end
  end

  def next(:live, :observing, context) do
    if (context[:closed_buckets] || 0) >= 1 do
      {:ok, :observing}
    else
      {:error, :no_closed_bucket}
    end
  end

  def next(:observing, :evaluating, context) do
    if context[:window_closed?] == true do
      {:ok, :evaluating}
    else
      {:error, :observation_window_open}
    end
  end

  def next(:evaluating, :graduated, context) do
    cond do
      context[:actor_class] != :human -> {:error, :human_verdict_required}
      Enum.empty?(context[:signals] || []) -> {:error, :signals_required}
      true -> {:ok, :graduated}
    end
  end

  def next(:evaluating, :observing, _context), do: {:ok, :observing}

  def next(_from, :abandoned, _context), do: {:ok, :abandoned}

  def next(_from, _to, _context), do: {:error, :invalid_transition}

  @doc """
  A paused campaign is a flag, not a stage: the agent may pause, only a human
  may resume. Blocking is system-owned and human-cleared.
  """
  def can_pause?(:agent), do: true
  def can_pause?(:human), do: true
  def can_pause?(_), do: false

  def can_resume?(:human), do: true
  def can_resume?(_), do: false

  def can_unblock?(:human), do: true
  def can_unblock?(_), do: false

  defp missing(context, fields) do
    Enum.reject(fields, fn field -> present?(context[field]) end)
  end

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(value) when is_list(value), do: value != []
  defp present?(_), do: true
end
