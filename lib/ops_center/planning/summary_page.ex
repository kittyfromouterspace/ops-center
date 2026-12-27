defmodule OpsCenter.Planning.SummaryPage do
  @moduledoc """
  Compact, self-describing pages of backlog rows for the MCP listing tools
  (B-801).

  ## The two problems this solves

  **Payload.** `AshAi.Serializer` emits every public attribute and offers no
  field selection (`load:` can only ADD). `body` and `code_reality` are public
  attributes, so every listing row carried a ticket's full prose. Measured on
  prod 2026-07-29: 370 active tickets holding 1,259 kB of prose, mean 3,485
  bytes each, max 34,892 — so one default `list_backlog` returned **125 kB**,
  around 31k tokens, to answer "what is on the queue".

  **Silent truncation.** `AshAi.Tool.Execution.run_read/6` applies a default
  limit of 25 when an action declares no pagination, and the response is a bare
  JSON array — no total, no flag. So that 125 kB was also **6.7% of the queue**,
  presented as if it were all of it. Agents reason from a truncated list as
  though it were complete, and the leverage sort makes the omission systematic
  rather than random: high ticket numbers sort last, which is exactly why
  callers deriving "the next B-NNN" from a listing got it wrong (B-802).

  A truncated list that announces itself is a paging problem. A truncated list
  that looks complete is a correctness problem.

  ## The envelope

  Every page returns `rows`, `returned`, `total`, `truncated` and `next_offset`,
  so a caller can always tell 25-of-25 from 25-of-370 and knows how to ask for
  the rest. Rows carry `body_bytes` rather than `body`: enough to decide whether
  a ticket is worth a `get_backlog_item`, without paying for it up front.
  """

  # Compact rows are ~300 bytes, so 50 is a useful screenful at a fraction of
  # the old cost. The cap exists so "give me everything" cannot quietly become
  # the 1.26 MB call this module was written to prevent.
  @default_limit 50
  @max_limit 200

  @doc "Default page size."
  def default_limit, do: @default_limit

  @doc "Largest page a caller may ask for."
  def max_limit, do: @max_limit

  @doc """
  Run `action` on `resource` and return one compact, self-describing page.

  `action_args` are the read action's own arguments (facets); `page_args` carry
  `:limit` / `:offset`.
  """
  def page(resource, action, action_args, page_args, actor) do
    limit = clamp_limit(page_args[:limit])
    offset = max(page_args[:offset] || 0, 0)

    query = Ash.Query.for_read(resource, action, action_args, actor: actor)

    with {:ok, total} <- Ash.count(query, actor: actor),
         {:ok, rows} <-
           query
           |> Ash.Query.limit(limit)
           |> Ash.Query.offset(offset)
           |> Ash.read(actor: actor) do
      {:ok, envelope(rows, total, limit, offset)}
    end
  end

  defp envelope(rows, total, limit, offset) do
    returned = length(rows)
    seen = offset + returned

    %{
      "rows" => Enum.map(rows, &summarise/1),
      "returned" => returned,
      "total" => total,
      "truncated" => seen < total,
      # Nil rather than an out-of-range number when there is nothing further —
      # "there is no next page" should not look like a page you can ask for.
      "next_offset" => if(seen < total, do: seen),
      "limit" => limit,
      "offset" => offset
    }
  end

  @doc """
  One ticket as a compact row: everything needed to TRIAGE, nothing needed to
  READ. The prose lives in `get_backlog_item`, which is the tool for it.
  """
  def summarise(item) do
    %{
      "number" => item.number,
      "title" => item.title,
      "status" => to_string(item.status),
      "impact" => item.impact,
      "complexity" => item.complexity,
      "family" => item.family,
      "repo" => item.repo,
      "superseded_by" => item.superseded_by,
      "dependencies" => item.dependencies,
      "claimants" => loaded(item.claimants, []),
      "live_claim_count" => loaded(item.live_claim_count, 0),
      "implemented_local_claimants" => loaded(item.implemented_local_claimants, []),
      "comment_count" => loaded(item.comment_count, 0),
      # B-999: `list_soaking` promises both of these in its tool description and
      # emitted neither, so 28 of 31 soaks could not be triaged from the listing —
      # an open-ended soak (which by design NEVER surfaces in list_graduation_ready)
      # was indistinguishable from a dated one still running. Carried on every row
      # rather than per-action: they are two small scalars, nil for non-soaking
      # tickets, and a description naming a field the payload omits is the B-799
      # shape the §3.9 tool contract exists to prevent.
      # B-5424: who asked, who is asked to do it, and where that stands. The
      # people are labels resolved at read time; only ids are stored.
      "requester" => label(item.requester_email),
      "assignee" => label(item.assignee_email),
      "assignee_agent" => item.assignee_agent,
      "assignment_state" => item.assignment_state && to_string(item.assignment_state),
      "needs_triage" => item.needs_triage,
      "soak_until" => iso(item.soak_until),
      "soak_rule" => item.soak_rule,
      # How much prose a get_backlog_item would cost, so the caller can decide.
      "body_bytes" => byte_size(item.body || "") + byte_size(item.code_reality || ""),
      "code_reality_checked_at" => iso(item.code_reality_checked_at),
      "updated_at" => iso(item.updated_at)
    }
  end

  defp loaded(%Ash.NotLoaded{}, fallback), do: fallback
  defp loaded(nil, fallback), do: fallback
  defp loaded(value, _fallback), do: value

  defp label(%Ash.NotLoaded{}), do: nil
  defp label(nil), do: nil
  defp label(email), do: to_string(email)

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)

  defp clamp_limit(nil), do: @default_limit
  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)
  defp clamp_limit(_), do: @default_limit
end
