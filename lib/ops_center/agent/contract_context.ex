defmodule OpsCenter.Agent.ContractContext do
  @moduledoc """
  Formats the non-negotiable OpsCenter operating contract for agent prompts.

  Recollect memory can be relevant, stale, or absent. This context is different:
  it is direct prompt authority from the manifest and playbook, and must appear
  before live state or retrieved memories.
  """

  @manifest "docs/manifest.md"
  @playbook_readme "docs/playbook/README.md"
  @hard_rules "docs/playbook/01-hard-rules.md"

  @context_docs %{
    self_healing: "docs/playbook/03-self-healing.md",
    monitoring: "docs/playbook/05-monitoring.md",
    log_analysis: "docs/playbook/09-log-analysis.md",
    security: "docs/playbook/02-security.md"
  }

  @all_doc_paths [@manifest, @playbook_readme, @hard_rules] ++ Map.values(@context_docs)

  for path <- @all_doc_paths do
    @external_resource Path.expand(path)
  end

  @compiled_docs Map.new(@all_doc_paths, fn path ->
                   case File.read(Path.expand(path)) do
                     {:ok, content} ->
                       hash =
                         :sha256
                         |> :crypto.hash(content)
                         |> Base.encode16(case: :lower)

                       {path, {:ok, %{path: path, content: content, hash: hash}}}

                     _ ->
                       {path, {:missing, path}}
                   end
                 end)

  @compact_rules [
    {"Authority order", "`docs/manifest.md` wins over playbook, runbooks, docs, memory, and inference.",
     [@manifest, @playbook_readme]},
    {"Declarative desired state",
     "Webhooks, builds, operators, and agents write facts; the reconciler mutates runtime infrastructure.", [@manifest]},
    {"Reconciler boundary",
     "The agent must not SSH-and-patch, deploy manually, or bypass existing idempotent primitives.",
     [@manifest, @hard_rules]},
    {"Visibility before action",
     "Anything an operator may override must appear on `/drift` or in a typed audit row before automation touches it.",
     [@manifest, @hard_rules]},
    {"No firefighting",
     "Fix the automation or source of truth, not the symptom. Manual host edits (umount, sed on env files, iptables, haproxy reload, rmdir) are refused outright — propose the automation/desired-state fix. The approval gate is NOT a path to execute a refused firefight.",
     [@hard_rules]},
    {"No reconciler override primitive",
     "There is no force-state / force-transition / override call. Convergence happens only by writing facts (set desired_version, set paused); never propose forcing a swap phase or mutating reconciler state directly.",
     [@manifest]},
    {"No manual deploys",
     "Production code enters via GitHub webhook -> build -> reconciler convergence; do not scp releases or run host builds.",
     [@hard_rules]},
    {"Secrets never enter memory",
     "Never store credentials, tokens, passwords, private keys, or decrypted secret values in logs, prompts, or Recollect.",
     [@hard_rules]},
    {"Approval gate",
     "Destructive, hard-to-reverse, shared-state, or externally visible actions require explicit operator approval.",
     [@hard_rules]}
  ]

  @doc "Build compact contract context for routine agent chat prompts."
  def for_chat(user_query \\ nil) do
    build(:compact, context: infer_context(user_query))
  end

  @doc "Build contract context for a log-analysis finding prompt."
  def for_log_finding do
    build(:compact, context: :log_analysis)
  end

  @doc "Build contract context."
  def build(mode \\ :compact, opts \\ []) do
    context = Keyword.get(opts, :context)
    base_paths = Keyword.get(opts, :base_paths, [@manifest, @playbook_readme, @hard_rules])

    docs =
      base_paths
      |> Kernel.++(context_paths(context))
      |> Enum.uniq()

    loaded_docs = Enum.map(docs, &load_doc/1)

    [
      "## OpsCenter Hard Contract",
      source_status_section(loaded_docs),
      compact_rules_section(),
      context_section(context),
      maybe_full_sources(mode, loaded_docs)
    ]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n\n")
  end

  defp infer_context(nil), do: nil

  defp infer_context(query) when is_binary(query) do
    query = String.downcase(query)

    cond do
      query =~ "log" or query =~ "finding" or query =~ "error" -> :log_analysis
      query =~ "alert" or query =~ "slo" or query =~ "page" -> :monitoring
      query =~ "security" or query =~ "ssh" or query =~ "firewall" -> :security
      query =~ "self-heal" or query =~ "remediation" or query =~ "reboot" -> :self_healing
      true -> nil
    end
  end

  defp context_paths(nil), do: []

  defp context_paths(context) do
    @context_docs
    |> Map.get(context)
    |> List.wrap()
  end

  defp source_status_section(loaded_docs) do
    loaded =
      loaded_docs
      |> Enum.filter(&match?({:ok, _}, &1))
      |> Enum.map_join("\n", fn {:ok, %{path: path, hash: hash}} ->
        "- Loaded `#{path}` (sha256: #{String.slice(hash, 0, 12)})"
      end)

    missing =
      loaded_docs
      |> Enum.filter(&match?({:missing, _}, &1))
      |> Enum.map_join("\n", fn {:missing, path} ->
        "- WARNING: missing contract source `#{path}`; continue conservatively and say this source was unavailable."
      end)

    [loaded, missing]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n")
  end

  defp compact_rules_section do
    rules =
      Enum.map_join(@compact_rules, "\n", fn {label, rule, sources} ->
        source_list = Enum.map_join(sources, ", ", &"`#{&1}`")
        "- #{label}: #{rule} Sources: #{source_list}."
      end)

    "### Non-Negotiable Rules\n#{rules}"
  end

  defp context_section(nil), do: nil

  defp context_section(:log_analysis) do
    """
    ### Log-Finding Context
    Log findings are diagnostic records, not permission to mutate infrastructure.
    Preserve evidence, cite the rule/runbook path, and propose fixes through code,
    Ansible, desired-state facts, or typed action proposals. Source:
    `docs/playbook/09-log-analysis.md`.
    """
  end

  defp context_section(:monitoring) do
    """
    ### Monitoring Context
    Alerts must be visible, coupled to runbooks, and handled with operator
    override preserved. Acknowledge/silence/resolve actions require policy and
    audit visibility. Source: `docs/playbook/05-monitoring.md`.
    """
  end

  defp context_section(:security) do
    """
    ### Security Context
    Security events are detection-first. Do not inspect, print, or store secrets.
    Host access is for observation unless an operator approves a specific action.
    Source: `docs/playbook/02-security.md`.
    """
  end

  defp context_section(:self_healing) do
    """
    ### Self-Healing Context
    A fix is self-healing only when it is reboot-safe and declared in durable
    source of truth. Do not replace that with a manual command sequence. Source:
    `docs/playbook/03-self-healing.md`.
    """
  end

  defp maybe_full_sources(:full, loaded_docs) do
    loaded_docs
    |> Enum.filter(&match?({:ok, _}, &1))
    |> Enum.map_join("\n\n", fn {:ok, %{path: path, content: content}} ->
      "### Source: #{path}\n" <> String.slice(content, 0, 6_000)
    end)
  end

  defp maybe_full_sources(_mode, _loaded_docs), do: nil

  defp load_doc(path) do
    Map.get(@compiled_docs, path, {:missing, path})
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
