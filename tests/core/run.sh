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

opaque_dir="$script_dir/opaque"
if [[ -f "$opaque_dir/positive-control.lean" ]]; then
  if ! positive_output="$(lake env lean --run "$opaque_dir/positive-control.lean")"; then
    printf 'FAIL %s: opaque positive control: %s\n' "$area" \
      "$opaque_dir/positive-control.lean" >&2
    exit 1
  fi
  if [[ "$positive_output" != "opaque-ok" ]]; then
    printf 'FAIL %s: opaque positive control marker: expected opaque-ok, got %s\n' \
      "$area" "$positive_output" >&2
    exit 1
  fi
fi

if [[ -d "$opaque_dir/negative" ]]; then
  shopt -s nullglob
  negative_probes=("$opaque_dir"/negative/*.lean)
  shopt -u nullglob
  for probe in ${negative_probes[@]+"${negative_probes[@]}"}; do
    set +e
    diagnostic="$(lake env lean "$probe" 2>&1)"
    probe_status=$?
    set -e
    if [[ "$probe_status" -eq 0 ]]; then
      printf 'FAIL %s: opaque negative probe compiled: %s\n' "$area" "$probe" >&2
      exit 1
    fi
    if [[ -z "$diagnostic" ]]; then
      printf 'FAIL %s: opaque negative probe produced no diagnostic: %s\n' \
        "$area" "$probe" >&2
      exit 1
    fi
    if grep -qi 'unknown module' <<<"$diagnostic"; then
      printf 'FAIL %s: opaque negative probe reported unknown module: %s\n' \
        "$area" "$probe" >&2
      exit 1
    fi
    for root in 'Unknown identifier `Llm.Request`' 'Unknown identifier `Llm.DeepSeek`' \
        'Unknown identifier `Llm.Deployment`' 'Unknown identifier `Llm`'; do
      if grep -Fq -- "$root" <<<"$diagnostic"; then
        printf 'FAIL %s: opaque negative probe reported %s: %s\n' \
          "$area" "$root" "$probe" >&2
        exit 1
      fi
    done
    expected="$(sed -n 's/^-- *expect: *//p' "$probe" | head -n 1)"
    if [[ -n "$expected" ]] && ! grep -Fq -- "$expected" <<<"$diagnostic"; then
      printf 'FAIL %s: opaque negative probe %s did not name expected construct %s\n' \
        "$area" "$probe" "$expected" >&2
      exit 1
    fi
  done
fi

printf 'PASS %s\n' "$area"
