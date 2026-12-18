defmodule OpsCenter.Monitoring.ProgressObservation do
  @moduledoc """
  Cross-tick state for progress-based monitoring rules (B-3418).

  A progress stall is a *comparison*: the same batch, with byte-identical
  counters, observed twice. A rule cannot make that comparison from one tick's
  HTTP response, so it needs somewhere to remember the last observation. This
  GenServer owns a small public ETS table keyed by server name and supplies an
  atomic read-and-advance:

      previous = ProgressObservation.observe(server, observation, observed_at)

  The stored observation is the **start of the current frozen streak**: when the
  batch uid or the progress fingerprint changes (or a new batch appears), the
  clock resets to this tick and the observed rate is recomputed. When they are
  identical, the old `observed_at` is kept so the rule's frozen duration keeps
  growing across ticks.

  State is intentionally process-local and best-effort. The monitoring leader
  evaluates rules; if it moves, the new node simply starts a fresh streak rather
  than firing on state it did not observe.
  """

  use GenServer

  @table :ops_center_progress_observations

  @doc "Start the observation store (started under `OpsCenter.Monitoring.Supervisor`)."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put(opts, :name, __MODULE__))
  end

  @doc """
  Read the previous observation for `server` and store `observation`.

  Returns the previous observation (`nil` on the first tick). When `observation`
  describes the same batch and the same progress fingerprint as the previous
  one, the previous `observed_at` and `last_rate` are preserved, so a freeze is
  measured from when the counters first stopped moving.
  """
  @spec observe(String.t(), map(), integer()) :: map() | nil
  def observe(server, observation, observed_at) when is_binary(server) and is_map(observation) do
    GenServer.call(__MODULE__, {:observe, server, observation, observed_at})
  end

  @doc "Forget a server (no batch in flight, or a rule reset)."
  @spec clear(String.t()) :: :ok
  def clear(server) when is_binary(server) do
    GenServer.call(__MODULE__, {:clear, server})
  end

  @impl true
  def init(:ok) do
    # A named ETS table can outlive a crashed GenServer in a test that restarts
    # the supervision tree; adopt it rather than crashing on a duplicate name.
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:observe, server, observation, observed_at}, _from, state) do
    previous = lookup(server)
    frozen? = frozen_streak?(previous, observation)
    observation = put_in(observation, [:observed_at], observed_at)

    stored =
      if frozen? do
        observation
        |> Map.put(:observed_at, previous.observed_at)
        |> Map.put(:last_rate, Map.get(previous, :last_rate))
      else
        Map.put(observation, :last_rate, rate(previous, observation))
      end

    :ets.insert(@table, {server, stored})
    {:reply, previous, state}
  end

  def handle_call({:clear, server}, _from, state) do
    :ets.delete(@table, server)
    {:reply, :ok, state}
  end

  defp lookup(server) do
    case :ets.lookup(@table, server) do
      [{^server, observation}] -> observation
      [] -> nil
    end
  end

  defp frozen_streak?(nil, _observation), do: false

  defp frozen_streak?(previous, observation) do
    uid = Map.get(observation, :batch_uid)
    fingerprint = Map.get(observation, :fingerprint)

    not is_nil(uid) and not is_nil(fingerprint) and
      Map.get(previous, :batch_uid) == uid and
      Map.get(previous, :fingerprint) == fingerprint
  end

  # Documents per second over the last *advancing* interval. Kept across a
  # freeze so the alert can still offer an ETA ("if it resumes at the last
  # observed rate, ~80 min left") without claiming the batch is moving now.
  defp rate(nil, _observation), do: nil

  defp rate(previous, observation) do
    # A different batch's counter is not this batch's baseline.
    if Map.get(previous, :batch_uid) == Map.get(observation, :batch_uid) do
      rate_same_batch(previous, observation)
    end
  end

  defp rate_same_batch(previous, observation) do
    before = Map.get(previous, :finished)
    current = Map.get(observation, :finished)

    with true <- is_number(before) and is_number(current),
         elapsed when is_number(elapsed) and elapsed > 0 <-
           observation.observed_at - previous.observed_at do
      max((current - before) / elapsed, 0)
    else
      _ -> Map.get(previous, :last_rate)
    end
  end
end
