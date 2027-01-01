# Early scope exit releases the upstream stream

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against the scripted loopback TLS stub for the `early-scope-exit`
scenario, validating both the Lean `name=value` report and the stub's recorded wire and
connection observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh early-scope-exit
```

### CL8 — An early return from a withExchange callback cancels the live exchange, releases the upstream stream once, and preserves the callback result

**Actor.** The LeanIn `client-check` program (scenario `early-scope-exit`) run by
`tests/client/run.sh` in the pinned dev shell against the scripted loopback TLS stub; the
check calls `Client.withExchange` on `requests/stream.json` with a callback that reads `head`,
reads one `next` chunk, and returns `.ok "early-return"` without draining; after the bracket
it reads `result` twice and `cleanupCount` from the captured handle; the stub records the
request, peer close, and bytes written after close.

**Boundary.** The public `LlmClientLeanin.Client.withExchange` bracket and `ExchangeHandle`
(`head`, `next`, `result`, `cleanupCount`) plus the stub's recorded request bytes,
`peer_closed`, and `bytes_after_close`. `ClientConfig` uses `caFile := some <temp>/ca.crt`,
`serverName := none`, deployment origin `https://127.0.0.1:<port>`, synthetic credential store
and registry; no real provider, network, model, or clock is reached.

**Given.** `run.sh` generates at runtime `ca.crt` and `leaf.crt` (SAN
`IP:127.0.0.1,DNS:localhost`); the stub's `early-scope-exit` mode reads the request, sends a
`200` `text/event-stream` head plus one chunked SSE frame from the start of
`responses/stream_usage.sse`, and holds the rest open; the check's request fixture is
`requests/stream.json` (116 bytes).

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh early-scope-exit`.

**Then.** The command exits 0, prints `PASS early-scope-exit` and final `PASS client`, and
prints no `FAIL` line; the validated check and stub reports establish:

1. **Callback result preserved and head/chunk observed before exit.**
   `callback_result=early-return` (the bracket returns the callback's value),
   `head_result=ok:200` (the 200 head was read), `first_chunk_nonempty=true`, and
   `first_chunk_prefix=true` (the delivered first chunk is a nonempty byte prefix of
   `responses/stream_usage.sse`).
1. **Scope exit settles once as cancelled.** After the bracket returns, the captured handle
   reports `observation_outcome=cancelled`, `terminal_observations=1` with `result_calls=2`
   (both `result` calls return the same single observation), `cleanup_count=1`,
   `credential_lookup_count=1`.
1. **Upstream request bound and peer released.** Stub `request_count=1`, `peer_closed=true`,
   and `bytes_after_close=0`; request 1 equals `request_1_method=POST`,
   `request_1_path=/chat/completions`,
   `request_1_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (exact
   observed wire order; five headers each once), `request_1_header_count=5`,
   `request_1_authorization_count=1`,
   `request_1_authorization=Bearer sk-synthetic-client-test`,
   `request_1_accept=text/event-stream`, `request_1_host=127.0.0.1:<port>`,
   `request_1_content_length` equal to the byte size of `requests/stream.json` (116),
   `request_1_body_size=116`, and `request-1.body` byte-identical via `cmp` to
   `requests/stream.json`.

**Why.** An early return from a `withExchange` callback without draining must cancel the
still-live exchange, release the upstream stream/connection once, settle one terminal
observation as `cancelled`, write nothing after close, and return the callback's result.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the
client package, its `withExchange` bracket, the `client-check` executable, the
`tests/client/run.sh` harness, the stub, and fixtures are absent under any name at that
revision.
