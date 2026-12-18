defmodule OpsCenter.Incidents do
  @moduledoc """
  Series identity and deterministic recurrence collapse (2026-12-10).

  An incident row is one *episode*; a post-mortem is a *story*. `series_key`
  (`"<rule_module>|<scope_key>"`) groups episodes into a story, and a series
  stops producing review items once an **anchor** exists — a row that was
  published, or dismissed by a human with a reason.

  A later episode in an anchored series is recorded as a **recurrence**: the
  row is inserted already `:discarded`, with `discarded_reason: "recurred"` and
  `superseded_by_id` pointing at the anchor, so the episode stays as evidence
  but never enters the review queue. The anchor's `recurrence_count` increments
  and `last_recurred_at` moves; while the count is below
  `max_recurrence_lines/0` the collapse also inserts one timeline line into the
  anchor's markdown (a rule that recurs for months must not turn a two-page
  write-up into a 20 kB one).

  All of this is harness logic: no LLM, no review item, no judgement.
  """

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.Memory.IncidentMemoryWorker
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Repo

  require Ash.Query

  @duplicate_reason "duplicate_episode"
  @superseded_reason "superseded"
  @recurred_reason "recurred"

  # The number of recurrence lines the collapse will add to one anchor. The
  # count keeps climbing; only the rendered timeline stops growing.
  @max_recurrence_lines 20

  @doc "The number of recurrence lines rendered into an anchor's timeline."
  def max_recurrence_lines, do: @max_recurrence_lines

  @doc """
  Build the series grouping key. Nil when either half is missing — a row that
  cannot be grouped is reported as ungrouped, never guessed into a series.
  """
  def series_key(rule_module, scope_key) when is_binary(rule_module) and is_binary(scope_key),
    do: rule_module <> "|" <> scope_key

  def series_key(_rule_module, _scope_key), do: nil

  @doc """
  Reasons that make a discarded row a non-anchor.

  - `duplicate_episode` — phase 0's cleanup backfill; the row is history of a
    duplicate, not a decision about the series.
  - `superseded` — a sibling became the write-up.
  - `recurred` — a later episode absorbed by the anchor.

  A discarded row with any other reason (or none — legacy human discards) is a
  dismissed anchor.
  """
  def anchor_excluded_reasons, do: [@duplicate_reason, @superseded_reason, @recurred_reason]

  @doc """
  The canonical anchor for a series: the earliest published row if one exists,
  otherwise the earliest dismissed row. `:none` when the series is unwritten.
  """
  def anchor(series_key) when is_binary(series_key) do
    case published_anchor(series_key) do
      {:ok, %Incident{} = anchor} ->
        {:ok, anchor}

      _ ->
        case dismissed_anchor(series_key) do
          {:ok, %Incident{} = anchor} -> {:ok, anchor}
          _ -> :none
        end
    end
  end

  def anchor(_series_key), do: :none

  defp published_anchor(series_key) do
    Incident
    |> Ash.Query.filter(series_key == ^series_key and status == :published)
    |> Ash.Query.sort(published_at: :asc, opened_at: :asc, id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  defp dismissed_anchor(series_key) do
    excluded = anchor_excluded_reasons()

    Incident
    |> Ash.Query.filter(
      series_key == ^series_key and status == :discarded and
        (is_nil(discarded_reason) or discarded_reason not in ^excluded)
    )
    |> Ash.Query.sort(reviewed_at: :asc, opened_at: :asc, id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  @doc """
  Run `fun` inside a transaction holding the advisory lock for `series_key`.

  Every series-mutating path (review write, recurrence collapse, draft
  insert, unpublish/undismiss) takes this lock FIRST, before any row lock.
  That gives one global lock order per series, which removes the
  check-then-act windows between the review guards and the write, and makes
  the publish-A/publish-B sibling-update deadlock impossible. `hashtext`
  collisions only cause harmless false sharing between unrelated series.
  """
  def with_series_lock(series_key, fun) when is_function(fun, 0) do
    transact(fn ->
      lock_series(series_key)
      fun.()
    end)
  end

  # Must be called inside a transaction.
  defp lock_series(series_key) when is_binary(series_key) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [series_key])
    :ok
  end

  defp lock_series(_series_key), do: :ok

  @gate_b_required_clean 10

  @doc "How many consecutive clean shadow→human publishes Gate B still needs."
  def gate_b_required_clean, do: @gate_b_required_clean

  @doc """
  The Gate B quality streak: consecutive published write-ups (newest first)
  that an agent authored (`agent_reviewed_at` set, `reviewed_by_kind: :agent`)
  and a *different* human published (`publisher_user_id != reviewed_by_user_id`).
  The first direct agent publish, human-authored row, or edited shadow review
  (kind flips to `:human`) breaks the streak. Gate B opens at
  `gate_b_required_clean/0`.
  """
  def gate_b_status do
    rows =
      Incident
      |> Ash.Query.filter(status == :published)
      |> Ash.Query.sort(published_at: :desc, updated_at: :desc, inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(50)
      |> Ash.read!(authorize?: false)

    clean =
      Enum.take_while(rows, fn row ->
        row.reviewed_by_kind == :agent and not is_nil(row.agent_reviewed_at) and
          not is_nil(row.publisher_user_id) and
          row.publisher_user_id != row.reviewed_by_user_id
      end)

    count = length(clean)

    %{
      clean_count: count,
      required: @gate_b_required_clean,
      open?: count >= @gate_b_required_clean
    }
  end

  @doc "Whether Gate B (direct agent publish) is currently open."
  def gate_b_open?, do: gate_b_status().open?

  @doc """
  Record `episode_attrs` as a recurrence of `anchor`, or return the episode row
  that already covers it.

  The collapse and the episode insert are one transaction with the anchor row
  locked, so two concurrent resolves cannot both record the same episode: the
  second sees the first's row after acquiring the lock and returns it without
  incrementing the count again. The partial unique index does not help here —
  it constrains drafts, and a recurrence is inserted already discarded.

  Returns `{:recorded, episode, anchor}`, `{:existing, episode}`, or
  `{:error, reason}`
  (`{:anchor_moved, status}` when the anchor stopped being an anchor between
  the caller's read and the lock, `:contended` on a serialization failure).
  """
  def collapse_recurrence(%Incident{} = anchor, episode_attrs) when is_map(episode_attrs) do
    result =
      transact(fn ->
        lock_series(episode_attrs[:series_key] || anchor.series_key)

        %{rows: [[status, series_key, markdown, count]]} =
          Repo.query!(
            "SELECT status, series_key, draft_markdown, recurrence_count FROM incidents WHERE id = $1 FOR UPDATE",
            [Ecto.UUID.dump!(anchor.id)]
          )

        if series_key != anchor.series_key or status not in ["published", "discarded"] do
          Repo.rollback({:anchor_moved, status})
        end

        case episode_for(episode_attrs.alert_id, episode_attrs.opened_at) do
          {:ok, %Incident{} = existing} ->
            {:existing, existing}

          {:ok, nil} ->
            attrs =
              episode_attrs
              |> Map.put(:status, :discarded)
              |> Map.put(:discarded_reason, @recurred_reason)
              |> Map.put(:superseded_by_id, anchor.id)

            case Incident.create(attrs, authorize?: false) do
              {:error, error} ->
                Repo.rollback({:create_failed, error})

              {:ok, episode} ->
                # Number from the LOCKED count, not the caller's struct: two
                # concurrent collapses used to both render "(episode N)".
                line = recurrence_line(episode_attrs, (count || 0) + 1)

                markdown =
                  if is_integer(count) and count < @max_recurrence_lines do
                    append_timeline_line(markdown, line)
                  else
                    markdown
                  end

                Repo.query!(
                  """
                  UPDATE incidents
                  SET draft_markdown = $2,
                      recurrence_count = recurrence_count + 1,
                      last_recurred_at = $3,
                      updated_at = now()
                  WHERE id = $1
                  """,
                  [
                    Ecto.UUID.dump!(anchor.id),
                    markdown,
                    naive_utc(episode_attrs.resolved_at) || DateTime.to_naive(DateTime.utc_now())
                  ]
                )

                {:recorded, episode, ash_get!(anchor.id)}
            end

          {:error, error} ->
            Repo.rollback({:episode_lookup_failed, error})
        end
      end)

    case result do
      {:ok, {:recorded, _episode, %Incident{status: :published} = anchor} = recorded} ->
        IncidentMemoryWorker.enqueue(anchor.id)
        {:ok, recorded}

      {:ok, recorded} ->
        {:ok, recorded}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The row that already covers an episode (`(alert_id, opened_at)`), if any."
  def episode_for(alert_id, opened_at) do
    Incident
    |> Ash.Query.filter(alert_id == ^alert_id and opened_at == ^opened_at)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  # --- review lifecycle (phase 2) ------------------------------------------
  #
  # A review is the moment a series gets a story. Three deterministic outcomes
  # share one transaction: publish (Gate B), shadow-review (Gate A, the row
  # stays a draft), and dismiss (`no_incident`, the row becomes the anchor).
  # In all three, every OTHER live draft in the series is superseded — the
  # queue's "one story per series" must hold even if a reviewer only saw the
  # newest episode.

  @doc """
  Publish `primary` as the series write-up and supersede its siblings.

  `reviewer` is `%{id: user_id, kind: :human | :agent}` — the *author*. When a
  human publishes an agent's shadow review the author stays the agent and the
  human is named separately via `publisher_id:` in the reviewer map (the
  Gate B clean-streak signal); it defaults to the author's id. Returns
  `{:ok, updated, sibling_ids}` or `{:error, reason}` (`:not_draft`,
  `:possible_secret`, `:not_found`).
  """
  def publish(%Incident{} = primary, markdown, reviewer, follow_up_numbers \\ nil) when is_binary(markdown) do
    apply_review(primary, %{
      status: "published",
      published_at: DateTime.to_naive(DateTime.utc_now()),
      markdown: markdown,
      discarded_reason: nil,
      publisher_id: reviewer[:publisher_id] || reviewer[:id],
      follow_up_numbers: follow_up_numbers || primary.follow_up_numbers || [],
      reviewer: reviewer
    })
  end

  @doc """
  Record a shadow review: the markdown/author/follow-ups land on the draft,
  its status stays `:draft`, and siblings are superseded. A human publishes
  with one click (Gate A). Returns `{:ok, updated, sibling_ids}`.
  """
  def shadow_review(%Incident{} = primary, markdown, reviewer, follow_up_numbers \\ nil) when is_binary(markdown) do
    apply_review(primary, %{
      status: "draft",
      published_at: nil,
      markdown: markdown,
      discarded_reason: nil,
      publisher_id: nil,
      follow_up_numbers: follow_up_numbers || primary.follow_up_numbers || [],
      reviewer: reviewer
    })
  end

  @doc """
  Record a *pending* dismissal (Gate A `no_incident`): the row stays a draft
  carrying the dismissal reason in `discarded_reason`, siblings are
  superseded, and the series does NOT anchor yet. A human confirms by
  discarding the row (the LiveView preserves the pending reason) or discards
  the pending dismissal by asking for a fresh review. This is the shadow-mode
  counterpart of `dismiss/4` — nothing permanent happens without a human.
  """
  def pending_dismiss(%Incident{} = primary, reason, reviewer, follow_up_numbers \\ nil) do
    apply_review(primary, %{
      status: "draft",
      published_at: nil,
      markdown: nil,
      discarded_reason: reason,
      publisher_id: nil,
      follow_up_numbers: follow_up_numbers || primary.follow_up_numbers || [],
      reviewer: reviewer
    })
  end

  @doc """
  Dismiss the series: `primary` becomes the discarded anchor with `reason`
  (`nil` is a legitimate human dismissal — the phase 1 anchor predicate treats
  an empty reason on a discarded row as a decision, not as an internal dedupe),
  and siblings are superseded. The existing draft markdown is kept as evidence.
  """
  def dismiss(%Incident{} = primary, reason, reviewer, follow_up_numbers \\ nil) do
    apply_review(primary, %{
      status: "discarded",
      published_at: nil,
      markdown: nil,
      discarded_reason: reason,
      publisher_id: reviewer[:publisher_id] || reviewer[:id],
      follow_up_numbers: follow_up_numbers || primary.follow_up_numbers || [],
      reviewer: reviewer
    })
  end

  @doc """
  Reverse a dismissal: a non-internal discarded anchor returns to draft with
  its review fields cleared, so the series re-enters the queue for a fresh
  review. Internal collapse rows (`duplicate_episode`, `superseded`,
  `recurred`) refuse — they are history, not decisions. Siblings superseded
  by the dismissal are NOT resurrected (same rule as `unpublish/1`).
  """
  def undismiss(%Incident{} = primary) do
    result =
      transact(fn ->
        lock_series(primary.series_key)

        case lock(primary.id) do
          {:ok, "discarded", _series_key, _agent_reviewed_at} ->
            %{rows: [[reason]]} =
              Repo.query!(
                "SELECT discarded_reason FROM incidents WHERE id = $1",
                [Ecto.UUID.dump!(primary.id)]
              )

            if reason in anchor_excluded_reasons() do
              Repo.rollback({:internal_discard, reason})
            end

            Repo.query!(
              """
              UPDATE incidents
              SET status = 'draft',
                  discarded_reason = NULL,
                  reviewed_at = NULL,
                  reviewed_by_user_id = NULL,
                  reviewed_by_kind = NULL,
                  agent_reviewed_at = NULL,
                  publisher_user_id = NULL,
                  updated_at = now()
              WHERE id = $1
              """,
              [Ecto.UUID.dump!(primary.id)]
            )

            ash_get!(primary.id)

          {:ok, status, _series_key, _agent_reviewed_at} ->
            Repo.rollback({:not_discarded, status})

          :not_found ->
            Repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, updated} -> {:ok, updated}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Return an agent-published write-up to draft (Gate B's reversibility). The
  author fields stay: the row still records who wrote it, it just is not the
  anchor any more. Siblings are NOT resurrected — they were superseded and
  remain history.
  """
  def unpublish(%Incident{} = primary) do
    result =
      transact(fn ->
        lock_series(primary.series_key)

        case lock(primary.id) do
          {:ok, "published", _series_key, _agent_reviewed_at} ->
            Repo.query!(
              "UPDATE incidents SET status = 'draft', published_at = NULL, publisher_user_id = NULL, updated_at = now() WHERE id = $1",
              [Ecto.UUID.dump!(primary.id)]
            )

            ash_get!(primary.id)

          {:ok, status, _series_key, _agent_reviewed_at} ->
            Repo.rollback({:not_published, status})

          :not_found ->
            Repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, updated} ->
        IncidentMemoryWorker.enqueue(updated.id)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Supersede every live draft in `series_key` other than `primary_id`.

  Returns the ids that changed. Raw SQL because this is a uniform set write:
  no per-row changes, no callbacks, and it must see exactly the rows the
  partial unique index sees.
  """
  def supersede_siblings(series_key, primary_id) when is_binary(series_key) do
    %{rows: rows} =
      Repo.query!(
        """
        UPDATE incidents
        SET status = 'discarded',
            discarded_reason = $3,
            superseded_by_id = $1,
            updated_at = now()
        WHERE series_key = $2
          AND status = 'draft'
          AND id <> $1
        RETURNING id::text
        """,
        [Ecto.UUID.dump!(primary_id), series_key, @superseded_reason]
      )

    Enum.map(rows, fn [id] -> id end)
  end

  # Ungrouped rows are singletons: there are no siblings to supersede. (The
  # LiveView reaches this path for legacy nil-series drafts; the review tool
  # refuses them earlier on the series match.)
  def supersede_siblings(_series_key, _primary_id), do: []

  defp apply_review(%Incident{} = primary, attrs) do
    reviewer = attrs.reviewer

    if attrs.markdown && Memory.possible_secret?(attrs.markdown) do
      {:error, :possible_secret}
    else
      do_apply_review(primary, attrs, reviewer)
    end
  end

  defp do_apply_review(%Incident{} = primary, attrs, reviewer) do
    result =
      transact(fn ->
        lock_series(primary.series_key)

        case lock(primary.id) do
          {:ok, "draft", series_key, locked_agent_reviewed_at}
          when series_key == primary.series_key ->
            now = DateTime.to_naive(DateTime.utc_now())

            # Agent authorship timestamp: stamped when an agent writes the
            # review, preserved when a human publishes that same text.
            agent_reviewed_at =
              if reviewer[:kind] == :agent do
                locked_agent_reviewed_at || now
              else
                locked_agent_reviewed_at
              end

            publisher_id = Map.get(attrs, :publisher_id)

            Repo.query!(
              """
              UPDATE incidents
              SET status = $2,
                  published_at = $3,
                  reviewed_at = $4,
                  reviewed_by_user_id = $5,
                  reviewed_by_kind = $6,
                  draft_markdown = COALESCE($7, draft_markdown),
                  discarded_reason = $8,
                  follow_up_numbers = $9,
                  agent_reviewed_at = $10,
                  publisher_user_id = $11,
                  updated_at = now()
              WHERE id = $1
              """,
              [
                Ecto.UUID.dump!(primary.id),
                attrs.status,
                attrs.published_at,
                now,
                reviewer[:id] && Ecto.UUID.dump!(reviewer[:id]),
                to_string(reviewer[:kind]),
                attrs.markdown,
                attrs.discarded_reason,
                attrs.follow_up_numbers,
                agent_reviewed_at,
                publisher_id && Ecto.UUID.dump!(publisher_id)
              ]
            )

            siblings = supersede_siblings(primary.series_key, primary.id)
            {ash_get!(primary.id), siblings}

          {:ok, "draft", _series_key, _agent_reviewed_at} ->
            Repo.rollback({:series_mismatch, primary.series_key})

          {:ok, status, _series_key, _agent_reviewed_at} ->
            Repo.rollback({:not_draft, status})

          :not_found ->
            Repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, {updated, siblings}} ->
        if updated.status == :published, do: IncidentMemoryWorker.enqueue(updated.id)
        {:ok, updated, siblings}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Run `fun` in a transaction, converting deadlock/serialization failures
  # into `{:error, :contended}` instead of a crash.
  defp transact(fun) do
    Repo.transaction(fun)
  rescue
    e in Postgrex.Error -> {:error, contended_or_reraise(e)}
  end

  # Deadlock/serialization failures are contention, not corruption: surface a
  # retryable reason instead of crashing the caller. Everything else reraises.
  defp contended_or_reraise(%Postgrex.Error{postgres: %{code: code}} = error) when code in ["40P01", "40001"] do
    _ = error
    :contended
  end

  defp contended_or_reraise(error), do: raise(error)

  defp lock(id) do
    case Repo.query!(
           "SELECT status, series_key, agent_reviewed_at FROM incidents WHERE id = $1 FOR UPDATE",
           [Ecto.UUID.dump!(id)]
         ) do
      %{rows: [[status, series_key, agent_reviewed_at]]} ->
        {:ok, status, series_key, agent_reviewed_at}

      %{rows: []} ->
        :not_found
    end
  end

  @doc """
  Insert a timeline line immediately under the `## Timeline` heading.

  The review template requires the heading; a recurrence is part of the
  timeline, not an appendix at the bottom of the document. When the heading is
  missing (a hand-written draft that ignored the template) the line is appended
  with a heading of its own so the information is never silently dropped.
  """
  def append_timeline_line(markdown, line) when is_binary(markdown) do
    case Regex.run(~r/^## Timeline[ \t]*$/m, markdown, return: :index) do
      [{start, length} | _] ->
        insert_at = start + length
        prefix = binary_part(markdown, 0, insert_at)
        rest = binary_part(markdown, insert_at, byte_size(markdown) - insert_at)
        prefix <> "\n\n" <> line <> rest

      _ ->
        markdown <> "\n\n## Timeline\n\n" <> line
    end
  end

  def append_timeline_line(nil, line), do: "## Timeline\n\n" <> line

  @doc "One deterministic line describing a recurrence."
  def recurrence_line(episode, number) do
    opened = iso(episode[:opened_at])
    resolved = iso(episode[:resolved_at])

    mttr =
      case {episode[:opened_at], episode[:resolved_at]} do
        {%DateTime{} = opened, %DateTime{} = resolved} ->
          seconds = DateTime.diff(resolved, opened, :second)
          "#{div(seconds, 60)}m #{rem(seconds, 60)}s"

        _ ->
          "unknown duration"
      end

    severity = episode[:severity_peak] || "unknown"
    "- #{opened} → #{resolved}: recurred — #{severity}, #{mttr} (episode #{number})"
  end

  defp iso(nil), do: "unknown"

  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp iso(%NaiveDateTime{} = dt), do: dt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()

  defp naive_utc(nil), do: nil
  defp naive_utc(%DateTime{} = dt), do: DateTime.to_naive(dt)
  defp naive_utc(%NaiveDateTime{} = dt), do: dt

  defp ash_get!(id) do
    {:ok, incident} = Incident.get(id, authorize?: false)
    incident
  end
end
