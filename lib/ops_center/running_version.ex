defmodule OpsCenter.RunningVersion do
  @moduledoc """
  B-5229: the release this Ops Center VM runs, for the sidebar.

  `Application.spec(:ops_center, :vsn)` is `0.1.<commit epoch>` (mix.exs), not
  the release tag, and `/api/v1/release` is the release channel's last
  finished rollout, which need not be what this VM runs. So this reads the
  artifact the VM was started from:

  * its short hash (12 hex): `ARTIFACT_HASH`, otherwise `RELEASE_NODE`
    `<slug>_<hash12>@ip` (the same derivation as `OpsCenter.VictoriaLogs.Logger`);
  * the `BuildArtifact` whose `artifact_hash` starts with it, which gives
    `release_tag` (recorded when a signed tag was verified) and `source_ref`.

  `current/0` caches the answer in `:persistent_term` for five minutes, so the
  layout costs no query per render. A failed lookup never raises.
  """

  alias OpsCenter.Domain.BuildArtifact

  require Ash.Query
  require Logger

  @cache_key {__MODULE__, :current}
  @ttl_ms to_timeout(minute: 5)

  @type t :: %{tag: String.t() | nil, commit: String.t() | nil, artifact: String.t() | nil}

  @doc "The running release, cached for five minutes."
  @spec current() :: t()
  def current do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@cache_key, nil) do
      {at, value} when now - at < @ttl_ms ->
        value

      _ ->
        value = compute(System.get_env())
        :persistent_term.put(@cache_key, {now, value})
        value
    end
  end

  @doc "The running release from an environment map, uncached."
  @spec compute(map()) :: t()
  def compute(env), do: env |> short_hash() |> resolve()

  @doc false
  # Tests: set or forget the cached answer (the cache is global, so tests
  # set it instead of changing the process environment).
  def put_cache(value), do: :persistent_term.put(@cache_key, {System.monotonic_time(:millisecond), value})

  def reset_cache, do: :persistent_term.erase(@cache_key)

  @doc "The running artifact's 12-hex short hash from the environment, or nil."
  @spec short_hash(map()) :: String.t() | nil
  def short_hash(env) do
    from_env =
      case env["ARTIFACT_HASH"] do
        h when is_binary(h) -> hex12(h)
        _ -> nil
      end

    from_env || from_release_node(env["RELEASE_NODE"])
  end

  defp from_release_node(node) when is_binary(node) do
    case Regex.run(~r/_([0-9a-f]{12})@/, node) do
      [_, hash] -> hash
      _ -> nil
    end
  end

  defp from_release_node(_), do: nil

  defp hex12(h) do
    short = h |> String.trim() |> String.downcase() |> String.slice(0, 12)
    if short =~ ~r/\A[0-9a-f]{12}\z/, do: short
  end

  @doc """
  Tag and commit for a short artifact hash. A mirrored copy of an artifact
  carries the same hash under another project; the row with a tag wins.
  """
  @spec resolve(String.t() | nil) :: t()
  def resolve(nil), do: %{tag: nil, commit: nil, artifact: nil}

  def resolve(short) when is_binary(short) do
    # `short` is 12 hex (short_hash/1), so it carries no LIKE wildcards.
    pattern = short <> "%"

    BuildArtifact
    |> Ash.Query.filter(fragment("? LIKE ?", artifact_hash, ^pattern))
    |> Ash.Query.select([:release_tag, :source_ref])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        row = Enum.find(rows, &is_binary(&1.release_tag)) || List.first(rows)
        %{tag: row && row.release_tag, commit: row && row.source_ref, artifact: short}

      {:error, error} ->
        Logger.warning("RunningVersion: artifact lookup failed: #{Exception.message(error)}")
        %{tag: nil, commit: nil, artifact: short}
    end
  end

  @doc "The sidebar text: `v1.1.33 · 9c46699f`, else the commit, else the artifact, else `dev`."
  @spec label(t()) :: String.t()
  def label(%{tag: tag, commit: commit}) when is_binary(tag) and is_binary(commit),
    do: "#{tag} · #{String.slice(commit, 0, 8)}"

  def label(%{tag: tag}) when is_binary(tag), do: tag
  def label(%{commit: commit}) when is_binary(commit), do: String.slice(commit, 0, 8)
  def label(%{artifact: artifact}) when is_binary(artifact), do: "artifact #{artifact}"
  def label(_), do: "dev"
end
