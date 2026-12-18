defmodule OpsCenter.Agent.ProposalRefs do
  @moduledoc """
  B-2457: the alert / log-finding a proposal names must exist when it is
  AUTHORED, not when a human has already approved it.

  To 2026-11-02, 16 approved proposals failed at dispatch on the id alone
  (`acknowledge_alert`: 6 `InvalidArgument :id`, 4 `NotFound`;
  `attach_log_finding_diagnosis`: 5 `InvalidArgument :id`, 1 missing). The
  agent's shapes:

    * an 8-char prefix (`92c65270`), the way digests print ids;
    * a real prefix with an invented tail (`f828c753-bda9-…` for
      `f828c753-9946-…`) or a truncated last group;
    * a ticket number or a slug where a finding id belongs (`B-2022`,
      `sre/evaluate-rule-sre-timeouts`).

  `resolve/2` runs after the required-args check and either returns the
  args with the reference made exact, or an error the agent can act on:

    * a full UUID must name an existing row; for an acknowledgement the alert
      must not be resolved (there is nothing left to ack);
    * a hex prefix (>= 6 chars) — or the first 8 chars of a UUID that does not
      exist — is expanded when exactly ONE open row starts with it; several or
      none is an error listing the candidates;
    * a finding reference that is not hex is matched against the open
      findings' `scope_key`, again only when exactly one matches.

  Never raises: a lookup that crashes leaves the args unchanged, so this
  check can only ever refuse what the dispatcher would also refuse.
  """

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.LogFinding

  require Ash.Query

  @alert_tools ~w(acknowledge_alert extend_alert_ack)
  @finding_tools ~w(attach_log_finding_diagnosis)
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @hex_prefix ~r/\A[0-9a-f]{6}[0-9a-f-]{0,30}\z/
  @max_listed 5

  @spec resolve(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def resolve(tool_name, %{} = args) when tool_name in @alert_tools,
    do: resolve_ref(args, "alert_id", &alert_lookup/1, "alert", "active_alerts")

  def resolve(tool_name, %{} = args) when tool_name in @finding_tools,
    do: resolve_ref(args, "finding_id", &finding_lookup/1, "log finding", "the open log findings")

  def resolve(_tool_name, args), do: {:ok, args}

  defp resolve_ref(args, key, lookup, noun, source) do
    case Map.get(args, key) do
      ref when is_binary(ref) and ref != "" ->
        case lookup.(String.trim(ref)) do
          {:ok, id} ->
            {:ok, Map.put(args, key, id)}

          {:error, why} ->
            {:error, "#{key} #{inspect(ref)}: #{why}. Use the #{noun}'s full id from #{source}."}

          :unknown ->
            {:ok, args}
        end

      _ ->
        # Absent or blank: the required-args check owns that error.
        {:ok, args}
    end
  rescue
    _ -> {:ok, args}
  end

  # --- alerts ---------------------------------------------------------------

  defp alert_lookup(ref) do
    ref = String.downcase(ref)

    cond do
      Regex.match?(@uuid, ref) ->
        case Alert.get(ref, authorize?: false) do
          {:ok, %{status: :resolved}} ->
            {:error, "that alert is already resolved — nothing to act on"}

          {:ok, alert} ->
            {:ok, alert.id}

          _ ->
            by_prefix(open_alerts_with_prefix(String.slice(ref, 0, 8)), "no alert has that id")
        end

      Regex.match?(@hex_prefix, ref) ->
        by_prefix(open_alerts_with_prefix(ref), "no open alert's id starts with it")

      true ->
        {:error, "not an alert id"}
    end
  end

  defp open_alerts_with_prefix(prefix) do
    pattern = escape_like(prefix) <> "%"

    Alert
    |> Ash.Query.filter(status != :resolved and fragment("?::text LIKE ?", id, ^pattern))
    |> Ash.Query.limit(@max_listed + 1)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.id, "#{&1.alert_type} on #{&1.service_name}"})
  end

  # --- log findings ---------------------------------------------------------

  defp finding_lookup(ref) do
    down = String.downcase(ref)

    cond do
      Regex.match?(@uuid, down) ->
        case LogFinding.get(down, authorize?: false) do
          {:ok, finding} ->
            {:ok, finding.id}

          _ ->
            by_prefix(
              open_findings(prefix: String.slice(down, 0, 8)),
              "no log finding has that id"
            )
        end

      Regex.match?(@hex_prefix, down) ->
        by_prefix(open_findings(prefix: down), "no open log finding's id starts with it")

      true ->
        by_prefix(
          open_findings(scope_key: ref),
          "not a log finding id, and no open finding has that scope_key"
        )
    end
  end

  defp open_findings(opts) do
    query = Ash.Query.filter(LogFinding, status in [:new, :acknowledged])

    query =
      case opts do
        [prefix: prefix] ->
          pattern = escape_like(prefix) <> "%"
          Ash.Query.filter(query, fragment("?::text LIKE ?", id, ^pattern))

        [scope_key: key] ->
          Ash.Query.filter(query, scope_key == ^key)
      end

    query
    |> Ash.Query.limit(@max_listed + 1)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.id, "#{&1.rule_name} #{&1.scope_key}"})
  end

  # --- shared ---------------------------------------------------------------

  defp by_prefix([{id, _}], _none), do: {:ok, id}
  defp by_prefix([], none), do: {:error, none}

  defp by_prefix(candidates, _none) do
    listed =
      candidates
      |> Enum.take(@max_listed)
      |> Enum.map_join("; ", fn {id, what} -> "#{id} (#{what})" end)

    {:error, "ambiguous — it matches #{length(candidates)}: #{listed}"}
  end

  defp escape_like(s), do: s |> String.replace("\\", "\\\\") |> String.replace("%", "\\%") |> String.replace("_", "\\_")
end
