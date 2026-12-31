import Lake
open Lake DSL

package «handoff-experiment» where
  version := v!"0.1.0"
  fixedToolchain := true
  precompileImports := true

require «http-server-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.37.0" / "packages/http-server-leanin"
require leanin from git "https://github.com/scidonia/leanin" @ "v0.37.0"

@[default_target]
lean_lib HandoffExperiment where
  globs := #[
    .one `HandoffExperiment,
    .one `HandoffExperiment.Owner,
    .one `HandoffExperiment.Upstream,
    .one `HandoffExperiment.Server
  ]

lean_exe «handoff-experiment-check» where
  root := `HandoffExperiment.Check
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
