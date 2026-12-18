#!/usr/bin/env bash
# B-2722 (H10): unit render test for the nftables zone model.
#
# Renders roles/nftables/templates/nftables.conf.j2 on a live host (with facts
# and the role's var space, exactly like the site play) and asserts:
#   1. the render passes `nft -c`,
#   2. it is BYTE-IDENTICAL to the deployed /etc/nftables.conf,
#   3. when a reference render is given, it is byte-identical to that too.
# Any zone-model refactor that must not change the ruleset is proven here
# instead of eyeballed.
#
# Usage: scripts/render-nftables-check.sh <inventory-host> [reference-render-path]
#   reference: e.g. /tmp/nftables-pre-b2722.conf (a render captured before a
#   refactor; see playbooks/render-nftables.yml)
set -euo pipefail

host="${1:?usage: render-nftables-check.sh <inventory-host> [reference-render-path]}"
ref="${2:-}"

extra=()
[[ -n "$ref" ]] && extra+=("-e" "nft_compare_to=$ref")

cd "$(dirname "$0")/.."
exec ansible-playbook playbooks/render-nftables.yml -e "nft_render_host=$host" "${extra[@]}"
