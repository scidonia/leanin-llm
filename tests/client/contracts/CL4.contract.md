# Loopback TLS unknown-CA refusal

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against the runtime-generated untrusted leaf certificate for the
`tls-unknown-ca` scenario, validating both the Lean `name=value` report and the stub's recorded
TLS and request observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>`
lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh tls-unknown-ca
```

### CL4 — A client trusting only the runtime test CA refuses a leaf signed by an untrusted CA before any HTTP request

**Actor.** The LeanIn `client-check` program (scenario `tls-unknown-ca`) run by
`tests/client/run.sh` in the pinned dev shell against the scripted loopback TLS stub; the stub
serves the runtime-generated untrusted leaf and records `tls_handshake_failures` and
`request_count`; the check prints `name=value` observations and exits nonzero on any failed
assertion; `run.sh` validates both the check and stub reports.

**Boundary.** The public `LlmClientLeanin.Client` / `ExchangeHandle` API
(`Client.openExchange`, `ExchangeHandle.head`, `result`, `cleanupCount`) and the stub's
recorded TLS handshake-failure and request-count observations. `ClientConfig` uses
`caFile := some <temp>/ca.crt` (`CN=leanin-llm test CA`), `serverName := none`, deployment
origin `https://127.0.0.1:<port>`, synthetic credential store and registry; no real provider,
network, model, or clock is reached.

**Given.** `run.sh` generates at runtime a self-signed test CA `ca.crt` (`CN=leanin-llm test
CA`) and an unrelated `other-ca.crt` (`CN=leanin-llm other untrusted CA`), and
`unknown-leaf.crt`/`unknown-leaf.key` signed by `other-ca.crt` with SAN
`IP:127.0.0.1,DNS:localhost`; for `tls-unknown-ca` the stub serves
`unknown-leaf.crt`/`unknown-leaf.key` on `127.0.0.1:<port>`; the client connects to
`https://127.0.0.1:<port>` trusting only `ca.crt`, sends `requests/finite.json` (114 bytes),
then calls `result` twice and `cleanupCount`.

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh tls-unknown-ca`.

**Then.** The command exits 0, prints `PASS tls-unknown-ca` and final `PASS client`, and
prints no `FAIL` line; the validated check and stub reports establish:

1. **Refusal at the head, not success.** `head_result=error:tlsFailure` (the `head` call on
   the handle returns `ExchangeError.tlsFailure`), `observation_outcome=transportFailure`,
   `success_observations=0`, and `terminal_observations=1` with `result_calls=2` (the two
   `result` calls return the same single observation, whose outcome is not `success`).
1. **No HTTP request reached the peer.** The stub report `request_count=0` and
   `tls_handshake_failures=1`; both are from the same scenario's stub report, binding the
   refusal to the TLS handshake before any request bytes.
1. **One dispatch, one cleanup.** `credential_lookup_count=1` and `cleanup_count=1`; the
   check and stub both report `scenario=tls-unknown-ca`.

**Why.** A client trusting only the runtime test CA must refuse a leaf signed by a different
untrusted CA before any HTTP request is sent, settling a non-success terminal observation with
one dispatch, one cleanup, and no success observation.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the
client package, its TLS refusal path, the `client-check` executable, the `tests/client/run.sh`
harness, the stub, and the runtime certificate generation are absent under any name at that
revision.
