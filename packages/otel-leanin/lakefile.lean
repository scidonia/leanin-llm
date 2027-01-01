import Lake
open System Lake DSL

/-!
The optional `otel-leanin` package: an OpenTelemetry adapter for the root `Llm` lifecycle hook
surface over the pinned `leanin-otel-api` `v0.4.0` package.

The library `LlmOtel` is the default target and depends on the repository's root `Llm` core and
the `leanin-otel-api` package from `leanin-otel` `v0.4.0`. Check executables are non-default
targets built by name. Neither the root package nor the client and gateway packages depend on
this package.
-/

package «otel-leanin» where
  version := v!"0.1.0"
  description := "An optional OpenTelemetry adapter for the leanin-llm lifecycle hook surface."
  keywords := #["llm", "inference", "telemetry", "opentelemetry", "otel", "lean4"]
  license := "Apache-2.0"
  fixedToolchain := true
  precompileImports := true
  leanOptions := #[⟨`warningAsError, true⟩]

/-- The repository's pure core package, by path; it owns the lifecycle hook surface. -/
require «leanin-llm» from "../.."

/-- The OpenTelemetry API package, pinned to the `v0.4.0` release tag at `packages/api`. -/
require «leanin-otel-api» from git "https://github.com/scidonia/leanin-otel.git"@"v0.4.0" / "packages/api"

/-- LeanIn, pinned to the exact revision `leanin-otel-api` `v0.4.0` materializes, so the API
package's `Otel.LeanIn` modules elaborate against one runtime revision. -/
require leanin from git "https://github.com/scidonia/leanin"@"02b5feb520ee03e2a33eef7cb38591c84be6e70a"

/-- The adapter library. Its root module is `LlmOtel`; modules under `LlmOtel/` join this
target through the submodule glob. -/
@[default_target]
lean_lib LlmOtel where
  globs := #[.one `LlmOtel, .submodules `LlmOtel]

/-- The behavior check executable. It is not a default target, so a plain library build does
not require its check sources. `supportInterpreter` loads the native implementation of the
LeanIn `@[extern]`-backed declarations the `Otel.LeanIn` modules import. -/
lean_exe «otel-check» where
  root := `OtelCheck
  srcDir := "check"
  supportInterpreter := true
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]

/-- The compiler-resolved import-closure and manifest check: it resolves every library and check
module with `Lean.importModules`, asserts the pinned `leanin-otel-api` materialization and the
package closure, and checks that the root, client and gateway packages carry no OTel module or
requirement. Not a default target and not imported by the library. -/
lean_exe «otel-import-closure-check» where
  root := `ImportClosureCheck
  srcDir := "check"
  supportInterpreter := true
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
