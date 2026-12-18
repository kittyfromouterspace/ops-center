defmodule OpsCenter.Traffic.Classifier do
  @moduledoc """
  B-3239: sort parsed HAProxy lines (`OpsCenter.Traffic.LogLine`) into the
  classes the traffic pages count, and reduce raw paths to routes.

  Classes, checked in this order:

    * `:excluded` — traffic we generate or that is not a request to the app:
      anything not on the public `ft_https` frontend (internal frontends such
      as `ft_meilisearch`),
      the external probe's `?__originprobe=` hits, health checks, the internal
      API (heartbeats/telemetry — already logged only on failure, B-1740),
      ACME challenges, requests HAProxy answered at the frontend without a
      tenant backend (`<BADREQ>`, frontend-level rejects). Counted
      in its own class so it stays visible, never in human totals.
    * `:live` — Phoenix LiveView transport (`/live/websocket`, `/live/longpoll`).
      A long-poll request is held open ~10 s, so it would wreck latency, and a
      websocket is one request for a whole visit. Counted, but kept out of
      latency and route rankings.
    * `:bot` — a User-Agent naming a crawler, a script or a monitor, or a
      captured line with NO User-Agent at all (browsers always send one).
    * `:human` — everything else.

  Lines from before the capture rollout (no User-Agent available) cannot be
  told apart from bots, so they count as `:human`; the pages say that bot
  share is only measured from the rollout on.

  Pure; no I/O.
  """

  @type class :: :excluded | :live | :bot | :human

  @health_paths ~w(/health /healthz /health/ /api/health /ping /up)
  @internal_prefixes ["/api/internal/", "/.well-known/acme-challenge/"]
  @live_prefixes ["/live/websocket", "/live/longpoll", "/socket/websocket"]

  # Deliberately broad: a false "bot" only removes a line from human totals.
  @bot_ua ~r/bot|crawl|spider|slurp|scrap|fetch|curl|wget|python|httpx|aiohttp|go-http|java\/|okhttp|libwww|perl|ruby|php|node-fetch|axios|undici|headless|phantom|selenium|puppeteer|playwright|lighthouse|pingdom|uptime|monitor|statuscake|check_http|zgrab|masscan|nmap|nikto|sqlmap|censys|shodan|expanse|feed|rss|preview|facebookexternalhit|whatsapp|telegram|discord|slack|embedly|bingpreview|ahrefs|semrush|mj12|dotbot|petalbot|yandex|baidu|bytespider|gptbot|claude|anthropic|perplexity|ccbot|amazonbot|applebot|duckduck/i

  @doc "The class of one parsed line."
  @spec class(map()) :: class()
  def class(line) do
    cond do
      excluded?(line) -> :excluded
      live?(line.path) -> :live
      bot?(line) -> :bot
      true -> :human
    end
  end

  # NOT excluded: `be_<slug>/<NOSRV>`. That is how HAProxy logs a 503 for a
  # backend with no healthy server — the outage a user actually saw, so it must
  # count. Only a FRONTEND-level answer (the backend field is the frontend's
  # own name; `ft_https~` logs it as `ft_https`) never reached a tenant.
  # Only `ft_https` is the public edge. Every other HAProxy frontend is fleet
  # plumbing — `ft_meilisearch` carries example_app's own Meili queries — and
  # must never read as a project's user traffic (2026-11-29: it surfaced as a
  # pseudo-project "meilisearch" with a tile linking to a mission that does not
  # exist). Counted as excluded, so it stays visible but never human.
  @edge_frontend "ft_https"

  defp excluded?(line) do
    String.trim_trailing(line.frontend, "~") != @edge_frontend or
      line.backend == "be_certbot" or
      line.backend == String.trim_trailing(line.frontend, "~") or
      line.method in [nil, "<BADREQ>"] or
      probe?(line.query) or
      line.path in @health_paths or
      Enum.any?(@internal_prefixes, &String.starts_with?(line.path || "", &1))
  end

  defp probe?(nil), do: false
  defp probe?(query), do: String.contains?(query, "__originprobe=")

  defp live?(nil), do: false
  defp live?(path), do: Enum.any?(@live_prefixes, &String.starts_with?(path, &1))

  defp bot?(%{captured?: false}), do: false
  defp bot?(%{user_agent: nil}), do: true
  defp bot?(%{user_agent: ua}), do: Regex.match?(@bot_ua, ua)

  @doc """
  The project a line belongs to: the slug in `be_<slug>` (HAProxyConfigSync
  names every tenant backend that way), or `"unattributed"`.
  """
  @spec project_slug(map()) :: String.t()
  def project_slug(%{backend: "be_" <> slug}) when slug != "", do: slug
  def project_slug(_), do: "unattributed"

  @doc """
  A raw path reduced to a route, so `/users/123` and `/users/456` rank as one:

    * ids, UUIDs, long hex/hash and token-like segments → `:id`, `:uuid`,
      `:hash`, `:token`;
    * static trees (`/assets`, `/images`, …) → `/assets/*`;
    * at most 6 segments and 120 characters.
  """
  @spec route(String.t() | nil) :: String.t()
  def route(nil), do: "(none)"
  def route(""), do: "/"

  def route(path) do
    segments = path |> String.split("/", trim: true) |> Enum.take(6)

    case segments do
      [] ->
        "/"

      [first | _]
      when first in ~w(assets images img fonts css js static uploads media favicon.ico) ->
        if length(segments) == 1, do: "/" <> first, else: "/" <> first <> "/*"

      _ ->
        String.slice("/" <> Enum.map_join(segments, "/", &segment/1), 0, 120)
    end
  end

  @uuid ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
  @hex ~r/^[0-9a-f]{12,}$/i
  @token ~r/^[A-Za-z0-9_\-.=]{24,}$/

  defp segment(seg) do
    cond do
      Regex.match?(~r/^\d+$/, seg) -> ":id"
      Regex.match?(@uuid, seg) -> ":uuid"
      Regex.match?(@hex, seg) -> ":hash"
      Regex.match?(@token, seg) and Regex.match?(~r/\d/, seg) -> ":token"
      true -> seg
    end
  end

  @doc """
  The referring site (host, `www.` stripped), or `nil` when there is none or it
  is the project itself (`own_hosts`, e.g. its domains) — a self-referral is
  navigation, not a source.
  """
  @spec referrer_host(String.t() | nil, [String.t()]) :: String.t() | nil
  def referrer_host(nil, _own_hosts), do: nil

  def referrer_host(referer, own_hosts) do
    case URI.parse(referer) do
      %URI{host: host} when is_binary(host) and host != "" ->
        host = host |> String.downcase() |> String.replace_prefix("www.", "")
        if own_host?(host, own_hosts), do: nil, else: host

      _ ->
        nil
    end
  end

  defp own_host?(host, own_hosts) do
    Enum.any?(own_hosts, fn own ->
      own =
        own
        |> String.downcase()
        |> String.replace_prefix("www.", "")
        |> String.replace_prefix("*.", "")

      host == own or String.ends_with?(host, "." <> own)
    end)
  end
end
