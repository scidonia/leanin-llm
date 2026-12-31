# Repository test decisions

## Toolchain

- The Lean toolchain is pinned to Lean 4.35.0 (`lean-toolchain`) and supplied by the Nix dev shell
  (`flake.nix`). Run every command that needs the toolchain through the flake, never an activated
  shell: `nix develop "path:$PWD" -c lake build`.
- The same dev shell supplies `cc`, OpenSSL's headers and libraries, libuv's headers and libraries,
  and Bun for scripted native-client and upstream-stub checks.
- `nix develop "path:$PWD" -c lake build` builds the root `Llm` library, the default target: the
  root module `Llm` plus every module under `Llm/` picked up by the glob. Tests and every package
  under `packages/` are outside that target unless built by name.
- `lake build` is compilation evidence: the package loads and its modules elaborate. It is not
  evidence that an exchange, a stream, a gateway route or a telemetry path behaves as claimed.
- `nix flake check` checks the flake's outputs and treefmt formatting on a clean tree. It builds
  no library and proves no behavior.

## Layout

- `Llm.lean`, `Llm/`: the pure core (provider-neutral exchange model, provider and wire-protocol
  modules, observation, pricing inputs, errors and lifecycle transitions). It imports no LeanIn,
  HTTP transport, server or telemetry package.
- `packages/`: separate Lake packages for runtime composition and optional integrations, added as
  their interfaces are decided.
- `tests/`: executed behavior checks, kept outside the default library target.

## Fixtures

- Provider fixtures are hand-written, not captured transcripts. Use synthetic model names, tool
  names and payloads.
- Never commit a credential, token, connection string, full provider URL, customer payload or
  captured exchange carrying any of them.
