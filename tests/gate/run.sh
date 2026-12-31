#!/usr/bin/env bash
# Run the root build and every test area under `tests/`.
#
# Builds the root library once, then runs each discovered `tests/*/run.sh` area except the
# gate itself. Invoke it through the dev shell from a repository root:
#   nix develop "path:$PWD" -c bash tests/gate/run.sh
set -euo pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"

cd -- "$repo_root"

if ! lake build; then
  printf 'gate: root build failed\n' >&2
  exit 1
fi

shopt -s nullglob
areas=("$repo_root"/tests/*/run.sh)
shopt -u nullglob

for run in "${areas[@]}"; do
  area="$(basename -- "$(dirname -- "$run")")"
  if [[ "$area" == gate ]]; then
    continue
  fi
  if ! bash "$run"; then
    printf 'gate: failing area: %s\n' "$area" >&2
    exit 1
  fi
done

printf 'PASS gate\n'
