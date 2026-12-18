defmodule OpsCenter.Domain.SecretShape do
  @moduledoc """
  B-389 / B-2018 — is a config key/value "secret-shaped"?

  Tier-3 `Project.config` is plaintext behaviour/roles/toggles ONLY. A value is
  secret-shaped if its KEY reads as a secret, or its VALUE looks like a
  credential (PEM block, credentialed URL, webhook URL with its token, JWT,
  high-entropy token).

  Two callers, one rule:

    * `set_config_key` REFUSES a secret-shaped value (→ `set_secret`).
    * Every surface that renders Tier-3 config to an agent (`get_env`, the
      Project MCP tools via `Project.mcp_config`) REDACTS secret-shaped values,
      so a secret that was misfiled into config before the guard existed still
      never reaches a transcript (B-2018: `webhook_secret` sat in blog/third_app
      config and came back through `list_projects`).
  """

  @secret_key_re ~r/(^|_)(PASSWORD|PASSWD|SECRET|TOKEN|CREDENTIALS?|SALT|API[_]?KEY|SECRET[_]?KEY|ACCESS[_]?KEY|PRIVATE[_]?KEY|SIGNING[_]?SALT|DSN|DATABASE_URL)(_|$)/i

  @typedoc "`false` (safe) or why the value is secret-shaped."
  @type verdict :: false | {:key | :value, binary()}

  @doc """
  `false` when `key`/`value` is safe plaintext, else `{:key | :value, detail}`.
  Non-binary values are inspected as strings.
  """
  @spec secret_shaped(binary() | atom(), term()) :: verdict()
  def secret_shaped(key, value) do
    key = to_string(key)
    value = if is_binary(value), do: value, else: inspect(value)

    cond do
      Regex.match?(@secret_key_re, key) -> {:key, "name reads as a secret"}
      String.contains?(value, "-----BEGIN ") -> {:value, "PEM / private-key block"}
      Regex.match?(~r{://[^/@\s:]+:[^/@\s]+@}, value) -> {:value, "URL with embedded credentials"}
      webhook_url?(value) -> {:value, "webhook URL (the path carries its token)"}
      jwt?(value) -> {:value, "JWT"}
      high_entropy_token?(value) -> {:value, "high-entropy token"}
      true -> false
    end
  end

  @doc """
  The config map with every secret-shaped value replaced by a redaction
  marker naming the reason. Keys are kept so the reader still sees the binding
  exists. `nil` → `%{}`.
  """
  @spec redact_config(map() | nil) :: map()
  def redact_config(nil), do: %{}

  def redact_config(config) when is_map(config) do
    Map.new(config, fn {k, v} ->
      case secret_shaped(k, v) do
        false -> {k, v}
        {_, detail} -> {k, redaction(detail)}
      end
    end)
  end

  @doc "The marker a redacted value is replaced with."
  @spec redaction(binary()) :: binary()
  def redaction(detail), do: "<redacted: #{detail} — secrets belong in Tier 2, use set_secret>"

  # Discord/Slack/GitHub-style webhook URLs embed the credential in the path.
  defp webhook_url?(value), do: Regex.match?(~r{^https?://\S+/webhooks?/\S+}i, value)

  defp jwt?(value), do: Regex.match?(~r/^[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}$/, value)

  # ≥24 chars, base64/hex charset, with BOTH letters and digits → key/token-like.
  defp high_entropy_token?(value) do
    String.length(value) >= 24 and
      Regex.match?(~r{^[A-Za-z0-9+/=_-]+$}, value) and
      Regex.match?(~r/[A-Za-z]/, value) and Regex.match?(~r/[0-9]/, value)
  end
end
