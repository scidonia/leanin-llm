#!/usr/bin/env bash
# Run the root build and every test area under `tests/`.
#
# The documented invocation wraps this script in the shared heavy-build lock:
#   flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash tests/gate/run.sh'
# Because flock is not re-entrant, this script must not take that lock again; the outer
# invocation already holds it for the root build and every area it runs. A direct
# `bash tests/gate/run.sh` inside `nix develop` works without any lock as well.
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
