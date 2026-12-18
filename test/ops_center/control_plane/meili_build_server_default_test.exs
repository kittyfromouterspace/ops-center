defmodule OpsCenter.ControlPlane.MeiliBuildServerDefaultTest do
  @moduledoc """
  The build host is deployment config only.

  `MeiliReplication.build_server/0` answers "which host is the sole sharded
  indexer". Its value comes only from deployment config
  (`:meili_replication` `:build_server` or `MEILI_BUILD_SERVER`); there is no
  hardcoded fallback. `MeilisearchTaskBacklog` derives its evaluation scope
  from this function.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.MeiliReplication

  @doc false
  defp code_fallback do
    # Read the fallback WITHOUT config in the way, which is the only state in
    # which it is ever used.
    prev = Application.get_env(:ops_center, :meili_replication, [])

    try do
      Application.put_env(:ops_center, :meili_replication, Keyword.delete(prev, :build_server))
      MeiliReplication.build_server()
    after
      Application.put_env(:ops_center, :meili_replication, prev)
    end
  end

  test "with no build server configured there is no literal fallback" do
    # A fallback host name nobody exercises goes stale and points alerts at the
    # wrong host, so an unconfigured install answers nil.
    assert code_fallback() == nil
  end

  test "the build server is never also a serving target" do
    # A host cannot both build the index and adopt it by clone. If it were both,
    # MeilisearchTaskBacklog.indexing_servers/0 correctly returns [] (ambiguous ->
    # silent), so this would silently disable the backlog alert entirely.
    serving =
      Enum.map(MeiliReplication.serving_targets(), fn t -> t[:server] || t["server"] end)

    refute MeiliReplication.build_server() in serving
  end
end
