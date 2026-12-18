defmodule OpsCenter.ControlPlane.IntentNotificationListener do
  @moduledoc """
  Listens for `pg_notify('intent_changed', project_id)` events emitted by the
  `promote_intent_on_ready_artifact` DB trigger. On notification, broadcasts to
  the `:intents` PubSub topic so `Reconciler.Loop` reacts immediately.

  This is the OpsCenter-side half of the B-022 trigger path. The trigger runs
  inside the DB transaction that writes the artifact row (whether via OpsCenter's
  Ash stack or, in future, direct Postgres writes from build_agent). Once the
  transaction commits, Postgres delivers the NOTIFY and this listener wakes the
  reconciler within milliseconds — rather than waiting up to 30s for the
  periodic tick.

  When OpsCenter is completely down, the trigger still runs and the intent is
  promoted in Postgres. The reconciler's first tick after recovery picks up the
  already-promoted desired_version. The listener only improves latency when
  OpsCenter is running.

  The Ash `after_action` change `PromoteIntentOnReadyArtifact` is kept as
  defense-in-depth (it handles PubSub broadcast for the normal path where
  OpsCenter is up). With the trigger now running first, the after_action's
  `maybe_promote/1` finds the intent already at the new version and returns
  `:already_promoted` without a duplicate DB write. Both paths are idempotent.

  Connection: uses a dedicated Postgrex.Notifications process (separate from the
  main Ecto pool). Configure `DATABASE_DIRECT_URL` if your DATABASE_URL points
  to PgBouncer in transaction mode — LISTEN/NOTIFY requires a persistent session
  connection.
  """

  use GenServer

  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @channel "intent_changed"
  @reconnect_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    send(self(), :connect)
    {:ok, %{pid: nil, ref: nil}}
  end

  @impl true
  def handle_info(:connect, state) do
    case Postgrex.Notifications.start_link(db_opts()) do
      {:ok, pid} ->
        Process.monitor(pid)
        ref = Postgrex.Notifications.listen!(pid, @channel)
        Logger.info("[IntentNotificationListener] connected, listening on '#{@channel}'")
        {:noreply, %{state | pid: pid, ref: ref}}

      {:error, reason} ->
        Logger.warning(
          "[IntentNotificationListener] connect failed: #{inspect(reason)}, " <>
            "retrying in #{@reconnect_ms}ms"
        )

        Process.send_after(self(), :connect, @reconnect_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:notification, _pid, _ref, @channel, project_id}, state) do
    Logger.debug("[IntentNotificationListener] intent_changed project_id=#{project_id}")

    Broadcaster.broadcast(:intents, %{
      event: :intent_changed,
      project_id: project_id
    })

    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, reason}, %{pid: pid} = state) do
    Logger.warning("[IntentNotificationListener] Postgrex.Notifications died: #{inspect(reason)}, reconnecting")

    Process.send_after(self(), :connect, @reconnect_ms)
    {:noreply, %{state | pid: nil, ref: nil}}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # Derive Postgrex connection opts from app config. Prefers DATABASE_DIRECT_URL
  # (bypasses PgBouncer if transaction mode); falls back to DATABASE_URL.
  # Converts the `ecto://` scheme to `postgres://` which Postgrex understands.
  #
  # NOTE: Postgrex 0.22.2 appears to have a bug parsing `url:` for URLs with
  # %-encoded path separators in the password (common with auto-generated
  # secrets). We parse the URL manually with URI and pass discrete opts.
  defp db_opts do
    raw_url =
      Application.get_env(:ops_center, :database_notifications_url) ||
        Application.get_env(:ops_center, OpsCenter.Repo)[:url]

    postgres_url = String.replace(raw_url || "", ~r/\Aecto:\/\//, "postgres://")

    url_to_opts(postgres_url)
  end

  defp url_to_opts(""), do: []

  defp url_to_opts(url) do
    %URI{host: host, port: port, path: path, userinfo: userinfo} = URI.parse(url)

    {username, password} =
      case userinfo do
        nil ->
          {nil, nil}

        info ->
          case String.split(info, ":", parts: 2) do
            [u, p] -> {URI.decode(u), URI.decode(p)}
            [u] -> {URI.decode(u), nil}
          end
      end

    database =
      case path do
        nil -> nil
        "/" <> db -> db
        db -> db
      end

    opts = [hostname: host || "localhost", database: database, auto_reconnect: true]
    opts = if port, do: [{:port, port} | opts], else: opts
    opts = if username, do: [{:username, username} | opts], else: opts
    opts = if password, do: [{:password, password} | opts], else: opts
    opts
  end
end
