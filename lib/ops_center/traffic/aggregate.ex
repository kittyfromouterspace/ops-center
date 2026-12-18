defmodule OpsCenter.Traffic.Aggregate do
  @moduledoc """
  B-3239: one time bucket of parsed HAProxy lines → the rows the rollup tables
  store, plus the hashed visitor ids for that bucket's hour. Pure.

  Every row is `%{project_slug, bucket, kind, key, requests, bytes, s2xx, s3xx,
  s4xx, s5xx, time_ms, p50_ms, p95_ms, uniques, partial}`. Per project:

    * `total`/`all` — every non-excluded request (status mix, bytes); latency,
      `time_ms` and `uniques` from `:human` requests only.
    * `class`/<human|bot|live|excluded> — the classifier's split.
    * `slot`/<s4|s5|…> — the HAProxy server slot that answered (per host).
    * `route`/<route> — the top 20 human routes, with `time_ms` (the sum of
      total request time: additive, so "where the time goes" is exact at every
      grain) and p50/p95.
    * `referrer`/<host> — top 10 referring sites (self-referrals dropped).
    * `country`/<ISO code> — top 20 Cloudflare countries.

  Plus one fleet-wide `_fleet`/`run` row whose key is `complete` or `partial`
  and whose `requests` is the number of lines parsed: the folds read it to know
  whether a bucket was ever collected, and how completely.

  Raw client IPs and User-Agents never leave this module: visitors are
  `hash(daily_salt, client_ip, user_agent)` truncated to 16 bytes. The salt is
  derived per day from the endpoint secret, so a visitor cannot be followed
  from one day to the next, and nothing that can reverse it is stored.
  """

  alias OpsCenter.Traffic.Classifier

  @top_routes 20
  @top_referrers 10
  @top_countries 20
  @fleet "_fleet"

  @doc "The pseudo-project slug of the per-bucket run row."
  def fleet_slug, do: @fleet

  @type row :: map()
  @type visitor :: %{project_slug: String.t(), hour: DateTime.t(), client_hash: binary()}

  @doc """
  Aggregate `lines` (parsed `LogLine` maps) for the bucket starting at `bucket`.

  Options:
    * `:partial` — the collection was incomplete (a host failed or truncated).
    * `:own_hosts` — `%{slug => [domain]}`, for dropping self-referrals.
    * `:salt` — the day's visitor salt (binary); `nil` skips visitor ids.
  """
  @spec build([map()], DateTime.t(), keyword()) :: {[row()], [visitor()]}
  def build(lines, %DateTime{} = bucket, opts \\ []) do
    partial = Keyword.get(opts, :partial, false)
    own_hosts = Keyword.get(opts, :own_hosts, %{})
    salt = Keyword.get(opts, :salt)
    hour = %{bucket | minute: 0, second: 0, microsecond: {0, 0}}

    classified = Enum.map(lines, &Map.put(&1, :class, Classifier.class(&1)))

    {rows, visitors} =
      classified
      |> Enum.group_by(&Classifier.project_slug/1)
      |> Enum.reduce({[], []}, fn {slug, project_lines}, {rows, visitors} ->
        base = %{project_slug: slug, bucket: bucket, partial: partial}
        own = Map.get(own_hosts, slug, [])

        {project_rows(project_lines, base, own) ++ rows, project_visitors(project_lines, slug, hour, salt) ++ visitors}
      end)

    run = %{
      zero(
        %{project_slug: @fleet, bucket: bucket, partial: partial},
        "run",
        if(partial, do: "partial", else: "complete")
      )
      | requests: length(lines)
    }

    {[run | rows], Enum.uniq(visitors)}
  end

  defp project_rows(lines, base, own_hosts) do
    by_class = Enum.group_by(lines, & &1.class)
    human = Map.get(by_class, :human, [])
    counted = Enum.reject(lines, &(&1.class == :excluded))

    total =
      base
      |> stats("total", "all", counted)
      |> Map.merge(latency(human))
      |> Map.put(
        :uniques,
        human |> Enum.map(& &1.client_ip) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length()
      )

    classes =
      for class <- [:human, :bot, :live, :excluded] do
        stats(base, "class", Atom.to_string(class), Map.get(by_class, class, []))
      end

    slots =
      counted
      |> Enum.group_by(& &1.slot)
      |> Enum.map(fn {slot, ls} ->
        base
        |> stats("slot", slot, ls)
        |> Map.merge(latency(Enum.filter(ls, &(&1.class == :human))))
      end)

    routes =
      human
      |> Enum.group_by(&Classifier.route(&1.path))
      |> top(@top_routes)
      |> Enum.map(fn {route, ls} ->
        base |> stats("route", route, ls) |> Map.merge(latency(ls))
      end)

    referrers =
      human
      |> Enum.group_by(&Classifier.referrer_host(&1.referer, own_hosts))
      |> Map.delete(nil)
      |> top(@top_referrers)
      |> Enum.map(fn {host, ls} -> stats(base, "referrer", host, ls) end)

    countries =
      human
      |> Enum.group_by(& &1.country)
      |> Map.delete(nil)
      |> top(@top_countries)
      |> Enum.map(fn {cc, ls} -> stats(base, "country", cc, ls) end)

    [total | classes] ++ slots ++ routes ++ referrers ++ countries
  end

  defp project_visitors(_lines, _slug, _hour, nil), do: []

  defp project_visitors(lines, slug, hour, salt) do
    for %{class: :human, client_ip: ip} = l <- lines, is_binary(ip) do
      %{project_slug: slug, hour: hour, client_hash: visitor_hash(salt, ip, l.user_agent)}
    end
  end

  @doc "The visitor id for one client on the salt's day (16 bytes)."
  @spec visitor_hash(binary(), String.t(), String.t() | nil) :: binary()
  def visitor_hash(salt, ip, ua) do
    :sha256 |> :crypto.hash([salt, ip, "|", ua || ""]) |> binary_part(0, 16)
  end

  @doc """
  The visitor salt for `date`: an HMAC of the date under `secret`. Same day →
  same salt (so one visitor is one id within the day); nothing stored.
  """
  @spec daily_salt(binary(), Date.t()) :: binary()
  def daily_salt(secret, %Date{} = date) do
    :crypto.mac(:hmac, :sha256, secret, "ops_center:traffic-visitor:" <> Date.to_iso8601(date))
  end

  defp top(groups, n) do
    groups
    |> Enum.sort_by(fn {key, ls} -> {-length(ls), key} end)
    |> Enum.take(n)
  end

  defp zero(base, kind, key) do
    Map.merge(base, %{
      kind: kind,
      key: key,
      requests: 0,
      bytes: 0,
      s2xx: 0,
      s3xx: 0,
      s4xx: 0,
      s5xx: 0,
      time_ms: 0,
      p50_ms: nil,
      p95_ms: nil,
      uniques: nil
    })
  end

  defp stats(base, kind, key, lines) do
    counts = Enum.frequencies_by(lines, &status_class(&1.status))

    %{
      zero(base, kind, key)
      | requests: length(lines),
        bytes: Enum.sum_by(lines, & &1.bytes),
        s2xx: Map.get(counts, :s2xx, 0),
        s3xx: Map.get(counts, :s3xx, 0),
        s4xx: Map.get(counts, :s4xx, 0),
        s5xx: Map.get(counts, :s5xx, 0)
    }
  end

  defp latency([]), do: %{time_ms: 0, p50_ms: nil, p95_ms: nil}

  defp latency(lines) do
    times = lines |> Enum.map(&max(&1.ta_ms, 0)) |> Enum.sort()
    %{time_ms: Enum.sum(times), p50_ms: percentile(times, 0.50), p95_ms: percentile(times, 0.95)}
  end

  @doc "Nearest-rank percentile of an ascending list (`nil` for an empty one)."
  @spec percentile([number()], float()) :: number() | nil
  def percentile([], _p), do: nil

  def percentile(sorted, p) do
    n = length(sorted)
    Enum.at(sorted, max(ceil(p * n) - 1, 0))
  end

  defp status_class(s) when s in 200..299, do: :s2xx
  defp status_class(s) when s in 300..399, do: :s3xx
  defp status_class(s) when s in 400..499, do: :s4xx
  defp status_class(s) when s >= 500, do: :s5xx
  defp status_class(_), do: :other
end
