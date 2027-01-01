# Loopback DeepSeek gateway runtime lanes and carrier ownership

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` route over a
loopback HTTP/1.1 server on `127.0.0.1` with the exact request target
`POST /deepseek/v1/chat/completions`. `tests/gateway/run.sh` builds the gateway library and its
`gateway-check` executable through Lake, generates runtime TLS certificates in a temporary
directory outside the repository, starts the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, and drives raw loopback HTTP/1.1
requests from `gateway-check`. The stub records each received request's method, path, headers,
body size and body bytes in a temporary sync directory and selects per-request behavior from
per-request gate files there; no request leaves loopback, no real provider or model is called,
and TLS certificates and stub state live outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh lane-capacity-ownership
nix develop "path:$PWD" -c bash tests/gateway/run.sh runtime
nix develop "path:$PWD" -c bash tests/gateway/run.sh closure
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GL1 — Bounded admission permits and fixed server/runner carrier threads are observed unchanged across two concurrent streaming exchanges while a third request is refused at capacity and a later request reuses the returned permits

**Actor.** The `gateway-check` program driving raw loopback HTTP/1.1 streaming clients against a
running `Route.start` server, the scripted loopback HTTPS upstream stub recording every
upstream request, and the route's `onExchange` observer list; the check reads the public
read-only observation accessors on `Route.GatewayServer` and `Exchange.Runner`.

**Boundary.** The public read-only observation accessors on a running route and runner
(`Route.GatewayServer.serverCarrierCount`, `Route.GatewayServer.serverCarrierTids`,
`Exchange.Runner.carrierCount`, `Exchange.Runner.carrierTids`,
`Exchange.Runner.inFlightCount`, `Exchange.Runner.activeExchangeCount`) plus the existing
external loopback streaming response bytes (status, headers, decoded body, terminal chunk), the
stub's recorded request count and body bytes, the credential-store lookup counter, and the
observer's recorded terminal exchange list.

**Given.** The route is configured with `maxInFlight := 2`, `exchangeDeadlineMs := 10000`, the
synthetic deployments binding `deepseek-chat` and `deepseek-reasoner` to the stub origin
`https://127.0.0.1:<stubPort>`, static bearer `synthetic-gateway-caller-bearer`, a counting
credential store returning the synthetic provider key `sk-synthetic-gateway-provider-key`, and
a route-local exchange observer recording each terminal record. The route is started with
`carriers := 2`. The request fixtures are `requests/stream_true.json` (chat) and
`requests/stream_true_reasoner.json` (reasoner), and the streaming response fixture is
`responses/stream_success.sse`. Stub scenario `stream-lane-capacity` records both requests and
holds them open: for the reasoner request it waits for `lane-a-release` before writing the
streaming head and full fixture with `X-Request-Id: synthetic-request-id-lane-a`; for the chat
request it writes the streaming head and first fixture chunk, records
`lane-b-first-chunk-sent`, then waits for `lane-b-release` before writing the remaining chunk
and terminal chunk with `X-Request-Id: synthetic-request-id-lane-b`. Request C uses stub
scenario `stream-success` with `responses/stream_success.sse` and `X-Request-Id:
synthetic-request-id-stream`.

**When.** `gateway-check` reads the carrier and admission observations before admission, opens
two simultaneous streaming connections to the route (reasoner exchange A held by the stub after
its request is recorded, and chat exchange B admitted and held after its first chunk), waits
until both upstream requests are recorded and B's first chunk has been sent, sends a third
concurrent streaming request C while both permits are held, releases B's gate and then A's
gate to settle both exchanges, sends a later accepted streaming request D on the same route,
and reads the carrier and admission observations after each settlement.

**Then.** The concurrent exchanges establish these relations:

1. Before admission, while both exchanges are outstanding, after B settles, after both
   settle, and after the later request settles, `server.serverCarrierCount` is `2` and
   `server.serverCarrierTids` returns exactly two non-zero thread ids that are distinct from
   each other; the two-element thread-id set is identical across all reads and the carrier count
   is identical across all reads, with no per-exchange thread created.
1. Across all those reads, `runner.carrierCount` is `1` and `runner.carrierTids` returns the
   same single non-zero thread id; the runner carrier thread id is distinct from both server
   carrier thread ids, so upstream ownership and server ownership are separate fixed carrier
   sets.
1. `runner.inFlightCount` and `runner.activeExchangeCount` are `0` before admission, `2` while
   both admitted exchanges are outstanding and never greater than `maxInFlight := 2`, `1`
   after B settles while A remains held, and `0` after both settle and after the later request
   settles; each admitted exchange adds exactly one observer record and returns its permit.
1. The third streaming request while capacity is full returns status `502` with a finite
   provider-shaped error envelope whose `error.code == "upstream_failed"` and `error.type ==
   "server_error"`, adds no credential lookup, adds no upstream POST and adds no observer
   record; the later streaming request after both admitted exchanges settle succeeds with
   status `200`, chunked framing, a terminal chunk and decoded bytes equal
   `responses/stream_success.sse`, proving the returned permits are reusable.
1. The two admitted exchanges' observer records are the two records present before the later
   request, carry distinct exchange ids, and each carries observation outcome `success`,
   `upstreamCompleted == true`, delivery `delivered` and complete usage availability with input
   `known 11`, output `known 7` and total `known 18`; exchange A and exchange B both return
   status `200` with a present streaming head, `Content-Type: text/event-stream`, chunked
   transfer encoding without `Content-Length`, only the streaming allowlist headers, no
   forbidden streaming headers, a terminal chunk and decoded bytes equal
   `responses/stream_success.sse`, with A carrying exactly one `X-Request-Id:
   synthetic-request-id-lane-a` and B exactly one `X-Request-Id: synthetic-request-id-lane-b`.
1. After the later request settles there are exactly `3` records — two chat records and one
   reasoner record — all with observation outcome `success`, `upstreamCompleted == true`,
   delivery `delivered` and complete usage `known 11` / `known 7` / `known 18`, with three
   distinct exchange ids; credential lookup count and stub request count each increase by
   exactly `3`, and the three recorded upstream requests are single `POST`s to
   `/chat/completions` with exactly `5` header names `Host`, `Authorization`, `Content-Type`,
   `Content-Length`, `Accept`, `Authorization: Bearer sk-synthetic-gateway-provider-key` with one
   authorization header, `Accept: text/event-stream`, no caller bearer, and body bytes equal to
   the reasoner fixture for A and the chat fixture for B and the later request.

**Why.** The gateway admits at most `maxInFlight` exchanges through explicit permits while every
exchange runs over one fixed upstream carrier thread and the route over its own fixed server
carrier thread set; capacity refusal happens before any credential lookup, provider call or
observer record, and settlement returns each permit for reuse while the carrier thread sets and
admission counts remain observable without changing exchange behavior.

**Scenarios and group.** `lane-capacity-ownership`; group `runtime`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh lane-capacity-ownership`
