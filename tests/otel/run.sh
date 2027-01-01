#!/usr/bin/env bash
# OTel adapter suite: package build, import-closure/manifest check, config check, span scenarios
# and isolation.
#
# Invoked from the repository root inside the pinned dev shell:
#   nix develop "path:$PWD" -c bash tests/otel/run.sh [scenario ...]
#
# With no arguments it runs every scenario. Scenarios:
#   config      run the `otel-check` config validation scenario
#   spans       run the `otel-check` live ingress/attempt span, handle correlation, parent/child
#               context, duplicate/unknown handle and concurrent isolation scenario
#   http-spans  run the `otel-check` HTTP-span deduplication scenario
#   terminal-usage    run the terminal observation counters, log record, usage role and queue
#                     emission scenario
#   terminal-labels   run the configured model-label and raw-model omission scenario
#   terminal-privacy  run the privacy canary absence and affirmative-control scenario
#   terminal-truncation  run the truncation and limit-breach terminal-facts scenario
#   queue-pressure    run the bounded queue capacity overflow, shutdown drop, flush, idempotent
#                     shutdown and contained worker-error accounting scenario
#   containment       run the throwing tracer, span, logger, meter and enqueue-drop containment
#                     scenario
#   inference-path    run the no sink-writer-on-inference-path and no exporter/collector/HTTP
#                     dependency scenario
#   closure     build the package targets by name, run `otel-import-closure-check`, and run the
#               existing client and gateway closure checks for core/client/gateway isolation.
set -euo pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
pkg_dir="$repo_root/packages/otel-leanin"

tmp_dir="$(mktemp -d)"
cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

all_scenarios=(config spans http-spans terminal-usage terminal-labels terminal-privacy terminal-truncation queue-pressure containment inference-path closure)
if [[ $# -eq 0 ]]; then
  scenarios=("${all_scenarios[@]}")
else
  scenarios=("$@")
fi

needs_check=no
needs_closure=no
for scenario in "${scenarios[@]}"; do
  case "$scenario" in
    config|spans|http-spans|terminal-usage|terminal-labels|terminal-privacy|terminal-truncation|queue-pressure|containment|inference-path) needs_check=yes ;;
    closure) needs_closure=yes ;;
    *)
      printf 'FAIL %s: unknown scenario\n' "$scenario" >&2
      exit 2
      ;;
  esac
done

# Build the package check targets by name through the dev shell's Lake.
if [[ "$needs_check" == yes || "$needs_closure" == yes ]]; then
  if ! (cd "$pkg_dir" && lake build otel-check otel-import-closure-check); then
    printf 'FAIL otel: package build failed\n' >&2
    exit 1
  fi
fi

for scenario in "${scenarios[@]}"; do
  case "$scenario" in
    config|spans|http-spans|terminal-usage|terminal-labels|terminal-privacy|terminal-truncation|queue-pressure|containment|inference-path)
      if ! (cd "$pkg_dir" && lake exe otel-check "$scenario") >"$tmp_dir/$scenario.out" 2>"$tmp_dir/$scenario.err"; then
        cat "$tmp_dir/$scenario.out" || true
        cat "$tmp_dir/$scenario.err" >&2 || true
        printf 'FAIL %s: otel-check failed\n' "$scenario" >&2
        exit 1
      fi
      cat "$tmp_dir/$scenario.out"
      if grep -q '^FAIL' "$tmp_dir/$scenario.out"; then
        printf 'FAIL %s: reported assertion failure\n' "$scenario" >&2
        exit 1
      fi
      printf 'PASS %s\n' "$scenario"
      ;;
    closure)
      if ! (cd "$pkg_dir" && lake exe otel-import-closure-check); then
        printf 'FAIL closure: otel import closure check failed\n' >&2
        exit 1
      fi
      # The client closure check imports every discovered library and check module from its own
      # build output, so the client check target is built first when only closure is selected.
      if ! (cd "$repo_root/packages/client-leanin" && lake build client-check); then
        printf 'FAIL closure: client-leanin check build failed\n' >&2
        exit 1
      fi
      if ! bash "$repo_root/tests/client/run.sh" closure; then
        printf 'FAIL closure: client-leanin closure check failed\n' >&2
        exit 1
      fi
      if ! bash "$repo_root/tests/gateway/run.sh" closure; then
        printf 'FAIL closure: gateway-leanin closure check failed\n' >&2
        exit 1
      fi
      printf 'PASS closure\n'
      ;;
  esac
done

printf 'PASS otel\n'
