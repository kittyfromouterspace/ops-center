defmodule OpsCenter.ControlPlane.Converger.DivergenceRecorder do
  @moduledoc """
  Persists what each Converger currently sees, so `/drift` can show it (§1.6) and
  a shadow soak can be reviewed instead of guessed at.

  The Runner already emitted `[:ops_center, :converger, :divergence]` telemetry;
  nothing consumed it, and telemetry handlers do not cross the BEAM cluster
  anyway (the B-875 lesson). This writes the same facts somewhere every node — and
  every operator — can read.

  ## Leader-only, and why that is safe here

  Only the leader records. Every node runs every converger and diagnoses the same
  underlying truth, so the leader's view is COMPLETE, not a sample — which is what
  separates this from B-875, where the leader's clock advanced only on the ticks
  the leader happened to win. One writer is also what lets `sweep/2` clear rows
  that are no longer diverged without two nodes fighting over the set.

  ## Fail-soft, always

  Every function swallows its own errors and returns `:ok`. Recording is
  observation, not control: a DB blip must never fail a converger tick, and it
  must certainly never stop a converge that was about to fix something.
  """

  alias OpsCenter.Domain.ConvergerDivergence

  require Ash.Query
  require Logger

  @summary_limit 300

  @doc """
  Upsert one currently-observed divergence. `mode` is recorded so the dashboard can
  distinguish "surfaced but deliberately not acted on" (`:shadow`) from a converger
  that is armed.
  """
  def observed(converger, dkey, divergence, mode) do
    if leader?() do
      ConvergerDivergence
      |> Ash.Changeset.for_create(
        :record,
        %{
          converger: to_string(converger),
          divergence_key: stringify(dkey),
          node_name: to_string(node()),
          mode: mode,
          summary: summarise(divergence),
          payload: payload(divergence),
          last_seen_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    :ok
  rescue
    e ->
      Logger.debug("DivergenceRecorder.observed failed (non-fatal): #{Exception.message(e)}")
      :ok
  end

  @doc "Record the outcome of a converge attempt against an already-observed row."
  def converged(converger, dkey, outcome, error \\ nil) do
    if leader?() do
      case find(converger, dkey) do
        nil ->
          :ok

        row ->
          row
          |> Ash.Changeset.for_update(
            :update,
            %{
              converge_attempted_at: DateTime.utc_now(),
              converge_outcome: outcome,
              converge_error: error && stringify(error)
            },
            authorize?: false
          )
          |> Ash.update!()
      end
    end

    :ok
  rescue
    e ->
      Logger.debug("DivergenceRecorder.converged failed (non-fatal): #{Exception.message(e)}")
      :ok
  end

  @doc """
  Clear rows for `converger` whose key is not in `live_keys` — i.e. divergences
  that have since resolved.

  This is what keeps the table a CURRENT-STATE view rather than a log (B-107: an
  append-only decision table reached 1.1M rows and taxed the leader). A converger
  whose tick errored never reaches here, so a failed observation cannot be
  mistaken for "everything cleared".
  """
  def sweep(converger, live_keys) do
    if leader?() do
      keep = MapSet.new(live_keys, &stringify/1)

      ConvergerDivergence
      |> Ash.Query.filter(converger == ^to_string(converger))
      |> Ash.read!(authorize?: false)
      |> Enum.reject(&MapSet.member?(keep, &1.divergence_key))
      |> Enum.each(&Ash.destroy!(&1, authorize?: false))
    end

    :ok
  rescue
    e ->
      Logger.debug("DivergenceRecorder.sweep failed (non-fatal): #{Exception.message(e)}")
      :ok
  end

  @doc "Every current divergence, newest-first by when it was first seen."
  def current(actor) do
    case Ash.read(ConvergerDivergence, actor: actor) do
      {:ok, rows} -> Enum.sort_by(rows, & &1.first_seen_at, {:desc, DateTime})
      _ -> []
    end
  rescue
    _ -> []
  end

  # ---- internals ----

  defp find(converger, dkey) do
    ConvergerDivergence
    |> Ash.Query.filter(converger == ^to_string(converger) and divergence_key == ^stringify(dkey))
    |> Ash.read!(authorize?: false)
    |> List.first()
  rescue
    _ -> nil
  end

  # `:leader` (default) — only the leader records, so `sweep/2` has one writer and
  # two nodes cannot fight over which divergences are still open.
  # `:any` — every node records. Set in test, where there is no Oban peer and a
  # leader-gated writer would be permanently inert: a recorder nothing can
  # exercise is exactly the B-768 shape this table exists to expose, and it would
  # be embarrassing to reproduce it here.
  defp leader? do
    case Application.get_env(:ops_center, :converger_divergence_writer, :leader) do
      :any -> true
      _ -> OpsCenter.Monitoring.LeaderElection.leader?()
    end
  rescue
    _ -> false
  end

  defp stringify(term) when is_binary(term), do: term
  defp stringify(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  defp summarise(divergence) do
    divergence
    |> inspect(limit: 8, printable_limit: @summary_limit)
    |> String.slice(0, @summary_limit)
  end

  # Keep a map divergence as a map so the dashboard can render fields; anything
  # else is wrapped so the column type stays honest.
  defp payload(%{} = divergence) when not is_struct(divergence) do
    Map.new(divergence, fn {k, v} -> {to_string(k), stringify_value(v)} end)
  end

  defp payload(other), do: %{"value" => summarise(other)}

  defp stringify_value(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp stringify_value(v) when is_atom(v), do: to_string(v)
  defp stringify_value(v), do: inspect(v, limit: 8)
end
