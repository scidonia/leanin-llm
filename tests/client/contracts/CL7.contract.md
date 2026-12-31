# Cancellation with a pending head settles once

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against the scripted loopback TLS stub for the `cancel-pending-head`
scenario, validating both the Lean `name=value` report and the stub's recorded wire, head, and
connection observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh cancel-pending-head
```

### CL7 — Cancellation while a response head is pending settles first-wins as cancelled without delivering the head

**Actor.** The LeanIn `client-check` program (scenario `cancel-pending-head`) run by
`tests/client/run.sh` in the pinned dev shell against the scripted loopback TLS stub; the
check opens one exchange with `requests/stream.json` (116 bytes), waits until the stub report
shows `head_sent=true`, calls `cancel` twice before consuming `head`/`next`, then calls
`head`, `next`, `result` twice, and `cleanupCount`; the stub records the request, the
head-sent flag, and the peer close.

**Boundary.** The public `LlmClientLeanin.Client` / `ExchangeHandle` API (`openExchange`,
`cancel`, `head`, `next`, `result`, `cleanupCount`) and the stub's recorded request bytes,
`head_sent`, and `peer_closed`. `ClientConfig` uses `caFile := some <temp>/ca.crt`,
`serverName := none`, deployment origin `https://127.0.0.1:<port>`, synthetic credential store
and registry; no real provider, network, model, or clock is reached.

**Given.** `run.sh` generates at runtime `ca.crt` and `leaf.crt` (SAN
`IP:127.0.0.1,DNS:localhost`); the stub's `cancel-pending-head` mode reads the request, sends
a `200 OK` `Content-Type: text/event-stream` `Transfer-Encoding: chunked` head plus one
chunked frame taken from the start of `responses/stream_usage.sse` up to the first blank
line, holds the rest of the body open, and logs `head_sent`, `request_count`, and
`peer_closed`; the check's request fixture is `requests/stream.json` (116 bytes,
`stream:true`, `Accept: text/event-stream`).

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh cancel-pending-head`.

**Then.** The command exits 0, prints `PASS cancel-pending-head` and final `PASS client`, and
prints no `FAIL` line; the validated check and stub reports establish:

1. **Head was pending and unconsumed before cancel.** Check `observed_head_sent=true` and stub
   `head_sent=true`; stub `request_count=1` with the request-1 wire relation:
   `request_1_method=POST`, `request_1_path=/chat/completions`,
   `request_1_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (exact
   observed wire order; five headers each once), `request_1_header_count=5`,
   `request_1_authorization_count=1`,
   `request_1_authorization=Bearer sk-synthetic-client-test`,
   `request_1_accept=text/event-stream`, `request_1_host=127.0.0.1:<port>`,
   `request_1_content_length` equal to the byte size of `requests/stream.json` (116),
   `request_1_body_size=116`, and `request-1.body` byte-identical via `cmp` to
   `requests/stream.json`.
1. **No successful head or body delivery after cancel.** `cancel_calls=2`,
   `head_result=error:cancelled`, `next_result=error:cancelled`,
   `observation_outcome=cancelled`, `terminal_observations=1` with `result_calls=2` (both
   `result` calls return the same single observation).
1. **One cleanup and one dispatch.** `cleanup_count=1` and `credential_lookup_count=1`.
1. **Peer connection released.** Stub `peer_closed=true` on the same report.

**Why.** Cancellation while a response head is pending must settle first-wins as `cancelled`,
never deliver the pending head or body as success, release the upstream stream, return the
same observation on repeated `result`, and clean up once.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the
client package, its pending-head cancellation path, the `client-check` executable, the
`tests/client/run.sh` harness, the stub, and fixtures are absent under any name at that
revision.
