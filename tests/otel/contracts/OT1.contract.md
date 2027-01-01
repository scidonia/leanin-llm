# OT1 — The otel-leanin package builds its check executables, pins leanin-otel-api v0.4.0, and proves the compiler-resolved closure

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface over the pinned `leanin-otel-api` `v0.4.0` package. `tests/otel/run.sh
closure` builds the package check executables `otel-check` and `otel-import-closure-check` by
name through Lake, runs `otel-import-closure-check`, and runs the existing client and gateway
closure checks; the check prints `PASS`/`FAIL` lines and exits nonzero on any failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh closure
```

### OT1 — The package builds its check executables, pins leanin-otel-api v0.4.0, and proves the compiler-resolved closure

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `closure` scenario of `tests/otel/run.sh`; the suite builds the package check
executables `otel-check` and `otel-import-closure-check` by name through Lake under
`packages/otel-leanin`, runs `otel-import-closure-check` and the existing client and gateway
closure checks, and exits nonzero on any failed assertion.

**Boundary.** The repository-root command `tests/otel/run.sh closure` and its exit status and
report, over the committed package and check artifacts it builds and inspects:
`packages/otel-leanin/lakefile.lean`, `packages/otel-leanin/lake-manifest.json`,
`packages/otel-leanin/lean-toolchain`, `packages/otel-leanin/LlmOtel.lean`,
`packages/otel-leanin/LlmOtel/Config.lean`, `packages/otel-leanin/check/OtelCheck.lean`,
`packages/otel-leanin/check/ImportClosureCheck.lean`, and `tests/otel/run.sh`. The check
enumerates every Lean module under `LlmOtel/` and `check/`, resolves them with
`Lean.importModules`, parses `packages/otel-leanin/lake-manifest.json` as JSON, reads
`packages/otel-leanin/lakefile.lean`, and runs positive/negative detector controls. No network,
collector, model, or clock is reached.

**Given.** The package and test harness exist in the repository, with the `LlmOtel` library module
family, the `check/` sources, the committed package manifest materializing the pinned
`leanin-otel-api` `v0.4.0` package, the root `Llm` core with its `Llm/Instrumentation.lean`
hook surface, and the existing `packages/client-leanin` and `packages/gateway-leanin` packages
and `tests/client` and `tests/gateway` suites. No fixture file is added; the committed package
and check files are the scenario inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh closure`.

**Then.** The command exits 0; it builds both check executables (`otel-check` and
`otel-import-closure-check`) under the package and runs `otel-import-closure-check`; its stdout
contains each of these exact lines:

- `PASS the package manifest pins leanin-otel-api v0.4.0 at tag/subdir packages/api`
- `PASS the package manifest materializes the root Llm package by path ../..`
- `PASS the package manifest materializes leanin at revision 02b5feb5`
- `PASS the package manifest lists no dependency beyond leanin-otel-api, leanin and the root package`
- `PASS the package lakefile carries the exact leanin-otel-api v0.4.0 git/subdir requirement`
- `PASS the transitive closure contains LlmOtel, Llm, the H1 hook surface and Otel/Otel.LeanIn modules`
- `PASS the OTel module detector fires on package/API modules and not on root/client/gateway controls`
- `PASS the OTel import-line detector fires on OTel imports and not on root/client/gateway imports or comments`
- `PASS the OTel require-line detector fires on an OTel requirement and not on the root path requirement`
- `PASS the OTel package-entry detector fires on OTel manifest entries and not on the root path entry`
- `PASS module discovery includes the package root, library module and both check modules`
- a line beginning with `PASS the compiler resolved all ` (the trailing module count is not asserted)
- `otel-leanin import closure check: all assertions passed`
- `PASS closure`

The last non-empty stdout line is exactly `PASS otel`, and neither stdout nor stderr contains a
line beginning with `FAIL`. The scenario report carries these relational bindings:

1. **Manifest pin relation.** The `«leanin-otel-api»` entry parsed from
   `packages/otel-leanin/lake-manifest.json` is a `git` package at
   `https://github.com/scidonia/leanin-otel.git`, `inputRev = "v0.4.0"`,
   `subDir = "packages/api"`, `inherited = false`, and the package `lakefile.lean` contains the
   exact requirement line `require «leanin-otel-api» from git "https://github.com/scidonia/leanin-otel.git"@"v0.4.0" / "packages/api"`;
   the two operands (declared requirement and materialized manifest entry) are both bound by
   the same check assertion, whose report line names package, tag and subdirectory together.
1. **Closure relation.** The compiler-resolved module closure over every discovered library and
   check module contains every discovered module plus `LlmOtel`, `LlmOtel.Config`, `Llm`,
   `Llm.Instrumentation`, `Otel`, `Otel.Tracer`, `Otel.Span`, `Otel.Log`, `Otel.Metrics`,
   `Otel.Queue`, `Otel.LeanIn`; the report line names that required closure list.
1. **Dependency relation.** The manifest lists no package beyond `«leanin-otel-api»`, `leanin`,
   `«leanin-llm»`, `«leanin-core»`; the exact package lakefile require line is present; and the
   root path requirement materializes at `../..`.

Only the exit status, these stable exact lines (with the discovered-module count left open),
`PASS closure`, final `PASS otel`, and the absence of `FAIL` lines are asserted; the discovered
module count, the number of PASS lines, build-log wording and check binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that the
package elaborates with its pinned `leanin-otel-api` `v0.4.0` materialization, that the
compiler resolves every discovered module into the required closure over the root `Llm` hook
surface and `Otel` API.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package, its `LlmOtel` module family, its check executables, and `tests/otel/run.sh`
are absent under any name at that revision.
