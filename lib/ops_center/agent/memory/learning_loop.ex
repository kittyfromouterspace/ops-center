defmodule OpsCenter.Agent.Memory.LearningLoop do
  @moduledoc """
  Imports deterministic operational learnings into Recollect lightweight memory.
  """

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.Memory.DocAllowlist
  alias OpsCenter.Domain.LogFinding

  require Ash.Query
  require Logger

  @repo_root File.cwd!()
  @section_titles %{
    "what we learned" => :what_we_learned,
    "lessons" => :what_we_learned,
    "what changed" => :what_changed,
    "what we changed" => :what_changed,
    "learned / follow-ups" => :what_we_learned,
    "follow-ups" => :followups,
    "follow-ups (filed)" => :followups,
    "followups" => :followups
  }

  @private_key_pattern ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----/
  @token_assignment_patterns [
    ~r/\b((?:api|access|secret|private|bearer|refresh)[_-]?token\s*[:=]\s*)[^\s"'`]+/i,
    ~r/\b((?:api|secret|private)[_-]?key\s*[:=]\s*)[^\s"'`]+/i,
    ~r/\b(password\s*[:=]\s*)[^\s"'`]+/i
  ]

  # B-4729: incident write-ups are DB incident reviews in v1; the
  # compile-baked docs/incidents corpus was pruned from the publishing
  # tree. sync_incidents/1 discovers any locally-kept incident files on
  # disk at runtime (absent in a release → scans none, log-findings
  # ingestion unaffected).

  defmodule Summary do
    @moduledoc false
    defstruct scanned: 0, learned: 0, unchanged: 0, skipped: 0, failed: 0, failures: []
  end

  @doc "Import all deterministic learning sources."
  def sync_all(opts \\ []) do
    opts
    |> sync_incidents()
    |> merge(sync_resolved_log_findings(opts))
    |> tap(fn summary ->
      Logger.info(
        "LearningLoop: scanned=#{summary.scanned} learned=#{summary.learned} unchanged=#{summary.unchanged} " <>
          "skipped=#{summary.skipped} failed=#{summary.failed}"
      )
    end)
  end

  @doc "Import lessons from incident writeups under docs/incidents/ (when present)."
  def sync_incidents(opts \\ []) do
    paths = Keyword.get(opts, :incident_paths, disk_incident_paths())

    Enum.reduce(paths, %Summary{}, fn path, summary ->
      path = normalize_relative_path(path)

      # Guard the read with the SAME allow-list `DocumentSync.sync_one/3` uses
      # (sobelow Traversal.FileModule, learning_loop.ex:274). `incident_paths`
      # is caller-supplied and `read_incident/1`'s fallback branch reads
      # straight off disk, so without this an arbitrary repo file — a config,
      # a key — could be ingested into agent memory as if it were an incident
      # writeup. Normalising alone is not enough: it stops the path escaping
      # the repo, not it pointing somewhere inside the repo it should not.
      #
      # `DocAllowlist` already covers `docs/incidents/*.md`, and its moduledoc
      # calls duplicated filters "a drift hazard" — this closes exactly that
      # drift, since DocumentSync checked and this did not.
      if DocAllowlist.allowed?(path) do
        case read_incident(path) do
          {:ok, markdown} -> import_incident(path, markdown, summary)
          {:skip, reason} -> skip(summary, path, reason)
          {:error, reason} -> fail(summary, path, reason)
        end
      else
        skip(summary, path, :not_allowed)
      end
    end)
  end

  @doc "Import outcome memories from resolved log findings."
  def sync_resolved_log_findings(_opts \\ []) do
    LogFinding
    |> Ash.Query.filter(status == :resolved and not is_nil(resolved_at))
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, findings} ->
        Enum.reduce(findings, %Summary{}, &import_log_finding/2)

      {:error, reason} ->
        fail(%Summary{}, "log_findings", reason)
    end
  end

  defp import_incident(path, markdown, summary) do
    sections = extract_learning_sections(markdown)
    summary = %{summary | scanned: summary.scanned + 1}

    if sections == [] do
      %{summary | skipped: summary.skipped + 1}
    else
      sections
      |> Enum.with_index(1)
      |> Enum.reduce(summary, fn {section, index}, acc ->
        content = incident_memory_content(path, section)
        source_id = "incident:#{path}:#{section.source}:#{index}"

        content
        |> remember(
          source_id: source_id,
          entry_type: "observation",
          source: "system",
          tags: incident_tags(path, section),
          metadata: %{
            "source_type" => "incident",
            "relative_path" => path,
            "section" => Atom.to_string(section.source),
            "heading" => section.heading,
            "source_link" => path,
            "explicit_text" => true,
            "tags" => incident_tags(path, section)
          },
          confidence: 0.95,
          half_life_days: 180.0,
          pinned: true
        )
        |> apply_remember_result(acc, source_id)
      end)
    end
  end

  defp import_log_finding(finding, summary) do
    summary = %{summary | scanned: summary.scanned + 1}
    content = log_finding_memory_content(finding)
    source_id = "log_finding:#{finding.id}:resolved"

    content
    |> remember(
      source_id: source_id,
      entry_type: "outcome",
      source: "system",
      summary: "Resolved #{finding.rule_name} finding for #{finding.scope_key || "platform"}",
      tags: log_finding_tags(finding),
      metadata: %{
        "source_type" => "log_finding",
        "source_id" => finding.id,
        "rule_name" => to_string(finding.rule_name),
        "scope_key" => finding.scope_key,
        "severity" => to_string(finding.severity),
        "detected_at" => format_dt(finding.detected_at),
        "resolved_at" => format_dt(finding.resolved_at),
        "resolution_seconds" => resolution_seconds(finding),
        "source_link" => "/log-analysis?id=#{finding.id}",
        "explicit_text" => false,
        "inferred_from_resolution" => true,
        "tags" => log_finding_tags(finding)
      },
      confidence: 0.75,
      half_life_days: 90.0
    )
    |> apply_remember_result(summary, source_id)
  end

  defp remember(content, opts) do
    with {:ok, redacted} <- redact(content) do
      Memory.remember_once(redacted, opts)
    end
  end

  defp extract_learning_sections(markdown) do
    markdown
    |> split_sections()
    |> Enum.filter(&Map.has_key?(@section_titles, normalized_heading(&1.heading)))
    |> Enum.map(fn section ->
      Map.put(section, :source, Map.fetch!(@section_titles, normalized_heading(section.heading)))
    end)
    |> Enum.reject(&(String.trim(&1.body) == ""))
  end

  defp split_sections(markdown) do
    headings = Regex.scan(~r/^##\s+(.+?)\s*$/m, markdown, return: :index)

    headings
    |> Enum.map(fn [{start, length}, {heading_start, heading_length}] ->
      %{
        heading: markdown |> binary_part(heading_start, heading_length) |> String.trim(),
        body_start: start + length
      }
    end)
    |> Enum.with_index()
    |> Enum.map(fn {section, index} ->
      next = Enum.at(headings, index + 1)
      body_end = if next, do: elem(hd(next), 0), else: byte_size(markdown)

      Map.put(
        section,
        :body,
        markdown
        |> binary_part(section.body_start, body_end - section.body_start)
        |> String.trim()
      )
    end)
  end

  defp incident_memory_content(path, section) do
    """
    Incident learning from #{path}

    Section: #{section.heading}

    #{section.body}
    """
  end

  defp log_finding_memory_content(finding) do
    """
    Resolved log finding outcome.

    Rule: #{finding.rule_name}
    Scope: #{finding.scope_key || "platform"}
    Severity: #{finding.severity}
    Detected at: #{format_dt(finding.detected_at)}
    Resolved at: #{format_dt(finding.resolved_at)}
    Resolution seconds: #{resolution_seconds(finding) || "unknown"}

    Symptom:
    #{finding.message}

    Agent diagnostic context:
    #{finding.agent_context || "none"}
    """
  end

  defp incident_tags(path, section) do
    maybe_ticket_tag(["incident", "source:incident", "section:#{section.source}"], path)
  end

  defp log_finding_tags(finding) do
    maybe_scope_tags(
      ["outcome", "log-finding", "finding:#{finding.rule_name}"],
      finding.scope_key
    )
  end

  defp maybe_scope_tags(tags, nil), do: tags

  defp maybe_scope_tags(tags, scope) do
    cond do
      String.starts_with?(scope, "server") -> tags ++ ["host:#{scope}"]
      scope =~ "_" or scope =~ "-" -> tags ++ ["project:#{scope}"]
      true -> tags ++ ["scope:#{scope}"]
    end
  end

  defp maybe_ticket_tag(tags, path) do
    case Regex.run(~r/(?:^|\/)(B-\d{3})/, path) do
      [_match, ticket] -> tags ++ ["ticket:#{ticket}"]
      _ -> tags
    end
  end

  defp disk_incident_paths do
    @repo_root
    |> Path.join("docs/incidents/*.md")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, @repo_root))
    |> Enum.reject(&(&1 == "docs/incidents/README.md"))
    |> Enum.sort()
  end

  # sobelow_skip ["Traversal.FileModule"]
  #
  # Reached only from `sync_incidents/1`, which normalises the path and then
  # requires `DocAllowlist.allowed?/1` — the same guard `DocumentSync.sync_one/3`
  # applies. This reads off disk, so that check is what keeps a
  # caller-supplied `incident_paths` from pulling an arbitrary repo file
  # into agent memory. Pinned by the "sync_incidents/1 path allow-list" tests.
  defp read_incident(path) do
    cond do
      !String.starts_with?(path, "docs/incidents/") or Path.extname(path) != ".md" ->
        {:skip, :outside_incident_allowlist}

      Regex.match?(~r/(^|\/)README\.md$/, path) ->
        {:skip, :readme}

      true ->
        @repo_root
        |> Path.join(path)
        |> File.read()
        |> then(fn
          {:ok, content} -> redact(content)
          error -> error
        end)
    end
  end

  defp redact(content) do
    if Regex.match?(@private_key_pattern, content) do
      {:skip, :private_key}
    else
      redacted =
        Enum.reduce(@token_assignment_patterns, content, fn pattern, acc ->
          Regex.replace(pattern, acc, "\\1[REDACTED]")
        end)

      {:ok, redacted}
    end
  end

  defp apply_remember_result({:ok, :unchanged}, summary, _source_id), do: %{summary | unchanged: summary.unchanged + 1}

  defp apply_remember_result({:ok, _entry}, summary, _source_id), do: %{summary | learned: summary.learned + 1}

  defp apply_remember_result({:skip, reason}, summary, source_id), do: skip(summary, source_id, reason)

  defp apply_remember_result({:error, reason}, summary, source_id), do: fail(summary, source_id, reason)

  defp merge(left, right) do
    %Summary{
      scanned: left.scanned + right.scanned,
      learned: left.learned + right.learned,
      unchanged: left.unchanged + right.unchanged,
      skipped: left.skipped + right.skipped,
      failed: left.failed + right.failed,
      failures: left.failures ++ right.failures
    }
  end

  defp skip(summary, path, reason) do
    Logger.debug("LearningLoop: skipping #{path}: #{inspect(reason)}")
    %{summary | skipped: summary.skipped + 1}
  end

  defp fail(summary, path, reason) do
    Logger.warning("LearningLoop: failed #{path}: #{inspect(reason)}")

    %{
      summary
      | failed: summary.failed + 1,
        failures: [%{path: path, reason: inspect(reason)} | summary.failures]
    }
  end

  defp normalized_heading(heading), do: heading |> String.downcase() |> String.trim()

  defp normalize_relative_path(path) do
    path
    |> Path.expand(@repo_root)
    |> Path.relative_to(@repo_root)
  end

  defp format_dt(nil), do: nil
  defp format_dt(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp format_dt(%NaiveDateTime{} = dt), do: dt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()

  defp resolution_seconds(%{detected_at: %DateTime{} = detected_at, resolved_at: %DateTime{} = resolved_at}) do
    DateTime.diff(resolved_at, detected_at, :second)
  end

  defp resolution_seconds(_finding), do: nil
end
