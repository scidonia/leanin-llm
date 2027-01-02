import Lake
open System Lake DSL

/-!
The `client-leanin` package: a direct LeanIn client for DeepSeek Chat Completions, OpenAI Chat
Completions and OpenAI Responses finite and streaming exchanges, dispatched on the admitted
request's provider and operation through the root `Llm` core.

The library `LlmClientLeanin` is the default target and depends on the repository's root `Llm`
core, LeanIn `v0.37.0` and the `http`/`transport-leanin` packages from `sc-http-lean` `v0.37.0`.
The shared TLS session `sc_tls` is transitive from `transport-leanin`; no HTTP server, gateway or
telemetry package is required. Check executables are non-default targets built by name.
-/

package «client-leanin» where
  version := v!"0.1.0"
  description := "A direct LeanIn client for DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI Responses finite and streaming exchanges."
  keywords := #["llm", "inference", "deepseek", "openai", "leanin", "client", "lean4"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The repository's pure core package, by path; it owns the provider-neutral exchange model. -/
require «leanin-llm» from "../.."

/-- The LeanIn HTTP/1.1 client adapter, pinned to the `v0.37.0` release tag. It carries `http` and
`sc_tls` from its own requirements; the client package declares no direct `sc_tls` requirement. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git"@"v0.37.0" / "packages/transport-leanin"

/-- The runtime-free HTTP client core, pinned to the `v0.37.0` release tag. -/
require http from git "https://github.com/scidonia/sc-http-lean.git"@"v0.37.0"

/-- LeanIn, pinned to the `v0.37.0` release tag. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.37.0"

/-- The client library. `precompileModules := true` builds and loads the module precompilation
archive, because LeanIn carries `@[extern]`-backed declarations whose native implementation lives
in its archives. -/
@[default_target]
lean_lib LlmClientLeanin where
  globs := #[.one `LlmClientLeanin, .submodules `LlmClientLeanin]
  precompileModules := true

/-- The behavior check executable: a LeanIn program with no HTTP server driving the client over
loopback TLS. Its root module arrives with the check source, so it is not a default target and a
plain build does not require it. `-luv` is libuv and `-lssl -lcrypto` are OpenSSL. -/
lean_exe «client-check» where
  root := `ClientCheck
  srcDir := "check"
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]

/-- The compiler-resolved import-closure and manifest check: it resolves every library and check
module with `Lean.importModules` and rejects a closure containing any gateway, OTel, or
HTTP-server module. Not a default target and not imported by the library. -/
lean_exe «client-import-closure-check» where
  root := `ImportClosureCheck
  srcDir := "check"
