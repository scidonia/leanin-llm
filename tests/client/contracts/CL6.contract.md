# Cancellation during opening settles once

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against the scripted loopback TLS stub for the `cancel-opening`
scenario, validating both the Lean `name=value` report and the stub's recorded wire and
connection observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh cancel-opening
```

### CL6 — Cancellation while an exchange is opening settles first-wins as cancelled and releases the connection once

**Actor.** The LeanIn `client-check` program (scenario `cancel-opening`) run by
`tests/client/run.sh` in the pinned dev shell against the scripted loopback TLS stub; the
check opens one exchange with `requests/finite.json` (114 bytes), waits until the stub report
shows the opening request arrived, calls `ExchangeHandle.cancel` twice, then calls `head`,
`next`, `result` twice, and `cleanupCount` twice; the stub records the received request and
connection close.

**Boundary.** The public `LlmClientLeanin.Client` / `ExchangeHandle` API (`openExchange`,
`cancel`, `head`, `next`, `result`, `cleanupCount`) and the stub's recorded request,
header/body bytes, and `peer_closed` observation. `ClientConfig` uses
`caFile := some <temp>/ca.crt`, `serverName := none`, deployment origin
`https://127.0.0.1:<port>`, synthetic credential store and registry; no real provider,
network, model, or clock is reached.

**Given.** `run.sh` generates at runtime `ca.crt` and `leaf.crt` (SAN
`IP:127.0.0.1,DNS:localhost`); the stub's `cancel-opening` mode completes TLS, reads the exact
request, and withholds any response head and writes nothing further until the connection
closes; the check's request fixture is `requests/finite.json` (114 bytes, `stream:false`,
`Accept: application/json`).

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh cancel-opening`.

**Then.** The command exits 0, prints `PASS cancel-opening` and final `PASS client`, and
prints no `FAIL` line; the validated check and stub reports establish:

1. **Opening request observed before cancel.** `observed_request=true` (the check observed
   the stub report `request_count=1`) and stub `request_count=1`; the stub's request-1 wire
   relation holds: `request_1_method=POST`, `request_1_path=/chat/completions`,
   `request_1_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (exact
   observed wire order; five headers each once), `request_1_header_count=5`,
   `request_1_authorization_count=1`,
   `request_1_authorization=Bearer sk-synthetic-client-test`,
   `request_1_accept=application/json`, `request_1_host=127.0.0.1:<port>`,
   `request_1_content_length` equal to the byte size of `requests/finite.json` (114),
   `request_1_body_size=114`, and `request-1.body` byte-identical via `cmp` to
   `requests/finite.json`.
1. **Post-cancel public surface reports cancellation.** `cancel_calls=2` (two calls; second
   idempotent), `head_result=error:cancelled`, `next_result=error:cancelled`,
   `observation_outcome=cancelled`, `terminal_observations=1` with `result_calls=2` (both
   `result` calls return the same single observation).
1. **One cleanup and one dispatch.** `cleanup_count=1`, `cleanup_count_repeat=1`,
   `credential_lookup_count=1`.
1. **Peer connection released.** Stub `peer_closed=true` on the same report.

**Why.** Cancellation while opening is in flight (the stub accepted TLS and read the request
but sent no response head) must settle the exchange first-wins as `cancelled`, close the peer
connection, remain idempotent under repeated cancel and result calls, and clean up once.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the
client package, its cancellation/opening path, the `client-check` executable, the
`tests/client/run.sh` harness, the stub, and fixtures are absent under any name at that
revision.
