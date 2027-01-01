#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir/../../packages/handoff-experiment"

lake build handoff-experiment-check handoff-wire-check
lake exe handoff-experiment-check "$script_dir/peer-reset.bun.js"
lake exe handoff-wire-check
lake build handoff-overlap-check
lake exe handoff-overlap-check "$script_dir/peer-overlap.bun.js"
