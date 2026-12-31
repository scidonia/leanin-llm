#!/usr/bin/env bash
# Build the root `Llm` library and run the core checks.
#
# With no arguments, runs every `tests/core/scenarios/*.lean` and
# `tests/core/contracts/*.lean` in lexical order; with arguments, runs exactly the given
# check files (resolved against the invocation directory, then the repository root).
# Every check runs through `lake env lean --run` and must exit zero.
#
# The documented invocations hold `/tmp/maren-heavy-build.lock` in the outer shell (for
# example `flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash
# tests/core/run.sh'`), so this script does not acquire that non-reentrant lock itself.
set -euo pipefail
export LC_ALL=C

invocation_dir="$PWD"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
area=core

cd -- "$repo_root"

if ! lake build; then
  printf 'FAIL %s: lake build\n' "$area" >&2
  exit 1
fi

checks=()
if (( $# > 0 )); then
  for arg in "$@"; do
    if [[ "$arg" = /* ]]; then
      candidate="$arg"
    elif [[ -f "$invocation_dir/$arg" ]]; then
      candidate="$invocation_dir/$arg"
    else
      candidate="$repo_root/$arg"
    fi
    if [[ ! -f "$candidate" ]]; then
      printf 'FAIL %s: missing check: %s\n' "$area" "$arg" >&2
      exit 1
    fi
    checks+=("$(cd -- "$(dirname -- "$candidate")" && pwd -P)/$(basename -- "$candidate")")
  done
else
  shopt -s nullglob
  for file in "$script_dir"/scenarios/*.lean "$script_dir"/contracts/*.lean; do
    checks+=("$file")
  done
  shopt -u nullglob
fi

for check in ${checks[@]+"${checks[@]}"}; do
  if ! lake env lean --run "$check"; then
    printf 'FAIL %s: %s\n' "$area" "$check" >&2
    exit 1
  fi
done

printf 'PASS %s\n' "$area"
