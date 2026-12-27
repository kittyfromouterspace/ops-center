defmodule OpsCenter.Domain.IncidentReview do
  @moduledoc """
  `record_incident_review` — the write side of the incident review agent
  (2026-12-10).

  A series is one story with many episodes (`series_key`); this tool is where
  the reviewer turns the newest episode into that story. Every check is
  deterministic and server-side — the model supplies prose, the harness decides
  whether it is a legal review:

    * **Stale-group guard.** The series' live draft count must equal
      `expected_draft_count`. A reviewer that measured the queue and then wrote
      for a minute is refused if the group moved underneath it; it re-reads
      and retries. Publishing onto a changed group is the one failure mode
      this gate exists to prevent.
    * **One anchor per series.** A series that is already published/dismissed
      is never reviewed again; later episodes are recurrences, recorded by
      the harness. `no_incident` does not bypass this.
    * **One open review per series.** A shadow review is a real review; a
      newer episode must not silently overwrite it. The tool refuses and names
      the pending review's incident id.
    * **Template contract.** Required H2 sections and frontmatter lines are
      checked for presence, the banned blameless-phrase list is rejected
      case-insensitively, and the body is capped at 20 KB. Validation is
      structural, not semantic — truth is what the human publish window and
      the attitude gate are for.
    * **Follow-up taxonomy.** 0–4 follow-ups, each one of `code_fix`,
      `environment`, `agent_guidance`, `detection`, each with a one-line title
      and an acceptance check. Every filed ticket carries `repo`, `complexity`
      and `impact` so `the coding-agent service` can claim the bounded
      ones; `environment` deliberately gets `repo: nil` and waits for a human.
    * **Attribution.** The review is stamped `reviewed_by_kind: :agent` and
      `reviewed_by_user_id` points at the seeded `scribe@agent.local` user, so
      every existing reader keeps working and the UI can show "written by
      agent".
    * **Shadow is a boolean, not a table.** `publish: false` writes the same
      markdown, files the same follow-ups, and collapses the same siblings;
      only the status stays `draft` (Gate A). `publish: true` is Gate B.

  Follow-ups are filed through `OpsCenter.Planning.BacklogItem.create` in
  family `"ops-incident-followups"`, deduped on
  `"incident:<primary_id>:<kind>:<slug>"` by a partial-unique index. A retry
  after a crashed write returns the live ticket (`deduplicated: true`) instead
  of filing twice. A reviewer may also cite an already-open ticket with
  `existing_number`; nothing is filed then.

  No data layer: the resource exists only to host the generic MCP action.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Accounts.User
  alias OpsCenter.Agent.Memory
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Incidents
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Missions

  require Ash.Query

  @family "ops-incident-followups"
  @system_user_email "scribe@agent.local"

  @required_sections [
    "Summary",
    "Timeline",
    "Root cause",
    "Contributing factors",
    "What we changed",
    "What we learned",
    "Follow-ups"
  ]

  # "Human error" is the failure mode this archive exists to replace. Naming a
  # person stops the analysis one question early; the review must name the
  # system shape that made the mistake reachable. Kept deliberately short —
  # a long blocklist turns into a game of synonyms.
  @banned_phrases [
    "be more careful",
    "we'll be more careful",
    "we will be more careful",
    "human error",
    "operator error",
    "failed to follow"
  ]

  @max_markdown_bytes 20_480
  @max_follow_ups 4
  @kinds ["code_fix", "environment", "agent_guidance", "detection"]

  # Conservative, kind-derived bounds the janitor's picker understands.
  # `environment` is never auto-dispatchable (repo nil): infra changes go
  # through an approval proposal, never a coder job.
  @defaults %{
    "code_fix" => %{repo: nil, complexity: 2, impact: 3, max_complexity: 2},
    "agent_guidance" => %{repo: "ops_center", complexity: 1, impact: 2, max_complexity: 2},
    "detection" => %{repo: "ops_center", complexity: 2, impact: 4, max_complexity: 5},
    "environment" => %{repo: nil, complexity: 3, impact: 3, max_complexity: 5}
  }

  actions do
    action :record, :map do
      description """
      Record the post-mortem review of one incident SERIES (the write side of
      `incident_review_queue` / `incident_series_detail`). Reads the series and
      its live drafts, then either publishes the write-up (publish=true, Gate
      B), records it as a shadow review (publish=false, Gate A), or dismisses
      the series with outcome="no_incident". In every outcome the other live
      drafts in the series are superseded, so a series has exactly one story.
      Refuses when expected_draft_count no longer matches the live drafts, when
      the series already has an anchor, or when another agent review is newer
      and unpublished (returns that incident id).

      markdown (outcome=incident) must follow docs/incidents/README.md: an H1
      "# YYYY-MM-DD — title", the frontmatter lines **Status:**, **User
      impact:**, **Duration:**, **Manifest items:**, **Playbook rules
      touched:**, and non-empty H2 sections Summary, Timeline, Root cause,
      Contributing factors, What we changed, What we learned, Follow-ups. Max
      20 KB; blameless-phrase list is rejected ("be more careful", "human
      error", "operator error", …).

      follow_ups (0–4; at least 1 for no_incident): each {kind, title,
      acceptance} with kind in code_fix | environment | agent_guidance |
      detection, plus optional repo, complexity, impact, and existing_number
      (cite an open B-NNN instead of filing). Filed tickets land in family
      "ops-incident-followups" with repo/complexity/impact so the janitor can
      claim the bounded ones; environment stays repo=nil.

      Returns {status, incident_id, series_key, published_at,
      reviewed_by_kind, siblings_discarded, follow_ups: [{number, kind, title,
      deduplicated, existing}], deduplicated}. Verify with
      `incident_series_detail` (anchor state, episode history) and
      `get_backlog_item` (each filed follow-up).
      """

      argument :series_key, :string do
        allow_nil? false
        description "The `series_key` from `incident_review_queue`."
      end

      argument :primary_incident_id, :uuid do
        allow_nil? false

        description "The `primary_incident_id` from the queue row: the draft the write-up lands on."
      end

      argument :expected_draft_count, :integer do
        allow_nil? false
        constraints min: 1

        description "The `draft_count` the queue showed. If the live count differs, the review is refused as stale."
      end

      argument :outcome, :string do
        allow_nil? false

        description ~s{"incident" (a real incident, needs markdown) or "no_incident" (dismiss the series, needs dismiss_reason and >=1 follow-up).}
      end

      argument :markdown, :string do
        allow_nil? true
        description "Full template body. Required for outcome=incident; ignored for no_incident."
      end

      argument :dismiss_reason, :string do
        allow_nil? true

        description ~s{Required for no_incident: why this is not an incident (stored as "no incident: <reason>").}
      end

      argument :follow_ups, {:array, :map} do
        allow_nil? true
        description "0–4 typed follow-ups; see the action description."
      end

      argument :publish, :boolean do
        allow_nil? true
        default false

        description "true = publish directly (Gate B). false (default) = shadow review, a human publishes."
      end

      argument :client, :string do
        allow_nil? true
        description ~s{Optional caller name (e.g. "scribe"), recorded in the log line.}
      end

      run fn input, context ->
        do_record(input.arguments, context.actor)
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      # Any authenticated MCP key may REACH the tool. The deterministic
      # validation, the stale-count guard and the one-anchor rule are the gate;
      # the inner incident/backlog writes run privileged in the run function,
      # exactly like AgentFindingFile.
      authorize_if actor_present()
    end

    # Role-scoped separately: policies AND across blocks (checks OR within
    # one), so this narrows the baseline above. Mission-scoped keys must not
    # publish fleet-wide or file backlog tickets.
    policy action(:record) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end
  end

  defp do_record(args, actor) do
    case run_review(args, actor) do
      {:ok, result} -> {:ok, result}
      {:error, message} -> {:error, tool_error(describe(message))}
    end
  end

  defp run_review(args, actor) do
    series_key = String.trim(args[:series_key] || "")

    with {:ok, outcome} <- parse_outcome(args[:outcome]),
         {:ok, follow_ups} <- normalize_follow_ups(args[:follow_ups], outcome),
         {:ok, markdown} <- validate_content(outcome, args) do
      locked_review(args, actor, outcome, follow_ups, markdown, series_key)
    end
  end

  # Everything that reads or writes series state runs under the series
  # advisory lock, in ONE transaction: guards are re-checked against the
  # locked state, follow-ups are filed inside the transaction, and the
  # review write joins it — a refused or raced write rolls the tickets back
  # with it instead of orphaning them. The lock is also what the LiveView /
  # recurrence paths take, so no writer can interleave mid-review.
  defp locked_review(args, actor, outcome, follow_ups, markdown, series_key) do
    result =
      Incidents.with_series_lock(series_key, fn ->
        with {:ok, scribe_id} <- scribe_user_id(),
             {:ok, primary, drafts} <-
               load_series(args[:primary_incident_id], series_key),
             :ok <- check_expected(drafts, args[:expected_draft_count]),
             :ok <- check_no_anchor(series_key),
             :ok <- check_pending_review(drafts, primary),
             :ok <- check_gate(args[:publish]),
             {:ok, filed} <- file_follow_ups(follow_ups, primary, actor),
             {:ok, markdown} <- append_follow_ups(markdown, filed),
             :ok <- check_size(markdown),
             {:ok, updated, siblings} <-
               write_review(
                 outcome,
                 primary,
                 markdown,
                 args[:publish],
                 args[:dismiss_reason],
                 filed,
                 scribe_id
               ) do
          {:ok, updated, siblings, filed}
        else
          {:error, message} -> OpsCenter.Repo.rollback(error_message(message))
        end
      end)

    case result do
      {:ok, {:ok, updated, siblings, filed}} ->
        log(outcome, updated, siblings, filed, args[:client])
        {:ok, result(updated, siblings, filed)}

      {:error, message} ->
        {:error, message}
    end
  end

  # Gate B opens only server-side: direct publish (and permanent dismissal)
  # require the clean streak — see Incidents.gate_b_status/0. A caller with
  # publish=true before the bar is met gets a refuse-and-shadow message,
  # never a silent publish.
  defp check_gate(true) do
    status = Incidents.gate_b_status()

    if status.open? do
      :ok
    else
      {:error,
       "Gate B is not open: #{status.clean_count}/#{status.required} consecutive clean " <>
         "shadow reviews have been human-published unedited. Record with publish=false " <>
         "(shadow review) until the streak completes."}
    end
  end

  # --- validation ----------------------------------------------------------
  defp check_gate(_publish), do: :ok

  defp check_size(nil), do: :ok

  defp check_size(markdown) when is_binary(markdown) do
    if byte_size(markdown) > @max_markdown_bytes do
      {:error,
       "markdown with the Filed follow-up links is #{byte_size(markdown)} bytes; " <>
         "the cap is #{@max_markdown_bytes}. Tighten it and resubmit."}
    else
      :ok
    end
  end

  defp parse_outcome(outcome) do
    case outcome
         |> to_string()
         |> String.trim()
         |> String.downcase()
         |> String.replace("-", "_") do
      "incident" -> {:ok, :incident}
      "no_incident" -> {:ok, :no_incident}
      other -> {:error, "outcome must be \"incident\" or \"no_incident\", got #{inspect(other)}"}
    end
  end

  defp validate_content(:incident, args) do
    if blank?(args[:markdown]) do
      {:error, "markdown is required when outcome=incident"}
    else
      validate_markdown(args[:markdown])
    end
  end

  defp validate_content(:no_incident, args) do
    banned = banned_phrases(args[:dismiss_reason] || "")

    cond do
      blank?(args[:dismiss_reason]) ->
        {:error, "dismiss_reason is required when outcome=no_incident"}

      banned != [] ->
        {:error, "dismiss_reason contains banned blameless phrases: #{inspect(banned)}"}

      true ->
        {:ok, nil}
    end
  end

  defp validate_markdown(markdown) do
    # Structural checks run on a newline-normalized, fence-stripped copy so
    # CRLF input and headings quoted inside code fences don't produce false
    # verdicts. The stored body is the author's original.
    normalized =
      markdown
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")

    structural = strip_fences(normalized)
    banned = banned_phrases(normalized)
    sections = section_problems(structural)
    frontmatter = frontmatter_problems(structural)

    cond do
      byte_size(markdown) > @max_markdown_bytes ->
        {:error,
         "markdown is #{byte_size(markdown)} bytes; the cap is #{@max_markdown_bytes} " <>
           "(~2–3 pages). Tighten it and resubmit."}

      banned != [] ->
        {:error,
         "markdown contains banned blameless phrases: #{inspect(banned)}. " <>
           "Name the system shape that made the failure reachable instead."}

      Memory.possible_secret?(markdown) ->
        {:error, "markdown looks like it contains a secret; remove it and resubmit"}

      sections != [] ->
        {:error, "markdown is missing template structure: #{Enum.join(sections, "; ")}"}

      frontmatter != [] ->
        {:error, "markdown is missing frontmatter: #{Enum.join(frontmatter, "; ")}"}

      true ->
        {:ok, markdown}
    end
  end

  defp strip_fences(markdown) do
    Regex.replace(~r/```.*?```|~~~.*?~~~/s, markdown, "")
  end

  defp error_message(message) when is_binary(message), do: message
  defp error_message(:contended), do: "the series is being written concurrently; retry shortly"
  defp error_message(:not_found), do: "the primary incident no longer exists; re-read the queue"
  defp error_message(:possible_secret), do: "markdown looks like it contains a secret"

  defp error_message({:not_draft, status}),
    do: "the primary incident is #{status}, not a draft (it was reviewed concurrently)"

  defp error_message(other), do: inspect(other)

  defp banned_phrases(text) do
    down = String.downcase(text)
    Enum.filter(@banned_phrases, &String.contains?(down, &1))
  end

  # --- follow-ups ----------------------------------------------------------
  defp section_problems(markdown) do
    Enum.flat_map(@required_sections, fn section ->
      regex = ~r/^## #{Regex.escape(section)}[ \t]*\n(.*?)(?=^## |\z)/ms

      case Regex.run(regex, markdown) do
        [_, body] -> if String.trim(body) == "", do: ["## #{section} is empty"], else: []
        nil -> ["missing ## #{section}"]
      end
    end)
  end

  defp frontmatter_problems(markdown) do
    checks = [
      {"title", ~r/^# \d{4}-\d{2}-\d{2}\s+[—–-]\s+\S.*$/mu},
      {"**Status:**", ~r/^\*\*Status:\*\*\s+\S.*$/m},
      {"**User impact:**", ~r/^\*\*User impact:\*\*\s+\S.*$/m},
      {"**Duration:**", ~r/^\*\*Duration:\*\*\s+\S.*$/m},
      {"**Manifest items:**", ~r/^\*\*Manifest items:\*\*\s+\S.*$/m},
      {"**Playbook rules touched:**", ~r/^\*\*Playbook rules touched:\*\*\s+\S.*$/m}
    ]

    Enum.flat_map(checks, fn {label, regex} ->
      if Regex.match?(regex, markdown), do: [], else: ["missing #{label}"]
    end)
  end

  defp normalize_follow_ups(raw, outcome) do
    raw = raw || []

    cond do
      not is_list(raw) ->
        {:error, "follow_ups must be a list"}

      length(raw) > @max_follow_ups ->
        {:error, "at most #{@max_follow_ups} follow-ups are allowed; got #{length(raw)}"}

      outcome == :no_incident and raw == [] ->
        {:error,
         "outcome=no_incident needs at least one follow-up: what should change so this " <>
           "does not come back (usually a `detection` follow-up about the rule)?"}

      true ->
        case raw
             |> Enum.with_index(1)
             |> Enum.reduce_while({:ok, []}, fn {attrs, index}, {:ok, acc} ->
               case normalize_follow_up(attrs) do
                 {:ok, follow_up} -> {:cont, {:ok, acc ++ [follow_up]}}
                 {:error, message} -> {:halt, {:error, "follow_ups[#{index}]: #{message}"}}
               end
             end) do
          {:ok, follow_ups} ->
            # One request must not file (or cite) the same thing twice: the
            # result's Filed line and follow_up_numbers would name the same
            # B-NNN twice and a reworded duplicate would mint a second ticket.
            {:ok,
             Enum.uniq_by(follow_ups, fn follow_up ->
               if follow_up.existing_number do
                 {:existing, follow_up.existing_number}
               else
                 # Full normalized title, not the truncated slug: titles that
                 # differ only past the slug cut are distinct follow-ups.
                 {:filed, follow_up.kind, String.downcase(follow_up.title)}
               end
             end)}

          other ->
            other
        end
    end
  end

  defp normalize_follow_up(attrs) when is_map(attrs) do
    with {:ok, kind} <- follow_up_kind(field(attrs, :kind)),
         {:ok, title} <- follow_up_title(field(attrs, :title)),
         {:ok, acceptance} <- follow_up_acceptance(attrs),
         {:ok, existing} <- existing_number(field(attrs, :existing_number)),
         {:ok, repo} <- follow_up_repo(kind, field(attrs, :repo), existing),
         {:ok, complexity} <- follow_up_complexity(kind, field(attrs, :complexity)),
         {:ok, impact} <- follow_up_impact(kind, field(attrs, :impact)) do
      {:ok,
       %{
         kind: kind,
         title: title,
         acceptance: acceptance,
         existing_number: existing,
         repo: repo,
         complexity: complexity,
         impact: impact
       }}
    end
  end

  defp normalize_follow_up(_attrs), do: {:error, "must be an object"}

  defp follow_up_kind(kind) do
    kind = kind |> to_string() |> String.trim() |> String.downcase()

    if kind in @kinds do
      {:ok, kind}
    else
      {:error, "kind must be one of #{Enum.join(@kinds, ", ")}; got #{inspect(kind)}"}
    end
  end

  defp follow_up_title(title) do
    title = title |> to_string() |> String.trim()

    cond do
      title == "" -> {:error, "title is required"}
      String.contains?(title, "\n") -> {:error, "title must be one line"}
      String.length(title) > 180 -> {:error, "title must be at most 180 characters"}
      banned_phrases(title) != [] -> {:error, "title contains a banned blameless phrase"}
      Memory.possible_secret?(title) -> {:error, "title looks like it contains a secret"}
      true -> {:ok, title}
    end
  end

  defp follow_up_acceptance(attrs) do
    acceptance = field(attrs, :acceptance) || field(attrs, :acceptance_check)
    acceptance = acceptance |> to_string() |> String.trim()

    cond do
      acceptance == "" ->
        {:error, "acceptance is required (how will we know it is fixed?)"}

      byte_size(acceptance) > 2_000 ->
        {:error, "acceptance must be at most 2000 bytes"}

      banned_phrases(acceptance) != [] ->
        {:error, "acceptance contains a banned blameless phrase"}

      Memory.possible_secret?(acceptance) ->
        {:error, "acceptance looks like it contains a secret"}

      true ->
        {:ok, acceptance}
    end
  end

  defp existing_number(nil), do: {:ok, nil}
  defp existing_number(""), do: {:ok, nil}

  defp existing_number(number) when is_binary(number) do
    case Regex.run(~r/^[Bb]-(\d+)$/, String.trim(number)) do
      [_, digits] -> {:ok, "B-" <> digits}
      nil -> {:error, "existing_number must look like B-123"}
    end
  end

  defp existing_number(_), do: {:error, "existing_number must look like B-123"}

  # `environment` changes are never coder-dispatchable: they go through an
  # approval proposal, so the ticket deliberately has no repo to be picked.
  defp follow_up_repo("environment", _repo, _existing), do: {:ok, nil}

  # Citing an existing ticket files nothing, so no repo is required — but a
  # supplied one still has to be a plausible project slug.
  defp follow_up_repo("code_fix", repo, existing) when is_binary(existing) do
    case repo |> to_string() |> String.trim() do
      "" -> {:ok, nil}
      value -> validate_repo(value)
    end
  end

  defp follow_up_repo("code_fix", repo, _existing) do
    case repo |> to_string() |> String.trim() do
      "" -> {:error, "code_fix requires repo (the project whose code must change)"}
      value -> validate_repo(value)
    end
  end

  defp follow_up_repo(kind, repo, _existing) do
    case repo |> to_string() |> String.trim() do
      "" -> {:ok, @defaults[kind].repo}
      value -> validate_repo(value)
    end
  end

  # The janitor dispatches code_fix tickets by repo name; an unconstrained
  # string (paths, prose, injection text) must never reach it.
  defp validate_repo(value) do
    if Regex.match?(~r/^[a-z0-9][a-z0-9_-]*$/, value) and String.length(value) <= 100 do
      {:ok, value}
    else
      {:error, "repo must be a plain project slug (lowercase letters, digits, '-' or '_')"}
    end
  end

  defp follow_up_complexity(kind, nil), do: {:ok, @defaults[kind].complexity}

  defp follow_up_complexity(kind, complexity) do
    max = @defaults[kind].max_complexity

    case as_integer(complexity) do
      {:ok, value} when value >= 1 and value <= max ->
        {:ok, value}

      {:ok, value} ->
        {:error, "complexity #{value} is too high for #{kind} (max #{max})"}

      :error ->
        {:error, "complexity must be an integer 1..#{max}"}
    end
  end

  defp follow_up_impact(kind, nil), do: {:ok, @defaults[kind].impact}

  defp follow_up_impact(_kind, impact) do
    case as_integer(impact) do
      # --- series guards -------------------------------------------------------
      {:ok, value} when value in 1..5 -> {:ok, value}
      _ -> {:error, "impact must be an integer 1..5"}
    end
  end

  defp as_integer(value) when is_integer(value), do: {:ok, value}

  defp as_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} -> {:ok, integer}
      _ -> :error
    end
  end

  defp as_integer(_), do: :error

  defp load_series(primary_id, series_key) do
    case Incident
         |> Ash.Query.filter(id == ^primary_id)
         |> Ash.read_one(authorize?: false) do
      {:ok, %Incident{} = primary} ->
        with :ok <- check_primary(primary, series_key) do
          drafts =
            Incident
            |> Ash.Query.filter(series_key == ^series_key and status == :draft)
            |> Ash.Query.sort(opened_at: :desc, inserted_at: :desc, id: :desc)
            |> Ash.read!(authorize?: false)

          {:ok, primary, drafts}
        end

      _ ->
        {:error, "no incident with id #{primary_id}"}
    end
  end

  defp check_primary(%Incident{} = primary, series_key) do
    cond do
      primary.series_key != series_key ->
        {:error,
         "primary_incident_id #{primary.id} belongs to #{inspect(primary.series_key)}, " <>
           "not #{inspect(series_key)}"}

      primary.status != :draft ->
        {:error, "primary_incident_id #{primary.id} is #{primary.status}, not a draft"}

      true ->
        :ok
    end
  end

  defp check_expected(drafts, expected) do
    actual = length(drafts)

    if actual == expected do
      :ok
    else
      {:error,
       "stale_group: the series has #{actual} live drafts, but expected_draft_count is " <>
         "#{expected}. Re-read `incident_review_queue` and retry on the current row."}
    end
  end

  defp check_no_anchor(series_key) do
    case Incidents.anchor(series_key) do
      {:ok, anchor} ->
        {:error,
         "series already has an anchor (incident #{anchor.id}, #{anchor.status}); later " <>
           "episodes are recurrences recorded by the harness, not new reviews"}

      # --- writes --------------------------------------------------------------
      :none ->
        :ok
    end
  end

  defp check_pending_review(drafts, primary) do
    case Enum.find(drafts, fn draft ->
           draft.id != primary.id and draft.reviewed_at != nil and
             draft.reviewed_by_kind == :agent
         end) do
      nil ->
        :ok

      pending ->
        {:error,
         "one open review per series: incident #{pending.id} already carries an agent review " <>
           "from #{DateTime.to_iso8601(pending.reviewed_at)}; publish or discard it (call " <>
           "`record_incident_review` with that id) before reviewing a newer episode"}
    end
  end

  defp write_review(:incident, primary, markdown, true, _reason, filed, scribe_id) do
    Incidents.publish(primary, markdown, reviewer(scribe_id), numbers(filed))
  end

  defp write_review(:incident, primary, markdown, _publish, _reason, filed, scribe_id) do
    Incidents.shadow_review(primary, markdown, reviewer(scribe_id), numbers(filed))
  end

  defp write_review(:no_incident, primary, _markdown, true, reason, filed, scribe_id) do
    Incidents.dismiss(
      primary,
      "no incident: " <> String.trim(reason || ""),
      reviewer(scribe_id),
      numbers(filed)
    )
  end

  # Shadow no_incident is a *pending* dismissal: the row stays a draft a
  # human confirms (or overrides) in the UI. Nothing permanent happens at
  # Gate A.
  defp write_review(:no_incident, primary, _markdown, _publish, reason, filed, scribe_id) do
    Incidents.pending_dismiss(
      primary,
      "no incident: " <> String.trim(reason || ""),
      reviewer(scribe_id),
      numbers(filed)
    )
  end

  # Every review this tool records is agent-authored. `reviewed_by_kind` is the
  # discriminator readers use; the user row keeps the existing FK-less readers
  # (and the UI's author line) working. `publisher_id` is the scribe user for
  # a direct (Gate B) publish — the gate check has already verified eligibility.
  defp reviewer(scribe_id) do
    %{id: scribe_id, kind: :agent, publisher_id: scribe_id}
  end

  # The seeded attribution user must exist: silently stamping `nil` made
  # agent reviews unattributable and broke the LiveView's keep-agent path.
  defp scribe_user_id do
    User
    |> Ash.Query.filter(email == ^@system_user_email)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %User{id: id}} ->
        {:ok, id}

      _ ->
        {:error,
         "the scribe system user (#{@system_user_email}) does not exist — " <>
           "the seed migration has not run on this database"}
    end
  end

  defp numbers(filed), do: Enum.map(filed, & &1["number"])

  defp file_follow_ups(follow_ups, primary, actor) do
    Enum.reduce_while(follow_ups, {:ok, []}, fn follow_up, {:ok, acc} ->
      case file_follow_up(follow_up, primary, actor) do
        {:ok, filed} -> {:cont, {:ok, acc ++ [filed]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp file_follow_up(%{existing_number: number} = follow_up, _primary, _actor) when is_binary(number) do
    case BacklogItem.by_number(number, authorize?: false) do
      {:ok, %BacklogItem{status: :shipped}} ->
        {:error, "existing_number #{number} is shipped; cite an open ticket or file a new one"}

      {:ok, %BacklogItem{status: :superseded}} ->
        {:error, "existing_number #{number} has been superseded; cite the live ticket or file a new one"}

      {:ok, item} ->
        {:ok, filed_map(item.number, follow_up, false, true)}

      _ ->
        {:error, "existing_number #{number} does not name a backlog ticket"}
    end
  end

  defp file_follow_up(follow_up, primary, actor) do
    source = source_key(primary.id, follow_up)

    case find_existing(source) do
      {:ok, item} ->
        {:ok, filed_map(item.number, follow_up, true, false)}

      :none ->
        attrs = %{
          title: follow_up.title,
          body: body(follow_up, primary),
          family: @family,
          status: :open,
          source: source,
          repo: follow_up.repo,
          complexity: follow_up.complexity,
          impact: follow_up.impact,
          # B-5431: a follow-up carries incident detail, so it is filed under
          # the platform's own mission (admins and staff); `repo` stays what
          # names the code to change.
          project_slugs: Missions.platform()
        }

        opts = [actor: actor, authorize?: false] ++ Missions.filing_opts(attrs.project_slugs)

        case BacklogItem.create(attrs, opts) do
          {:ok, item} ->
            {:ok, filed_map(item.number, follow_up, false, false)}

          {:error, error} ->
            # A concurrent retry can win the source race; re-read before
            # reporting a failure — dedup is the desired outcome.
            case find_existing(source) do
              {:ok, item} ->
                {:ok, filed_map(item.number, follow_up, true, false)}

              :none ->
                {:error, "could not file follow-up #{inspect(follow_up.title)}: #{describe(error)}"}
            end
        end
    end
  end

  defp find_existing(source) do
    BacklogItem
    |> Ash.Query.filter(source == ^source and family == ^@family and status != :shipped)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [item | _]} -> {:ok, item}
      _ -> :none
    end
  rescue
    _ -> :none
  end

  defp filed_map(number, follow_up, deduplicated?, existing?) do
    %{
      "number" => number,
      "kind" => follow_up.kind,
      "title" => follow_up.title,
      "deduplicated" => deduplicated?,
      "existing" => existing?
    }
  end

  defp source_key(primary_id, follow_up) do
    # Slug + short hash of the FULL title: titles that differ only after the
    # slug truncation point (or only in punctuation) used to collide into
    # silently returning the wrong ticket as "deduplicated".
    digest =
      :sha256
      |> :crypto.hash(follow_up.title)
      |> Base.encode16(case: :lower)
      |> String.slice(0, 8)

    "incident:#{primary_id}:#{follow_up.kind}:#{slug(follow_up.title)}-#{digest}"
  end

  defp slug(title) do
    title
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 48)
    |> String.trim_trailing("-")
    |> case do
      "" -> "follow-up"
      value -> value
    end
  end

  defp body(follow_up, primary) do
    # --- follow-up rendering -------------------------------------------------
    """
    Follow-up from the post-mortem for `#{primary.series_key}` (incident `#{primary.id}`).

    **Acceptance check:** #{follow_up.acceptance}

    _Kind: #{follow_up.kind}. Filed by the incident review agent as a bounded,
    revertible change. The incident body is the context, not a second ticket._
    """
  end

  defp append_follow_ups(markdown, []), do: {:ok, markdown}
  defp append_follow_ups(nil, _filed), do: {:ok, nil}

  defp append_follow_ups(markdown, filed) do
    links = Enum.map_join(filed, ", ", &"#{&1["number"]} (`#{&1["kind"]}`)")

    case Regex.run(~r/^## Follow-ups[ \t]*\r?$/m, markdown, return: :index) do
      [{start, length} | _] ->
        insert_at = start + length
        prefix = binary_part(markdown, 0, insert_at)
        rest = binary_part(markdown, insert_at, byte_size(markdown) - insert_at)
        {:ok, prefix <> "\n\n**Filed:** " <> links <> rest}

      _ ->
        {:ok, markdown <> "\n\n## Follow-ups\n\n**Filed:** " <> links}
    end
  end

  defp result(updated, siblings, filed) do
    %{
      "status" => to_string(updated.status),
      "incident_id" => updated.id,
      "series_key" => updated.series_key,
      "published_at" => iso(updated.published_at),
      "reviewed_by_kind" => updated.reviewed_by_kind && to_string(updated.reviewed_by_kind),
      "siblings_discarded" => length(siblings),
      "follow_ups" => filed,
      "deduplicated" => filed != [] and Enum.all?(filed, & &1["deduplicated"])
    }
  end

  # --- helpers -------------------------------------------------------------
  defp log(outcome, updated, siblings, filed, client) do
    require Logger

    Logger.info(
      "IncidentReview: #{client || "agent"} recorded #{outcome} for #{updated.series_key} " <>
        "(incident #{updated.id}, #{length(siblings)} siblings superseded, " <>
        "#{length(filed)} follow-ups)"
    )
  end

  defp field(attrs, key), do: attrs[key] || attrs[to_string(key)]

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp iso(%NaiveDateTime{} = dt), do: dt |> DateTime.from_naive!("Etc/UTC") |> iso()

  # Wrap a message as an InvalidArgument so AshAi renders it for MCP clients
  # (a plain-string error becomes an opaque "unexpected error occurred").
  defp tool_error(message) do
    Ash.Error.Action.InvalidArgument.exception(field: :series_key, message: message)
  end

  defp describe(message) when is_binary(message), do: message

  defp describe(%{__struct__: _} = error) do
    Exception.message(error)
  rescue
    _ -> inspect(error)
  end

  defp describe(error), do: inspect(error)
end
