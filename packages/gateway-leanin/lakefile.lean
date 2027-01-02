import Lake
open System Lake DSL

/-!
The `gateway-leanin` package: a loopback HTTP/1.1 gateway for native DeepSeek Chat Completions,
OpenAI Chat Completions and OpenAI Responses requests over the pinned LeanIn `v0.37.0` and
`http-server-leanin` `v0.37.0` server packages.

The library `LlmGatewayLeanin` is the default target and depends on the repository's root `Llm`
core, the direct `client-leanin` package, LeanIn `v0.37.0`, and the pinned `http-server-leanin`
and `http` packages from `sc-http-lean` `v0.37.0`. The shared TLS session `sc_tls` is transitive
from `transport-leanin`. Check executables are non-default targets built by name.
-/

package «gateway-leanin» where
  version := v!"0.1.0"
  description := "A loopback HTTP/1.1 gateway for native DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI Responses requests."
  keywords := #["llm", "inference", "deepseek", "openai", "gateway", "leanin", "lean4"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The repository's pure core package, by path. -/
require «leanin-llm» from "../.."

/-- The direct LeanIn client package, by path. -/
require «client-leanin» from "../client-leanin"

/-- The pinned LeanIn HTTP/1.1 server adapter, from `sc-http-lean` `v0.37.0`. -/
require «http-server-leanin» from git "https://github.com/scidonia/sc-http-lean.git"@"v0.37.0" / "packages/http-server-leanin"

/-- The pinned LeanIn HTTP/1.1 client adapter, from `sc-http-lean` `v0.37.0`. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git"@"v0.37.0" / "packages/transport-leanin"

/-- The runtime-free HTTP core, pinned to `sc-http-lean` `v0.37.0`. -/
require http from git "https://github.com/scidonia/sc-http-lean.git"@"v0.37.0"

/-- LeanIn, pinned to the `v0.37.0` release tag. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.37.0"

/-- The gateway library. `precompileModules := true` builds and loads the module precompilation
archive, because LeanIn carries `@[extern]`-backed declarations whose native implementation lives
in its archives. -/
@[default_target]
lean_lib LlmGatewayLeanin where
  globs := #[.one `LlmGatewayLeanin, .submodules `LlmGatewayLeanin]
  precompileModules := true

/-- The loopback behavior check executable: a LeanIn program driving the public gateway route
against a scripted loopback HTTPS upstream stub. `-luv` is libuv and `-lssl -lcrypto` are
OpenSSL. -/
lean_exe «gateway-check» where
  root := `GatewayCheck
  srcDir := "check"
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]

/-- The compiler-resolved import-closure and manifest check. Not a default target and not imported
by the library. -/
lean_exe «gateway-import-closure-check» where
  root := `ImportClosureCheck
  srcDir := "check"
