#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir/../../packages/handoff-experiment"

lake build handoff-experiment-check
lake exe handoff-experiment-check "$script_dir/peer-reset.bun.js"
