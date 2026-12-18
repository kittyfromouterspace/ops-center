defmodule OpsCenter.Insight.LogTemplatesTest do
  @moduledoc """
  B-2483: the Drain-style miner — masking, clustering, and the store side.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Insight.LogTemplates
  alias OpsCenter.Insight.Signal

  require Ash.Query

  setup do
    :persistent_term.put({__MODULE__, :entries}, [])
    Application.put_env(:ops_center, :victoria_logs_client, __MODULE__.StubClient)

    on_exit(fn ->
      Application.delete_env(:ops_center, :victoria_logs_client)
      :persistent_term.erase({__MODULE__, :entries})
    end)

    :ok
  end

  defp feed(service, msgs, at \\ "t") do
    n = {__MODULE__, :entries} |> :persistent_term.get([]) |> length()

    :persistent_term.put(
      {__MODULE__, :entries},
      :persistent_term.get({__MODULE__, :entries}, []) ++
        Enum.with_index(List.wrap(msgs), fn msg, i ->
          # Distinct timestamps: the pipeline dedups on {time, service, msg},
          # so identical lines must arrive at different times to be counted.
          %{"_time" => "#{at}-#{n + i}", "service" => service, "_msg" => msg}
        end)
    )
  end

  describe "mask/1" do
    test "numbers, UUIDs, IPs, hex, quoted strings and paths become slots" do
      line =
        "replica ops_center@172.20.4.88: failed after 3 retries (attempt 42), id=a1b2c3d4-e5f6-7890-abcd-ef0123456789, sha=deadbeefcafe123, cmd=/opt/app/bin/ops_center eval, msg=\"connection refused\""

      masked = LogTemplates.mask(line)

      refute masked =~ "192.168"
      refute masked =~ "a1b2c3d4"
      refute masked =~ "deadbeef"
      refute masked =~ "/opt/app"
      refute masked =~ "connection refused"

      assert masked =~ "IP"
      assert masked =~ "U"
      assert masked =~ "HEX"
      assert masked =~ "PATH"
      assert masked =~ "\"S\""
      assert masked =~ "N"
    end

    test "the same shape always masks to the same template" do
      a = LogTemplates.mask("restarted vm after 3 attempts in 1200ms")
      b = LogTemplates.mask("restarted vm after 7 attempts in 3400ms")
      assert a == b
      # Hyphenated names are real tokens — a different name is a different shape.
      assert LogTemplates.mask("restarted vm blog-704 after 3 attempts") !=
               LogTemplates.mask("restarted vm example-app-991 after 3 attempts")
    end
  end

  describe "cluster/2" do
    test "same shape clusters; a different shape does not" do
      lines = [
        "restarted vm blog-704 after 3 attempts",
        "restarted vm example-app-991 after 7 attempts",
        "restarted vm app-12 after 1 attempts",
        "leader election lost on server5"
      ]

      assert [{template, _toks, 3}, {other, _, 1}] = LogTemplates.cluster(lines)
      assert template =~ "restarted vm"
      assert other =~ "leader election"
    end

    test "the threshold separates related-but-different shapes" do
      lines = [
        "GET /api/v1/users 200 in 12ms",
        "GET /api/v1/users 200 in 15ms",
        "POST /api/v1/things 500 in 40ms"
      ]

      # GET vs POST differ by one token (4/6 = 0.67): above 0.4 they are one
      # shape, above 0.8 they are two.
      assert length(LogTemplates.cluster(lines, similarity: 0.4)) == 1
      assert length(LogTemplates.cluster(lines, similarity: 0.8)) == 2
    end
  end

  # --- the store side ---------------------------------------------------------

  test "scan upserts a service's clusters and emits a `new` signal once, not again in cooldown" do
    feed("blog", List.duplicate("queue drain stalled for vm (attempt N line)", 3))

    assert {1, 1} = LogTemplates.scan(DateTime.utc_now(), window_min: 15)

    assert {:ok, [%{facts: %{"event" => "new", "template" => template}}]} =
             Signal
             |> Ash.Query.filter(kind == :log_template)
             |> Ash.read(authorize?: false)

    assert template =~ "queue drain stalled for vm"

    # Second scan, same shape: the count grows, no new signal (cooldown).
    feed("blog", "queue drain stalled for vm (attempt N line)")
    assert {1, 0} = LogTemplates.scan(DateTime.utc_now(), window_min: 15)
  end

  test "a one-off new line does not signal" do
    feed("blog", "totally novel single debug line")
    assert {1, 0} = LogTemplates.scan(DateTime.utc_now(), window_min: 15)

    # It IS stored (templates remember), just not signalled.
    assert {:ok, []} =
             Signal |> Ash.Query.filter(kind == :log_template) |> Ash.read(authorize?: false)
  end

  test "a rare template bursting signals `rare_burst`" do
    # Seed a rare template directly: seen twice ever, a month old.
    template = "the rare shape N"

    OpsCenter.Repo.query!(
      """
      INSERT INTO log_templates (service, hash, template, tokens, count, first_seen_at, last_seen_at)
      VALUES ($1, $2, $3, $4, 2, $5, $5)
      """,
      [
        "blog",
        template_hash(template),
        template,
        LogTemplates.tokens(template),
        DateTime.shift(DateTime.utc_now(), day: -30)
      ]
    )

    feed("blog", List.duplicate("the rare shape burst line", 5))
    assert {1, 1} = LogTemplates.scan(DateTime.utc_now(), window_min: 15)

    assert {:ok, [sig]} =
             Signal
             |> Ash.Query.filter(kind == :log_template)
             |> Ash.read(authorize?: false)

    assert sig.facts["event"] == "rare_burst"
    assert sig.facts["window_count"] == 5
  end

  test "the LRU keeps at most the cap per service" do
    # Seed 205 distinct shapes directly; the store must be trimmed to 200.
    for i <- 1..205 do
      template = "distinct error class c#{i} from source s#{i} with code x#{i * 7}"

      OpsCenter.Repo.query!(
        """
        INSERT INTO log_templates (service, hash, template, tokens, count, first_seen_at, last_seen_at)
        VALUES ('blog', $1, $2, $3, 10, now() - interval '1 day', now() - interval '1 day')
        """,
        [template_hash(template), template, LogTemplates.tokens(template)]
      )
    end

    # A scan of the service (whatever it sees) runs the eviction.
    feed("blog", "a wholly different line shape for eviction")
    LogTemplates.scan(DateTime.utc_now(), window_min: 15)

    assert %{rows: [[count]]} =
             OpsCenter.Repo.query!("SELECT count(*) FROM log_templates WHERE service = 'blog'")

    assert count <= 200
  end

  defp template_hash(t), do: :blake2b |> :crypto.hash(t) |> Base.encode16(case: :lower) |> binary_part(0, 32)
end

defmodule OpsCenter.Insight.LogTemplatesTest.StubClient do
  # Same 3-tuple shape the real Client.query_cluster/2 returns.
  @moduledoc false
  def query_cluster(_q, _opts) do
    {:ok, :persistent_term.get({OpsCenter.Insight.LogTemplatesTest, :entries}, []), []}
  end
end
