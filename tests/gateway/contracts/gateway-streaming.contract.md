# Loopback DeepSeek gateway streaming behavior

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` route over a
loopback HTTP/1.1 server on `127.0.0.1` with the exact request target
`POST /deepseek/v1/chat/completions`. `tests/gateway/run.sh` builds the gateway library and its
`gateway-check` executable through Lake, generates runtime TLS certificates in a temporary
directory outside the repository, starts the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, and drives raw loopback HTTP/1.1
requests from `gateway-check`. The sibling-isolation row also uses
`tests/gateway/stream-peer.bun.js` for two concurrent loopback connections. The stub records
each received request's method, path, headers, body size and body bytes in a temporary sync
directory. No request leaves loopback, no real provider or model is called, and TLS
certificates and stub state live outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-parity
nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-tool-fragments
nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-precommit-errors
nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-sibling-isolation
nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-late-claim
nix develop "path:$PWD" -c bash tests/gateway/run.sh streaming
```

### GS1 — Finite and streaming requests share authentication and admission, and a streaming request returns chunked SSE bytes unchanged with one upstream POST

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback TCP request bytes to the route and raw response bytes (status line,
headers, decoded chunked body, terminal chunk), the parsed response status, headers and body,
and the stub's recorded request count, method, path, headers and body bytes.

**Given.** The route is configured with synthetic deployments binding `deepseek-chat` and
`deepseek-reasoner` to the stub origin `https://127.0.0.1:<stubPort>`, static bearer
`synthetic-gateway-caller-bearer`, a counting credential store returning the synthetic provider
key `sk-synthetic-gateway-provider-key`, and `maxBodyBytes := 512`. The finite request fixture
is `requests/success_chat.json` and its response fixture is `responses/success.json`. The
streaming request fixture is `requests/stream_true.json` and its response fixture is
`responses/stream_success.sse`, which contains a leading SSE comment, two chat-completion chunk
events carrying usage `prompt_tokens 11`, `completion_tokens 7`, `total_tokens 18`, and a
terminal `data: [DONE]` event. Stub scenario `success` returns `responses/success.json` with the
forbidden response headers; stub scenario `stream-success` returns `responses/stream_success.sse`
under server-owned chunked HTTP/1.1 framing with `Content-Type: text/event-stream`, the
forbidden headers, `X-Request-Id: synthetic-request-id-stream` and `Retry-After: 120`.

**When.** `gateway-check` sends the finite `requests/success_chat.json` request under stub
scenario `success`, then sends the streaming `requests/stream_true.json` request under stub
scenario `stream-success`, and evaluates the response parser and forbidden-header detector on
synthetic response controls.

**Then.** The finite and streaming exchanges establish these relations:

1. The finite request returns status `200` with response body bytes equal
   `responses/success.json`, exactly one `Content-Type: application/json`, exactly one
   `Content-Length` equal to the decimal body byte count, only the response header names
   `{content-type, content-length, connection, x-request-id}`, no forbidden header, credential
   lookup count `+1`, stub request count `+1`, and one captured upstream `POST` to
   `/chat/completions` whose host is `127.0.0.1:<stubPort>`, whose `Authorization` is
   `Bearer sk-synthetic-gateway-provider-key` with exactly one authorization header, whose
   header count is `5` over exactly `Host`, `Authorization`, `Content-Type`, `Content-Length`,
   `Accept`, whose `Accept` is `application/json`, whose `Content-Length` equals the decimal
   fixture byte size, whose authorization does not contain the caller bearer while the
   caller-bearer detector control fires on its literal, and whose body bytes equal
   `requests/success_chat.json` byte-for-byte.
1. The streaming request returns status `200` with a present head, exactly one `Content-Type:
   text/event-stream`, exactly one `Transfer-Encoding` containing `chunked`, no
   `Content-Length`, only the response header names `{content-type, transfer-encoding,
   connection, x-request-id}`, exactly one `X-Request-Id: synthetic-request-id-stream`, none
   of `set-cookie`, `location`, `www-authenticate`, `x-powered-by`, `x-upstream-route`,
   `content-encoding`, `retry-after` or `content-length`, a complete terminal chunk, and decoded
   response body bytes equal `responses/stream_success.sse` byte-for-byte; credential lookup
   count increases by exactly `1` and stub request count increases by exactly `1`; and one
   captured upstream `POST` to `/chat/completions` has host `127.0.0.1:<stubPort>`,
   `Authorization: Bearer sk-synthetic-gateway-provider-key` with exactly one authorization
   header, exactly `5` header names `Host`, `Authorization`, `Content-Type`,
   `Content-Length`, `Accept`, `Accept: text/event-stream`, `Content-Length` equal to the
   decimal `requests/stream_true.json` byte size, no caller bearer in its authorization while
   the caller-bearer detector control fires on its literal, and body bytes equal
   `requests/stream_true.json` byte-for-byte.
1. Both downstream response body byte strings contain neither the caller bearer nor the
   provider secret under the substring detector that fires on the affirmative control strings
   `Authorization: Bearer synthetic-gateway-caller-bearer` and
   `Authorization: Bearer sk-synthetic-gateway-provider-key`.
1. The forbidden-streaming-header detector returns `true` on a synthetic header list carrying
   each of `set-cookie`, `location`, `www-authenticate`, `x-powered-by`, `x-upstream-route`,
   `content-encoding`, `retry-after` and `content-length` and `false` on the allowed-header
   negative control `Content-Type`, `Transfer-Encoding`, `Connection`, `X-Request-Id`. The
   chunked parser reports a terminal chunk and decoded bytes `hello` on the synthetic chunked
   response `HTTP/1.1 200 OK` with `Transfer-Encoding: chunked` and chunk `5\r\nhello\r\n0\r\n\r\n`,
   and reports no terminal chunk on the matching head-only response.

**Why.** Authenticated and admitted streaming requests use the same ingress path as finite
requests, return the provider's native SSE bytes under server-owned chunked framing with only
the positive streaming header allowlist, and make exactly one upstream POST carrying the
unchanged request body with `Accept: text/event-stream`.

**Scenarios and group.** `stream-parity`; group `streaming`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-parity`

### GS2 — Tool-call SSE fragments, comments, split data lines and usage frames are delivered byte-for-byte unchanged and recorded as one completed delivered exchange

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, and the route's exchange observer, driven by `tests/gateway/run.sh`.

**Boundary.** Raw loopback streaming response bytes and decoded chunked body bytes; the stub's
recorded request count, headers and body bytes; and the route's recorded exchange list.

**Given.** The route is configured as in GS1 with an exchange observer recording each terminal
exchange. The request fixture is `requests/stream_true.json` and the response fixture is
`responses/stream_tool_fragments.sse`, which contains two SSE comments, a tool-call fragment
delta split across two events, an event whose two `data:` lines are split across separate fixture
lines, a final usage frame with `prompt_tokens 9`, `completion_tokens 4`, `total_tokens 13`,
and a terminal `data: [DONE]` event. Stub scenario `stream-tool-fragments` emits that fixture
over chunked HTTP/1.1 in uneven chunk sizes `[1, 3, 5, 11, 17, 31, 47, 13, 29, 7, 97]` with the
forbidden headers and without `X-Request-Id`.

**When.** `gateway-check` sends the `requests/stream_true.json` request under stub scenario
`stream-tool-fragments`.

**Then.** The exchange establishes these relations:

1. The response returns status `200` with a present head, exactly one `Content-Type:
   text/event-stream`, exactly one `Transfer-Encoding` containing `chunked`, no
   `Content-Length`, only the header names `{content-type, transfer-encoding, connection,
   x-request-id}`, no `X-Request-Id`, none of the forbidden streaming headers, a complete
   terminal chunk, and decoded response body bytes equal `responses/stream_tool_fragments.sse`
   byte-for-byte, so comments, split `data:` lines, tool-call fragment deltas and line endings
   pass through with no added event and no synthetic protocol terminator.
1. Credential lookup count increases by exactly `1` and stub request count increases by exactly
   `1`; the captured upstream request is a single `POST` to `/chat/completions` with exactly
   `5` header names `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept`,
   `Authorization: Bearer sk-synthetic-gateway-provider-key` with one authorization header,
   `Accept: text/event-stream`, `Content-Length` equal to the decimal request fixture byte
   size, no caller bearer in its authorization while the caller-bearer control fires on its
   literal, and body bytes equal `requests/stream_true.json` byte-for-byte.
1. Exactly one exchange record is added to the observer list, carrying observation outcome
   `success`, `upstreamCompleted == true`, delivery `delivered`, `sseEvents == 4`, usage
   availability `complete` with input `known 9`, output `known 4` and total reported
   `known 13`.
1. The fixture text contains `[DONE]` under the same substring detector that confirms the
   response bytes equal the fixture; both response bytes contain neither the caller bearer nor
   the provider secret under detectors that fire on the two affirmative `Authorization: Bearer`
   control strings; and the streaming header detector and negative control behave as in GS1.

**Why.** Native SSE bytes, including comments, tool-call fragments, split `data:` lines and
usage frames, are relayed without rewriting through chunked framing, while the exchange
observation records the delivered outcome and complete usage exactly once.

**Scenarios and group.** `stream-tool-fragments`; group `streaming`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-tool-fragments`

### GS3 — Streaming pre-commit upstream, transport, deadline and credential failures return sanitised finite error envelopes with no streaming commitment

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, and the credential-store failure modes configured by the check, driven by
`tests/gateway/run.sh`.

**Boundary.** Loopback response status, headers and parsed provider-shaped error envelope,
back-to-back framing (no chunked body or terminal chunk on a pre-commit error), the credential
lookup counter, and the stub's recorded request count, method, path, headers and body bytes.

**Given.** The route is configured as in GS1, with credential-store modes `missing`, `refused`
and `throw` and a route instance configured with `exchangeDeadlineMs := 250` for the slow-head
row. The streaming request fixture is `requests/stream_true.json`. Provider-error fixtures are
`responses/provider_error.json`, `responses/provider_error_type_only.json`,
`responses/provider_error_bad_code.json` and `responses/provider_error_long_code.json`, each
carrying `provider-secret-marker`, `provider.invalid` and `account-9876`; stub scenarios
`status-400`, `status-422`, `status-429`, `status-500`, `status-503`, `status-401` and
`status-403` return `responses/provider_error.json` at those statuses; `status-422-type-only`
returns `responses/provider_error_type_only.json` at `422`; `status-400-unsafe-code` returns
`responses/provider_error_bad_code.json` at `400`; `status-500-long-code` returns
`responses/provider_error_long_code.json` at `500`; `status-429-retry` returns status `429`
with `X-Request-Id: synthetic-request-id-429` and `Retry-After: 120`; `status-500-retry`
returns status `500` with `Retry-After: 120`; `stream-non-sse-error` returns HTTP `200` with
`Content-Type: application/json` and `responses/provider_error.json`;
`stream-malformed-head` writes `not-an-http-response` and closes; `stream-slow-head` withholds
headers for `5000` ms. The unknown-deployment request names `deepseek-unknown` with
`"stream": true` under stub scenario `success`.

**When.** `gateway-check` sends the `requests/stream_true.json` request under each of those
stub scenarios, under each credential-store failure mode, and with the unknown-deployment
body under stub scenario `success`.

**Then.** Every pre-commit failure returns a bounded finite error envelope with no chunked
framing and establishes these relations:

1. Safe upstream provider statuses preserve status and bounded code-or-type with
   `error.type == "invalid_request_error"` below `500` and `"server_error"` at or above `500`,
   `error.param == null` and a non-empty message: `status-400` returns `400
   synthetic_provider_code`, `status-422` returns `422 synthetic_provider_code`,
   `status-422-type-only` returns `422 synthetic_provider_type`, `status-400-unsafe-code`
   returns `400 upstream_error`, `status-429` returns `429 synthetic_provider_code`,
   `status-500` returns `500 synthetic_provider_code`, `status-500-long-code` returns `500
   upstream_error` and `status-503` returns `503 synthetic_provider_code`.
1. `status-401` and `status-403` each return status `502`, `error.code ==
   "upstream_credential_failed"`, `error.type == "server_error"` and `error.param == null`,
   never caller status `401` or `403`. `stream-non-sse-error` and `stream-malformed-head` each
   return status `502`, `error.code == "upstream_failed"`, `error.type == "server_error"` and
   `error.param == null`. `stream-slow-head` returns within the `3000` ms bounded observation
   window status `504`, `error.code == "upstream_deadline_exceeded"`, `error.type ==
   "server_error"` and `error.param == null`.
1. `status-429-retry` returns status `429` with `error.code == "synthetic_provider_code"`,
   `error.type == "invalid_request_error"`, no `Transfer-Encoding`, exactly one
   `X-Request-Id: synthetic-request-id-429` and exactly one `Retry-After: 120`.
   `status-500-retry` returns status `500` with `error.code == "synthetic_provider_code"`,
   `error.type == "server_error"`, no `Transfer-Encoding`, and neither `X-Request-Id` nor
   `Retry-After`.
1. Each credential-store failure (`missing`, `refused`, `throw`) returns status `500`,
   `error.code == "provider_credential_failed"`, `error.type == "server_error"` and
   `error.param == null`, with credential lookup count `+1` and stub request count unchanged.
   The unknown deployment returns status `404`, `error.code == "deployment_not_found"`,
   `error.type == "invalid_request_error"` and `error.param == null`, with credential lookup
   count and stub request count unchanged.
1. Each pre-commit error response carries exactly one `Content-Type: application/json`, exactly
   one `Content-Length` equal to the decimal body byte count, and zero `Transfer-Encoding`;
   every status row, the slow-head row, the non-SSE error row, the malformed-head row and the
   retry rows increase credential lookup count by exactly `1` and stub request count by exactly
   `1`, and the status rows together with the non-SSE error and malformed-head rows record one
   upstream `POST` to `/chat/completions` with exactly `5` header names `Host`, `Authorization`,
   `Content-Type`, `Content-Length`, `Accept`, `Authorization: Bearer
   sk-synthetic-gateway-provider-key` with one authorization header, `Accept:
   text/event-stream`, `Content-Length` equal to the decimal `requests/stream_true.json` byte
   size, no caller bearer in its authorization while the caller-bearer control fires on its
   literal, and body bytes equal `requests/stream_true.json` byte-for-byte.
1. Every error response body contains none of `provider-secret-marker`, `provider.invalid`,
   `account-9876`, the caller bearer or the provider secret, under substring detectors whose
   positive controls fire on `responses/provider_error.json` and on the two affirmative
   `Authorization: Bearer` control strings; every `Then` envelope assertion checks a non-empty
   message, the exact `error.param == null`, and no `X-Request-Id` or `Retry-After` except the
   two retry rows.

**Why.** Before a streaming response head is committed, upstream provider errors, non-SSE
responses, malformed heads, slow heads, credential failures and unknown deployments return the
same closed sanitised finite error envelopes with exact finite framing and no streaming
commitment, while dispatched failures make exactly one credential lookup, one upstream POST
with `Accept: text/event-stream`, and no provider payload or secret leakage.

**Scenarios and group.** `stream-precommit-errors`; group `streaming`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-precommit-errors`

### GS4 — Two concurrent streaming connections are isolated by per-exchange handoffs so one failed head write reaps only its own exchange and leaves sibling capacity intact

**Actor.** Two concurrent raw loopback HTTP/1.1 connections driven by
`tests/gateway/stream-peer.bun.js`, the raw loopback HTTP/1.1 client inside `gateway-check`,
the scripted loopback HTTPS upstream stub with per-request gate files, and the route's exchange
observer.

**Boundary.** Both concurrent connections' wire outcomes and captured response bytes, the
stub's recorded request count, order and gate files, the observer's recorded exchange list, and
capacity and permit visibility through subsequent accepted streaming requests on the same route.

**Given.** A route is configured with `maxInFlight := 2`, `exchangeDeadlineMs := 5000`,
`handoffDeadlineMs := 150`, `maxPendingHandoffs := 4` and an exchange observer recording each
terminal exchange. The request fixtures are `requests/stream_true.json` (chat) and
`requests/stream_true_reasoner.json` (reasoner), and the streaming response fixture is
`responses/stream_success.sse`. Stub scenario `stream-sibling` gates the chat request after its
streaming head and first SSE chunk until `sibling-b-release` exists, and for the reasoner
request writes `sibling-a-request` then waits for `sibling-a-head-release` before writing its
streaming head. `tests/gateway/stream-peer.bun.js` opens connection B with the chat request and
waits until B's first decoded SSE chunk completes before writing `peer-b-first-chunk`; it then
opens connection A with the reasoner request, resets A with RST once the stub records it,
writes `peer-a-reset`, waits `100` ms and writes `sibling-a-head-release`; it waits for
`sibling-b-release`, captures B's complete raw response wire bytes into `peer-b-capture`, and
exits. Request C uses stub scenario `stream-success` and request D uses stub scenario
`stream-success` on the same route.

**When.** `gateway-check` starts `tests/gateway/stream-peer.bun.js` against the route, observes
B's first chunk and A's reset, observes A's terminal record, sends streaming request C while B
is still parked, releases B's gate, waits for B's captured response and terminal record, and
then sends streaming request D on the same route.

**Then.** The concurrent exchanges establish these relations:

1. Before A's reset occurs, no record exists for B and B has received its streaming head and
   first SSE chunk while its producer is parked on the stub's body gate; A's request is
   recorded separately by the stub, the stub request count after A is `before + 2`, and no
   record for B exists after A's reset.
1. After the `150` ms handoff deadline, only A's pending handoff expires: exactly one terminal
   record exists with observation `requestedModel == "deepseek-reasoner"`, observation outcome
   `cancelled`, `upstreamCompleted == false` and delivery `notRun`; B is not reaped by A's
   failure.
1. While B is still parked, streaming request C succeeds with status `200`, chunked framing, a
   terminal chunk, decoded bytes equal `responses/stream_success.sse`, and exactly one
   `X-Request-Id: synthetic-request-id-stream`; record count increases to `2`, and no chat
   record has yet been reaped with a non-delivered delivery.
1. Releasing B's gate completes B's response with status `200`, chunked framing, a terminal
   chunk, decoded bytes equal `responses/stream_success.sse` and exactly one
   `X-Request-Id: synthetic-request-id-sibling`; the peer exits `0`; after B's record is
   observed there are `3` records — two chat records and one reasoner record — every chat
   record has `upstreamCompleted == true` and delivery `delivered`, every chat record has usage
   availability `complete` with input `known 11` and output `known 7`, and the exchange ids are
   distinct.
1. After request D succeeds and its record is observed, there are `4` records — three chat
   records and one reasoner record — every chat record has `upstreamCompleted == true` and
   delivery `delivered`, every chat record has usage availability `complete` with input
   `known 11` and output `known 7`, and all four exchange ids are distinct; credential lookup
   count and stub request count are each `before + 4`.
1. The four captured upstream requests are recorded in stub order B, A, C, D, and each is a
   single `POST` to `/chat/completions` with exactly `5` header names `Host`, `Authorization`,
   `Content-Type`, `Content-Length`, `Accept`, `Authorization: Bearer
   sk-synthetic-gateway-provider-key` with one authorization header, `Accept:
   text/event-stream`, no caller bearer in its authorization while the caller-bearer control
   fires on its literal, and body bytes equal its request fixture (`requests/stream_true.json`
   for B, C and D; `requests/stream_true_reasoner.json` for A) byte-for-byte, with each
   `Content-Length` equal to that fixture's decimal byte size.

**Why.** One failed streaming head write on a reset connection expires and records only that
connection's pending handoff, never cancelling a parked sibling, and leaves the bounded
exchange permits available for subsequent streaming requests while every admitted exchange is
recorded once with its own delivery and usage outcome.

**Scenarios and group.** `stream-sibling-isolation`; group `streaming`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-sibling-isolation`

### GS5 — A late streaming producer claim after handoff expiry is refused without a synthetic terminal chunk, leaves one cancelled record, and returns the permit for a subsequent streaming request

**Actor.** The raw loopback HTTP/1.1 streaming client inside `gateway-check`, the scripted
loopback HTTPS upstream stub, the route clock that advances on each observation, and the
route's exchange observer.

**Boundary.** Raw streaming response bytes (committed head, decoded body, terminal chunk,
connection close), the observer's recorded exchange list, the stub's request count, and
subsequent request acceptance showing the exchange permit returned.

**Given.** A route is configured with `exchangeDeadlineMs := 600000`, `maxInFlight := 1`,
`maxPendingHandoffs := 1`, `handoffDeadlineMs := 100`, an advancing clock that adds
`1000000000` ns on each observation while the first exchange is active, and an exchange
observer recording each terminal exchange. The request fixture is
`requests/stream_true.json`; stub scenario `stream-late-claim` writes a `200` streaming head
with `Content-Type: text/event-stream` and `Transfer-Encoding: chunked` and then waits without
sending a chunk; the subsequent request uses stub scenario `stream-success` and response
fixture `responses/stream_success.sse`.

**When.** `gateway-check` sends the first `requests/stream_true.json` streaming request under
stub scenario `stream-late-claim`, waits for its terminal record, freezes the clock, switches
to stub scenario `stream-success`, and sends a subsequent streaming request on the same route.

**Then.** The late-claim exchange and subsequent request establish these relations:

1. The first response has a committed `200` head with `Transfer-Encoding` containing `chunked`,
   no decoded body bytes, no terminal chunk, and an incomplete chunked stream, so the
   connection closes without a synthetic protocol terminator.
1. Exactly one terminal record exists from the independent expiry reap: delivery `notRun`,
   observation outcome `cancelled`, `upstreamCompleted == false`, usage availability `unknown`;
   credential lookup count is `before + 1` and stub request count is `before + 1`; no second
   record appears from the late producer claim and the record count stays `1`.
1. The subsequent streaming request is accepted on the same route: status `200`, chunked
   framing, terminal chunk, decoded response body bytes equal `responses/stream_success.sse`
   byte-for-byte, exactly one `X-Request-Id: synthetic-request-id-stream`, and one new
   terminal record making the final record count `2`.
1. Credential lookup count and stub request count each finish at `before + 2`, with the
   subsequent upstream request carrying `Accept: text/event-stream` and the unchanged
   `requests/stream_true.json` body.

**Why.** After the handoff deadline expires, a late producer claim is refused without emitting a
synthetic terminal chunk or a second record, the pending exchange settles once as cancelled,
and its bounded permit is available for a subsequent accepted streaming request.

**Scenarios and group.** `stream-late-claim`; group `streaming`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-late-claim`
