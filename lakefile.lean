import Lake
open System Lake DSL

/-!
The root `leanin-llm` package: a dependency-free core for provider-native inference exchanges.
Its modules hold the provider-neutral exchange model, provider and wire-protocol modules,
observation and pricing inputs, errors and lifecycle transitions, and import no LeanIn, HTTP
transport or telemetry package. Runtime composition and the optional gateway live under
`packages/` as separate Lake packages.
-/

package «leanin-llm» where
  version := v!"0.1.0"
  description := "A LeanIn-native LLM provider client and inference gateway library for Lean 4."
  keywords := #["llm", "inference", "provider", "gateway", "lean4"]
  license := "Apache-2.0"
  licenseFiles := #["LICENSE", "NOTICE"]
  fixedToolchain := true
  leanOptions := #[⟨`warningAsError, true⟩]

/-- The pure core library. Its root module is `Llm`; modules under `Llm/` join this target
through the submodule glob once they exist, and tests and runtime packages stay outside it. -/
@[default_target]
lean_lib Llm where
  globs := #[.one `Llm]
