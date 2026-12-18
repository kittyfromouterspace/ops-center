#!/usr/bin/env bash
#
# setup.sh — onboard a collaborator (or their Claude Code agent) onto the
# ops_center planning store.
#
# Registers the ops_center MCP server in Claude Code and installs the
# `ops-planning` skill into ~/.claude/skills/. After this + a Claude Code
# restart, the agent can read (and, with an admin key, write) the shared
# backlog/incidents over MCP — no checkout of ops_center required.
#
# This bundle (setup.sh + SKILL.md + ONBOARDING.md) can be copied into your
# project repos so their collaborators can self-onboard without access to
# ops_center.
#
# Usage:
#   ./setup.sh                              # prompts for the API key
#   OPS_API_KEY=opscenter_... ./setup.sh
#   ./setup.sh --url https://ops-center.example.com/mcp --scope user
#
set -euo pipefail

MCP_URL="${OPS_MCP_URL:-https://ops-center.example.com/mcp}"
MCP_NAME="${OPS_MCP_NAME:-ops-center}"
SCOPE="${OPS_MCP_SCOPE:-user}"   # user | project | local
SKILL_DIR="${HOME}/.claude/skills/ops-planning"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

while [ $# -gt 0 ]; do
  case "$1" in
    --url) MCP_URL="$2"; shift 2 ;;
    --name) MCP_NAME="$2"; shift 2 ;;
    --scope) SCOPE="$2"; shift 2 ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# --- API key ---------------------------------------------------------------
KEY="${OPS_API_KEY:-}"
if [ -z "$KEY" ]; then
  printf "ops_center API key (from your ops_center admin): "
  read -rs KEY
  printf "\n"
fi
if [ -z "$KEY" ]; then
  echo "No API key provided — aborting." >&2
  exit 1
fi

# --- register the MCP server ----------------------------------------------
if command -v claude >/dev/null 2>&1; then
  echo "→ Registering MCP server '${MCP_NAME}' (${SCOPE} scope) → ${MCP_URL}"
  claude mcp remove "${MCP_NAME}" >/dev/null 2>&1 || true   # idempotent re-run
  claude mcp add "${MCP_NAME}" \
    --scope "${SCOPE}" \
    --transport http \
    "${MCP_URL}" \
    --header "Authorization: Bearer ${KEY}"
  echo "  registered."
else
  echo "! 'claude' CLI not found. Add this to your MCP config (.mcp.json) manually:"
  cat <<JSON
{
  "mcpServers": {
    "${MCP_NAME}": {
      "type": "http",
      "url": "${MCP_URL}",
      "headers": { "Authorization": "Bearer ${KEY}" }
    }
  }
}
JSON
fi

# --- install the skill -----------------------------------------------------
mkdir -p "${SKILL_DIR}"
if [ -f "${SCRIPT_DIR}/SKILL.md" ]; then
  cp "${SCRIPT_DIR}/SKILL.md" "${SKILL_DIR}/SKILL.md"
  echo "→ Installed ops-planning skill → ${SKILL_DIR}/SKILL.md"
else
  echo "! SKILL.md not found next to this script — skill not installed." >&2
  echo "  Get the bundle from any repo's tools/ops-planning/ and re-run." >&2
fi

echo
echo "✓ Done. Restart Claude Code, then try: \"list the ops_center backlog\"."
echo "  Read access works with any key; filing/shipping needs an admin key."
