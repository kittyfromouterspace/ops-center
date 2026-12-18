defmodule OpsCenter.Domain.Project.McpConfig do
  @moduledoc """
  B-2018 — `Project.config` as an agent may see it: every secret-shaped value
  replaced by a redaction marker (`OpsCenter.Domain.SecretShape`).

  The Project MCP tools return this calculation INSTEAD of the raw `config`
  attribute, so a secret misfiled into Tier-3 config never reaches a
  transcript.
  """
  use Ash.Resource.Calculation

  alias OpsCenter.Domain.SecretShape

  @impl true
  @spec load(Ash.Query.t(), keyword(), map()) :: [atom()]
  def load(_query, _opts, _context), do: [:config]

  @impl true
  @spec calculate([Ash.Resource.record()], keyword(), map()) :: [map()]
  def calculate(records, _opts, _context) do
    Enum.map(records, &SecretShape.redact_config(&1.config))
  end
end
