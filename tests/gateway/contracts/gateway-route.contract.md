# Loopback DeepSeek gateway route behavior

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` route over a
loopback HTTP/1.1 server on `127.0.0.1` with the exact request target
`POST /deepseek/v1/chat/completions`. `tests/gateway/run.sh` builds the gateway library and its
`gateway-check` and `gateway-import-closure-check` executables through Lake, generates runtime
TLS certificates in a temporary directory outside the repository, starts the scripted loopback
HTTPS upstream stub `tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, drives raw loopback
HTTP/1.1 requests from `gateway-check`, and runs the compiler-resolved import closure check.
The stub records each received request's method, path, headers, body size and body bytes in a
temporary sync directory. No request leaves loopback, no real provider or model is called, and
TLS certificates and stub state live outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh
nix develop "path:$PWD" -c bash tests/gateway/run.sh <scenario-or-group> [...]
nix develop "path:$PWD" -c bash tests/gateway/run.sh closure
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh closure
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GC1 — The loopback route accepts exactly POST /deepseek/v1/chat/completions and refuses other methods, targets, versions, headers and media types without a provider call

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, invoked by
`tests/gateway/run.sh`, sending one raw HTTP request per probe over loopback TCP to the route
at `127.0.0.1:<port>`; the scripted loopback HTTPS upstream stub recording every received
request; and the `gateway-import-closure-check` executable.

**Boundary.** A loopback TCP request to the route at `127.0.0.1:<port>`, the parsed HTTP
response (status, headers, body bytes) and provider-shaped error envelope, the stub's recorded
upstream request count, the check's credential-store lookup counter, and the compiler-resolved
import-closure/manifest check output.

**Given.** The route is configured with synthetic deployments at the stub origin, synthetic
static bearer `synthetic-gateway-caller-bearer`, request body bound `maxBodyBytes := 512`, and a
synthetic credential store that counts lookups and returns the synthetic provider key. The
request fixture is `requests/success_chat.json` and the success response fixture is
`responses/success.json`. `run.sh` first builds the gateway library and both executables.

**When.** `gateway-check` sends separate raw HTTP/1.1 requests: `GET` on
`/deepseek/v1/chat/completions` with valid headers and body; `POST` on
`/deepseek/v1/chat/completions?api-version=1`, `/deepseek/v1/chat/completions/`,
`/v1/chat/completions` and `/deepseek/v1/other`; `POST` on `/deepseek/v1/chat/completions`
with `HTTP/1.0`; `POST` with an added `X-Forwarded-For`, a duplicate `Content-Type`, a duplicate
`Host` or `Content-Encoding: gzip`; `POST` with `Content-Type` absent and with `Content-Type:
text/plain`; and `POST` with `Content-Type: application/json; charset=utf-8`. The closure check
runs separately.

**Then.** Each refusal returns a provider-shaped error envelope whose parsed fields and
accompanying counters satisfy these relations, and no refusal changes the credential lookup
count or the stub request count:

1. `GET` returns status `405`, `error.code == "method_not_allowed"`,
   `error.type == "invalid_request_error"`, `error.param == null`, non-empty `error.message`.
1. Each of the query, trailing-slash, `/v1/chat/completions` and `/deepseek/v1/other` targets
   returns status `404`, `error.code == "route_not_found"`,
   `error.type == "invalid_request_error"`, `error.param == null`.
1. `HTTP/1.0` returns status `400`, `error.code == "invalid_request"`,
   `error.type == "invalid_request_error"`, `error.param == "version"`.
1. Each unknown or duplicate forbidden header returns status `400`,
   `error.code == "unsupported_header"`, `error.type == "invalid_request_error"`, and
   `error.param` equal to the bounded lower-case header name: `"x-forwarded-for"` for the
   added header, `"content-type"` for the duplicate media type, `"host"` for the duplicate
   host, `"content-encoding"` for the encoded request.
1. Missing and `text/plain` `Content-Type` return status `415`,
   `error.code == "unsupported_media_type"`,
   `error.type == "invalid_request_error"`, `error.param == null`.
1. `application/json; charset=utf-8` is accepted: status `200`, response body bytes equal
   `responses/success.json`, exactly one `Content-Type: application/json` and one
   `Content-Length` equal to the decimal body byte count, credential lookup count `+1`, stub
   request count `+1`, and the upstream request is a `POST` to `/chat/completions` whose body
   bytes equal the accepted request fixture.
1. The closure check exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the full suite exits `0` and
   prints `PASS gateway`, with `failed_assertions=0` and `check_passed=true`.

**Why.** The loopback listener exposes exactly one method, path, HTTP version, header policy
and media type, rejects every other request before any provider work, and builds against its
pinned package closure.

**Scenarios and group.** `route-method`, `route-target`, `route-version`, `route-headers`,
`media-type-charset`, `closure`; group `route` (`route-method`, `route-target`, `route-version`,
`route-headers`, `media-type-charset`).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh route-method route-target
route-version route-headers media-type-charset closure`

### GC1b — A bodyful Expect: 100-continue request is refused at the transport with the final 417 before any interim, handler, credential lookup or provider call, while the same request without Expect is accepted

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback request bytes to the route at `127.0.0.1:<port>`, the raw response wire
bytes and the parsed response (status line, status, headers, body bytes), the synthetic interim
bytes parsed by the same response parser and scanned by the same status-line detector, the
check's credential-store lookup counter, and the stub's recorded upstream request count.

**Given.** The route runs with the pinned server's `autoContinue := false` policy and the
synthetic deployments, static bearer `synthetic-gateway-caller-bearer`, counting credential
store, `maxBodyBytes := 512` and fixtures `requests/success_chat.json` and
`responses/success.json` of GC1. The affirmative detector control is the synthetic byte string
`HTTP/1.1 100 Continue\r\n\r\n`.

**When.** `gateway-check` sends two raw bodyful HTTP/1.1 `POST /deepseek/v1/chat/completions`
requests carrying `Expect: 100-continue` — one with the valid static bearer and one without an
`Authorization` header — and, on the same route, the same valid bodyful request without the
`Expect` header as the affirmative control.

**Then.** Each expecting request is refused before handler invocation and the control is
accepted, establishing these relations:

1. Each expecting request returns status `417` with an empty response body and no
   provider-shaped error envelope; the 417 is the pinned server's transport refusal, not a
   gateway error envelope.
1. Each refusal carries exactly one `Content-Length` header with value `0` and exactly one
   `Connection` header with value `close`.
1. The raw status line of each refusal is exactly `HTTP/1.1 417 ` with an empty reason phrase,
   and the wire bytes end at that head's final CRLF with nothing after it, the peer closing the
   connection after the response.
1. The status-line detector counts zero `100` status lines in the raw response bytes of both
   rows; the same detector counts exactly `1` and the same response parser yields status `100`
   on the synthetic control bytes `HTTP/1.1 100 Continue\r\n\r\n`.
1. For both expecting rows the credential lookup count and the stub request count are unchanged
   (`+0`).
1. The control request without `Expect` returns status `200` with response body bytes equal to
   `responses/success.json`, credential lookup count `+1`, stub request count `+1`, and the
   upstream request is a single `POST` to `/chat/completions` whose body bytes equal
   `requests/success_chat.json`.

**Why.** With `autoContinue := false` the pinned transport answers an expecting bodyful request
with its final `417` before any body read, cursor allocation, handler dispatch, credential
lookup or provider call, while the identical request without the expectation header follows the
normal admitted path through one upstream POST.

**Scenarios and group.** `route-expect-continue-refusal`, `route-expect-no-header-control`;
group `expect`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh route-expect-continue-refusal
route-expect-no-header-control`

### GC2 — Exactly one valid static bearer is accepted and every refused credential stops before body or provider work, with the caller bearer absent from both legs

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** The loopback request's `Authorization` headers, the parsed response status and
error envelope, the downstream response body bytes, the stub's recorded request and its
recorded headers/body bytes, and the check's credential-store lookup counter.

**Given.** The route is configured with static bearer `synthetic-gateway-caller-bearer` and a
credential store that counts lookups and returns the synthetic provider key
`sk-synthetic-gateway-provider-key`. The valid-body fixture is `requests/success_chat.json`,
the invalid-body fixture is `requests/invalid_json.json`, and the success response fixture is
`responses/success.json`. Secret-detector positive controls are the strings
`Authorization: Bearer synthetic-gateway-caller-bearer` and
`Authorization: Bearer sk-synthetic-gateway-provider-key`.

**When.** `gateway-check` sends requests with the `Authorization` header missing (with a valid
body and again with the invalid body), duplicated (valid bearer plus a wrong bearer),
malformed (`Basic synthetic`), and with a wrong bearer; then a valid accepted request with the
single configured bearer and the valid body.

**Then.** The refusals and the acceptance establish these relations:

1. Each refused credential returns status `401`, `error.code == "unauthorized"`,
   `error.type == "authentication_error"`, `error.param == null`, non-empty `error.message`,
   with the credential lookup count and stub request count unchanged; the missing-authorization
   request carrying the invalid JSON body still returns `401`, showing authentication precedes
   body admission.
1. Every error response body bytes contain neither the caller bearer nor the provider secret:
   the substring detector returns `false` for both secrets on every error body and `true` on
   each affirmative control string above.
1. The accepted request returns status `200` and response body bytes equal
   `responses/success.json`; the credential lookup count increases by exactly `1` and the stub
   request count increases by exactly `1`; the captured upstream request has authorization
   value `Bearer sk-synthetic-gateway-provider-key` with exactly `1` authorization header,
   header count `5` over exactly `Host`, `Authorization`, `Content-Type`, `Content-Length`,
   `Accept`, its `Authorization` value does not contain the caller bearer while the same
   detector fires on the caller-bearer control string, and its body bytes equal the ingress
   fixture bytes byte-for-byte.

**Why.** One configured static bearer is the only admitted caller credential, refusal happens
before reading or admitting the body or contacting a provider, and caller credentials never
cross onto the upstream leg or come back in downstream bytes.

**Scenarios and group.** `auth-missing`, `auth-duplicate`, `auth-malformed`, `auth-wrong`,
`auth-accepted`; group `auth` (which executes the refusal matrix and the accepted request).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh auth-missing auth-accepted`

### GC3 — Request bodies stay within the byte bound, obey strict JSON admission, and accepted bytes are forwarded unchanged

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback request bodies (fixed-length and chunked, with and without trailers),
the parsed response status and envelope, the stub's recorded request count and captured body
bytes, and the credential-store lookup counter.

**Given.** `maxBodyBytes := 512`; the request fixtures `invalid_json.json`, `non_object_root.json`,
`duplicate_nested_key.json`, `escaped_duplicate_key.json`, `routing_override.json` (carrying
`base_url` and `provider` marker fields), `privileged_mode.json`, `stream_true.json`,
`unknown_extensions.json` and `trailing_whitespace.json`; the success response fixture
`responses/success.json`; and the streaming response fixture `responses/stream_success.sse`,
which the stub's `stream-success` scenario returns as chunked SSE with
`X-Request-Id: synthetic-request-id-stream` and the forbidden headers. The exact-limit body is
a JSON request padded with ASCII spaces to exactly `512` bytes; the over-limit body is the same
construction at `513` bytes.

**When.** `gateway-check` sends: the `512`-byte fixed-length body; the `513`-byte fixed-length
body; a chunked `513`-byte body; a valid chunked body with a non-empty trailer
`X-Synthetic-Trailer: inert`; an empty body; the malformed, non-object, duplicate-key, escaped
duplicate-key, routing-override and privileged-mode fixtures; the unknown inert extension and
trailing-whitespace fixtures; and the `stream: true` fixture under the stub's `stream-success`
scenario as the streaming acceptance row.

**Then.** Each refusal returns the named envelope with credential lookup count and stub request
count unchanged, and the acceptances forward the exact ingress bytes:

1. The `512`-byte body is accepted: status `200`, response body bytes equal
   `responses/success.json`, credential lookup count `+1`, stub request count `+1`, and the
   captured upstream body bytes equal the `512`-byte ingress bytes.
1. The `513`-byte fixed-length body returns status `413` with credential lookup count and stub
   request count unchanged.
1. The chunked `513`-byte body closes the connection without an HTTP response status (parsed
   status `0`) with credential lookup count and stub request count unchanged.
1. The non-empty trailer returns status `400`, `error.code == "invalid_request"`,
   `error.type == "invalid_request_error"`, `error.param == "trailer"`, with no lookup or
   upstream request.
1. Strict admission refusals all return status `400` with `error.type == "invalid_request_error"`
   and no lookup or upstream request: `invalid_json.json` -> `error.code == "invalid_json"`,
   `error.param == null`; `non_object_root.json` -> `invalid_body`, `param == null`; empty body
   -> `empty_body`, `param == null`; `duplicate_nested_key.json` and
   `escaped_duplicate_key.json` -> `duplicate_json_key`, `param == null`; `routing_override.json`
   -> `routing_override_forbidden`, `param == "base_url"`; `privileged_mode.json` ->
   `unsupported_mode`, `param == "web_search"`.
1. The `stream: true` fixture is accepted as a streaming response: status `200`, exactly one
   `Content-Type: text/event-stream`, server-owned `Transfer-Encoding: chunked` with a valid
   terminal chunk and no `Content-Length`, only the streaming allowlist header names
   `{content-type, transfer-encoding, connection, x-request-id}` with exactly one
   `X-Request-Id: synthetic-request-id-stream` and none of `set-cookie`, `location`,
   `www-authenticate`, `x-powered-by`, `x-upstream-route`, `content-encoding` or `retry-after`,
   decoded response body bytes equal `responses/stream_success.sse` byte-for-byte, credential
   lookup count `+1` and stub request count `+1`, and the captured upstream request is a single
   `POST` to `/chat/completions` with `Accept: text/event-stream`, header names exactly `Host`,
   `Authorization`, `Content-Type`, `Content-Length`, `Accept`, and body bytes equal
   `requests/stream_true.json` byte-for-byte.
1. `unknown_extensions.json` and `trailing_whitespace.json` are accepted: status `200`, response
   body bytes equal `responses/success.json`, credential lookup count `+1`, stub request count
   `+1`, and the captured upstream body bytes equal the corresponding ingress fixture bytes
   byte-for-byte, including the inert extension fields, extended trailing whitespace bytes and
   all original spelling with no reserialisation.

**Why.** The gateway bounds body bytes before provider work, delegates strict JSON and
routing-field admission to the core without adding a parser, and preserves accepted native
request bytes unchanged on the upstream wire.

**Scenarios and group.** `body-limit-exact`, `body-limit-too-large`, `body-limit-streamed`,
`body-trailers`, `admission`, `unknown-extension`, `trailing-whitespace`; group `admission`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh body-limit-exact
body-limit-too-large body-limit-streamed body-trailers admission unknown-extension
trailing-whitespace`

### GC3a — A stalled ingress body read settles within the bounded read deadline as a sanitised invalid_body refusal or a closed connection with no provider call, while a complete request on the same small-deadline route is accepted

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the second route instance
started by `gateway-check` on an ephemeral loopback port, and the scripted loopback HTTPS
upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback request bytes to the second route instance at `127.0.0.1:<port>`, the
parsed response (status, headers, body bytes) or the closed connection, the wall-clock elapsed
time of the exchange measured with `IO.monoNanosNow` under a bounded observation, the check's
credential-store lookup counter, and the stub's recorded upstream request count.

**Given.** A second route instance is started from the same synthetic deployments, static bearer
and counting credential store as GC1 with `GatewayConfig.create`'s `readDeadlineMs := 250`; the
request fixture is `requests/success_chat.json` and the success fixture is
`responses/success.json`. The stalled exchange is observed by polling the exchange task with a
`5000` ms wall-clock cap, so an exchange that never settles fails the assertion instead of
blocking.

**When.** `gateway-check` sends only the head of an otherwise valid bodyful request — valid
static bearer, `Content-Type: application/json`, `Host`, `Connection: close`,
`Content-Length: 100` — and no body bytes, then stalls; on the same small-deadline route it
then sends a complete valid request whose body arrives at once as the positive control.

**Then.** The stalled exchange settles within the bound without provider work and the control is
accepted:

1. The stalled exchange finishes and its elapsed time is strictly less than `5000` ms; an
   exchange that has not finished at the cap fails the assertion rather than blocking the run.
1. The settled outcome is either a bounded sanitised `400` error envelope with
   `error.code == "invalid_body"` and `error.type == "invalid_request_error"`, exactly one
   `Content-Type: application/json` and exactly one `Content-Length` equal to the decimal body
   byte count, or a closed connection with parsed status `0`.
1. The connection is closed in either outcome, and for both the credential lookup count and the
   stub request count are unchanged (`+0`, no provider call).
1. The positive control returns status `200` with response body bytes equal to
   `responses/success.json`, credential lookup count `+1` and stub request count `+1`, with the
   upstream request a single `POST` to `/chat/completions` whose body bytes equal
   `requests/success_chat.json`.

**Why.** The per-read deadline bounds how long an ingress body may stall, closing the exchange
before any credential lookup or provider work, while a request whose body arrives completely and
promptly is still admitted and served by the same route.

**Scenarios and group.** `body-read-deadline-stalled`, `body-read-deadline-control`; group
`body-deadline`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh body-read-deadline-stalled
body-read-deadline-control`

### GC4 — Deployment selection binds the requested model to one explicit deployment and refuses unknown, rewritten and duplicate deployments without provider work

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, and the gateway configuration constructor invoked by `gateway-check`, all driven
by `tests/gateway/run.sh`.

**Boundary.** Loopback requests with distinct requested models, the parsed response and error
envelope, the stub's recorded request host and body bytes, the credential-store lookup counter,
and the `GatewayConfig.create` result.

**Given.** The deployment list binds `deepseek-chat` and `deepseek-reasoner` to the stub origin
`https://127.0.0.1:<stubPort>` with no differing upstream model, binds requested
`deepseek-rewrite` to upstream model `deepseek-other` at the stub origin, and binds
`deepseek-closed` to `https://127.0.0.1:1`. The request fixture for the reasoner is
`requests/success_reasoner.json`; the success response fixture is `responses/success.json`.

**When.** `gateway-check` sends the reasoner fixture, an unknown-model body naming
`deepseek-unknown`, and a body naming `deepseek-rewrite`; it also attempts
`GatewayConfig.create` with the deployment list plus a duplicate of its first entry.

**Then.** The accepted selection and each refusal satisfy these relations:

1. The `deepseek-reasoner` request is accepted: status `200`, response body bytes equal
   `responses/success.json`, credential lookup count `+1`, stub request count `+1`, upstream
   method `POST`, upstream path `/chat/completions`, upstream host equal to the deployment
   origin authority `127.0.0.1:<stubPort>`, upstream authorization
   `Bearer sk-synthetic-gateway-provider-key`, and upstream body bytes equal
   `requests/success_reasoner.json` byte-for-byte.
1. The unknown model returns status `404`, `error.code == "deployment_not_found"`,
   `error.type == "invalid_request_error"`, `error.param == null`, with credential lookup
   count and stub request count unchanged.
1. The configured differing-upstream-model deployment returns status `400`,
   `error.code == "model_rewrite_unsupported"`, `error.type == "invalid_request_error"`,
   `error.param == null`, with credential lookup count and stub request count unchanged.
1. The duplicate `(provider, operation, requestedModel)` deployment list makes
   `GatewayConfig.create` return a core error whose code is `duplicateDeployment`; the
   credential lookup count and stub request count are unchanged across the failed construction.

**Why.** Deployments are selected by `(provider, operation, requestedModel)` from an immutable
registry bound to the accepted request, G1 refuses any model rewrite, and duplicate registry
keys fail before the route can serve or call a provider.

**Scenarios and group.** `deployment`, `deployment-reasoner`, `deployment-unknown`,
`deployment-rewrite`, `deployment-duplicate-key`; group `deployment`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh deployment
deployment-duplicate-key`

### GC5 — Each accepted request performs exactly one finite upstream POST with the admitted body and a single post-admission credential lookup within bounded capacity

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback requests, the stub's recorded request count/method/path/headers/body
bytes, the parsed downstream responses, and the credential-store lookup counter.

**Given.** The gateway is configured with `maxInFlight := 1`, `maxResponseBytes := 4096`,
`exchangeDeadlineMs := 1500`, `maxBodyBytes := 512`, the deployments above, a credential store
that counts lookups and returns the synthetic provider key, and the fixture
`requests/success_chat.json` with `responses/success.json`. The stub scenario `slow-success`
holds its response until the check writes a release marker; the `deepseek-closed` deployment
points at `https://127.0.0.1:1`.

**When.** `gateway-check` sends one accepted `success_chat` request; in the capacity scenario it
sends a first request under `slow-success`, waits until the stub records that request, sends a
second valid request while the first is in flight, then writes the release marker and waits for
the first response; in the transport scenario it sends a request naming `deepseek-closed`.

**Then.** The exchanges establish these relations:

1. The accepted request increases the credential lookup count by exactly `1` and the stub
   request count by exactly `1`; the captured request records `request_1_method=POST`,
   `request_1_path=/chat/completions` with no query, `request_1_host=127.0.0.1:<stubPort>`,
   `request_1_authorization=Bearer sk-synthetic-gateway-provider-key` with
   `request_1_authorization_count=1`, `request_1_content_type=application/json`,
   `request_1_accept=application/json`, `request_1_header_count=5` and `request_1_header_names`
   naming exactly `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept`,
   `request_1_content_length` equal to the decimal fixture byte size, and `request-1.body`
   bytes equal to `requests/success_chat.json` byte-for-byte. Refusals across the suite leave
   the lookup count and stub request count unchanged.
1. The capacity refusal returns status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null` while the first request is in flight;
   the credential lookup count remains `+1` and the stub request count remains `+1` after the
   refusal; after release the first response is status `200` with body bytes equal
   `responses/success.json`, the final lookup count is still `+1`, and the final stub request
   count is still `+1`.
1. The transport failure returns status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, with credential lookup count `+1`
   (resolved after admission for the dispatched exchange) and stub request count unchanged.

**Why.** An accepted request is one finite upstream POST with the exact admitted body, its
provider credential resolved only after authentication, admission, deployment selection and
permit reservation, under a bounded in-flight capacity with no retry or replay.

**Scenarios and group.** `forwarding`, `capacity`, `upstream-transport`; group `forwarding`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh forwarding capacity
upstream-transport`

### GC6 — A finite success relays the upstream body bytes unchanged with only allowlisted response headers and exact finite framing

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** The loopback response status, parsed header names and values, response body
bytes, the stub's success response carrying forbidden headers, and a synthetic control header
list for the forbidden-header detector.

**Given.** The stub's normal success response is `responses/success.json` with `Content-Type:
application/json` plus `Set-Cookie`, `Location`, `WWW-Authenticate`, `X-Powered-By` and
`X-Upstream-Route` headers; the `no-content-type` scenario omits `Content-Type`. The
success-body fixture contains the marker `Synthetic gateway answer.`; secret-detector positive
controls are `Authorization: Bearer synthetic-gateway-caller-bearer` and
`Authorization: Bearer sk-synthetic-gateway-provider-key`.

**When.** `gateway-check` sends an accepted `success_chat` request under the normal stub
scenario and again under `no-content-type`.

**Then.** For each accepted response:

1. The response status is `200` and the response body bytes equal `responses/success.json`
   byte-for-byte; the fixture body contains `Synthetic gateway answer.` under the same
   substring detector that confirms the marker is present.
1. Exactly one `Content-Type` header is present with value `application/json` (including when
   the upstream omitted `Content-Type`), and exactly one `Content-Length` header is present
   with value equal to the decimal byte count of the response body.
1. Every response header name is in the positive allowlist `{content-type, content-length,
   connection, x-request-id}`, where `x-request-id` appears only as a single bounded
   visible-ASCII value relayed according to GC6a; none of `set-cookie`, `location`,
   `www-authenticate`, `x-powered-by`, `x-upstream-route`, `transfer-encoding`,
   `content-encoding` appears, and `retry-after` never appears on a success; the forbidden-header
   detector returns `true` for a synthetic control head carrying each forbidden name and `false`
   for a control head carrying only `Content-Type`.
1. The response body bytes contain neither the caller bearer nor the provider secret, under
   the same substring detector that fires on the two affirmative control strings above.

**Why.** Success bytes are relayed unchanged with exact finite framing and a gateway-built
positive header set, never mirroring cookies, challenges, redirects, provider routing or
hop-by-hop/encoded headers.

**Scenarios and group.** `forwarding`, `response-no-content-type`; groups `headers` and
`forwarding`; the validated header-relay rows are detailed in GC6a.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh forwarding
response-no-content-type`

### GC6a — A finite success relays only a bounded validated upstream X-Request-Id and never relays Retry-After, while safe provider error statuses relay validated X-Request-Id and eligible-status Retry-After

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback response status, parsed header names and values, response body bytes,
the stub's scripted upstream response headers and recorded request count, the check's
credential-store lookup counter, and a synthetic parsed response and header list for the
response-header detectors.

**Given.** Stub success scenario `headers-x-request-id-valid` returns HTTP `200` with
`responses/success.json`, the forbidden headers `Set-Cookie`, `Location`, `WWW-Authenticate`,
`X-Powered-By` and `X-Upstream-Route`, `X-Request-Id: synthetic-request-id-200` and
`Retry-After: 120`; `headers-x-request-id-invalid` returns HTTP `200` with
`X-Request-Id: synthetic request id` containing spaces; `headers-x-request-id-oversized` returns
HTTP `200` with an `X-Request-Id` of `200` characters. Stub provider-error scenarios
`status-429-retry` and `status-503-retry-date` return `responses/provider_error.json` at statuses
`429` and `503` with `X-Request-Id` values `synthetic-request-id-429` and
`synthetic-request-id-503` and `Retry-After` values `120` and
`Wed, 21 Oct 2026 07:28:00 GMT`; `status-429-retry-invalid` and
`status-429-retry-oversized` return status `429` with `Retry-After: soon` and a `100`-digit
`Retry-After`; `status-500-retry` returns status `500` with `Retry-After: 120`. The provider
error fixture contains `provider-secret-marker`, `https://provider.invalid/account-9876`.

**When.** `gateway-check` sends an accepted `success_chat` request under each success stub
scenario and under each provider-error stub scenario.

**Then.** The responses and their counters establish these relations:

1. Under `headers-x-request-id-valid` the response status is `200`, the body bytes equal
   `responses/success.json`, exactly one `X-Request-Id` header carries
   `synthetic-request-id-200`, `Retry-After` is absent, exactly one `Content-Type` is
   `application/json` and exactly one `Content-Length` equals the decimal body byte count, the
   credential lookup count and stub request count each increase by exactly `1`, the upstream
   request is the single forwarded `POST`, and every forbidden header is absent under the
   forbidden-header detector described below.
1. Under `headers-x-request-id-invalid` and `headers-x-request-id-oversized` the response status
   is `200`, the body bytes equal `responses/success.json`, zero `X-Request-Id` headers are
   relayed, `Retry-After` is absent, `Content-Type` is exactly one `application/json`,
   `Content-Length` is exactly one decimal body byte count, and the credential lookup count and
   stub request count each increase by exactly `1`.
1. Under `status-429-retry` and `status-503-retry-date` the response preserves status `429` or
   `503`, `error.code == "synthetic_provider_code"`, `error.type ==
   "invalid_request_error"` for `429` and `"server_error"` for `503`, `error.param == null` and a
   non-empty message; exactly one `X-Request-Id` carries the upstream value unchanged, exactly
   one `Retry-After` carries `120` or `Wed, 21 Oct 2026 07:28:00 GMT` unchanged, `Content-Type`
   is exactly one `application/json`, `Content-Length` is exactly one decimal body byte count,
   the credential lookup count and stub request count each increase by exactly `1`, and the body
   contains no `provider-secret-marker`, `provider.invalid` or `account-9876` under detectors
   whose affirmative controls fire on `responses/provider_error.json`.
1. Under `status-429-retry-invalid` and `status-429-retry-oversized` the response preserves
   status `429`, `error.code == "synthetic_provider_code"`, `error.type ==
   "invalid_request_error"` and `error.param == null`; `Retry-After` and `X-Request-Id` are
   absent, `Content-Type` is exactly one `application/json`, `Content-Length` is exactly one
   decimal body byte count, the credential lookup count and stub request count each increase by
   exactly `1`, and no provider body marker, URL or account detail appears.
1. Under `status-500-retry` the response preserves status `500`, `error.code ==
   "synthetic_provider_code"`, `error.type == "server_error"` and `error.param == null`;
   `Retry-After` and `X-Request-Id` are absent even though the upstream sent a valid
   `Retry-After`, `Content-Type` is exactly one `application/json`, `Content-Length` is exactly
   one decimal body byte count, the credential lookup count and stub request count each increase
   by exactly `1`, and no provider body marker, URL or account detail appears.
1. Every error body in this group contains neither the caller bearer nor the provider secret
   under the same substring detector that fires on the two affirmative `Authorization: Bearer`
   control strings.
1. In each success row, the response-header detectors used for the header assertions fire on a
   synthetic parsed response carrying one `X-Request-Id` and one `Retry-After`, and the
   forbidden-header detector returns `true` on a synthetic head carrying each of `set-cookie`,
   `location`, `www-authenticate`, `x-powered-by`, `x-upstream-route`, `transfer-encoding` and
   `content-encoding` and `false` on an allowed-only head.

**Why.** Success responses relay only a bounded visible-ASCII request identifier and never a
`Retry-After`, while provider errors relay only validated header values on the statuses where
they are meaningful, dropping invalid, oversized and ineligible values.

**Scenarios and group.** `forward-x-request-id-valid`, `forward-x-request-id-invalid`,
`forward-x-request-id-oversized`, `upstream-status-429-retry`,
`upstream-status-503-retry-date`, `upstream-status-429-retry-invalid`,
`upstream-status-429-retry-oversized`, `upstream-status-500-retry`; groups `headers` and
`forwarding` for the success rows and `upstream-errors` for the provider-error rows.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh
forward-x-request-id-valid forward-x-request-id-invalid forward-x-request-id-oversized
upstream-status-429-retry upstream-status-503-retry-date upstream-status-429-retry-invalid
upstream-status-429-retry-oversized upstream-status-500-retry`

### GC7 — Every upstream, credential-store and capacity failure returns a bounded sanitised provider-shaped error with no provider payload or secret leakage

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback response status and parsed error envelope, raw downstream response body
bytes, stub scenario script and recorded request count, credential-store mode and lookup
counter, and response/error fixture bytes for detector positive controls.

**Given.** Stub scenarios: `provider-error` returns HTTP `200` with body
`responses/provider_error.json`; `status-400`, `status-422`, `status-429`, `status-500` and
`status-503` return the same body at those statuses; `status-401` and `status-403` return the
same body at those statuses; `status-422-type-only` returns
`responses/provider_error_type_only.json` at status `422`; `status-400-unsafe-code` returns
`responses/provider_error_bad_code.json` at status `400`; `status-500-long-code` returns
`responses/provider_error_long_code.json` at status `500`; the retry-header scenarios are
detailed in GC6a; `malformed` returns HTTP `200` with `responses/malformed.json`; `oversized`
returns HTTP `200` with a body exceeding `maxResponseBytes`; `deadline` withholds the response
beyond `exchangeDeadlineMs`. The provider error fixture contains `provider-secret-marker`,
`https://provider.invalid/account-9876`; the malformed fixture contains
`not-valid-json-provider-marker`; the oversized body contains `oversized-synthetic`. Credential
store modes are `missing`, `refused` and `throw`. Secret-detector positive controls are the two
`Authorization: Bearer ...` control strings and the fixture containment controls.

**When.** `gateway-check` sends an accepted `success_chat` request under each of the stub
scenarios and under each credential-store failure mode, and the capacity refusal sends a second
in-flight request under `slow-success` (GC5).

**Then.** Each failure method returns a provider-shaped envelope with a non-empty message and
safe status/type/code/param, and no raw provider payload or secret leaks:

1. `upstream-provider-error` (an HTTP `200` error object) returns status `502`,
   `error.code == "upstream_failed"`, `error.type == "server_error"`, `error.param == null`,
   with credential lookup count `+1` and stub request count `+1`; the response body bytes do
   not contain `provider-secret-marker`, `provider.invalid` or `account-9876` while the
   provider-error fixture `responses/provider_error.json` contains them under the same
   detector; `X-Request-Id` and `Retry-After` are absent.
1. Safe non-200 upstream provider statuses other than `401` and `403` (`400`, `422`, `429`,
   `500`, `503`) preserve the exact status, a generic non-empty message, `error.type ==
   "invalid_request_error"` below `500` and `error.type == "server_error"` at or above `500`,
   `error.param == null`, and `error.code` equal to the bounded safe provider code-or-type
   defined in GC7a; credential lookup count and stub request count each increase by exactly
   `1`; the response body contains no provider marker, URL or account detail; `X-Request-Id`
   and `Retry-After` are absent when the upstream sent neither.
1. Upstream `401` and `403` each map to status `502`,
   `error.code == "upstream_credential_failed"`, `error.type == "server_error"`,
   `error.param == null` and never to caller status `401` or `403`, with credential lookup
   count and stub request count each increasing by exactly `1` and no provider marker, URL or
   account detail in the body.
1. `malformed` returns status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, with lookup count `+1` and stub
   request count `+1`; the response body does not contain `not-valid-json-provider-marker`
   while `responses/malformed.json` does.
1. `oversized` returns status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, with lookup count `+1` and stub
   request count `+1`; the response body does not contain `oversized-synthetic`.
1. `deadline` returns status `504`, `error.code == "upstream_deadline_exceeded"`,
   `error.type == "server_error"`, `error.param == null`, with lookup count `+1` and stub
   request count `+1`.
1. Each credential-store failure (`missing`, `refused`, `throw`) returns status `500`,
   `error.code == "provider_credential_failed"`, `error.type == "server_error"`,
   `error.param == null`, with credential lookup count `+1` and stub request count unchanged.
1. Every error response carries exactly one `Content-Type: application/json` and exactly one
   `Content-Length` equal to the decimal body byte count, and every error response body in the
   suite contains neither the provider secret nor the caller bearer under the same substring
   detector that returns `true` on the two affirmative control strings.

**Why.** Every upstream, credential and capacity failure is closed and sanitised into the
provider-shaped envelope without leaking provider bodies, URLs, account details or credentials,
while provider credentials only ever appear on the upstream leg; safe provider statuses keep
their status and bounded code-or-type as detailed in GC7a.

**Scenarios and group.** `upstream-provider-error`, `upstream-status-400`,
`upstream-status-422`, `upstream-status-429`, `upstream-status-422-type-only`,
`upstream-status-400-unsafe-code`, `upstream-status-401`, `upstream-status-403`,
`upstream-status-500`, `upstream-status-500-long-code`, `upstream-status-503`,
`upstream-status-429-retry`, `upstream-status-503-retry-date`,
`upstream-status-429-retry-invalid`, `upstream-status-429-retry-oversized`,
`upstream-status-500-retry`, `upstream-malformed`, `upstream-deadline`, `upstream-oversized`,
`upstream-transport`, `credential-missing`, `credential-refused`, `credential-throws`,
`credential-ordering`, `capacity`; groups `upstream-errors` and `credential`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh upstream-provider-error
upstream-status-400 upstream-status-422 upstream-status-429 upstream-status-422-type-only
upstream-status-400-unsafe-code upstream-status-401 upstream-status-403 upstream-status-500
upstream-status-500-long-code upstream-status-503 upstream-status-429-retry
upstream-status-503-retry-date upstream-status-429-retry-invalid
upstream-status-429-retry-oversized upstream-status-500-retry upstream-malformed
upstream-deadline upstream-oversized upstream-transport credential-missing credential-refused
credential-throws credential-ordering capacity`

### GC7a — Safe upstream provider statuses preserve their exact status and bounded safe code-or-type while upstream 401 and 403 map to a gateway credential failure

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check` and the scripted loopback
HTTPS upstream stub, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback response status and parsed error envelope, response body bytes, the
stub's scripted status and provider error fixture, its recorded request count, and the check's
credential-store lookup counter.

**Given.** Stub `status-400`, `status-422`, `status-429`, `status-500` and `status-503` return
`responses/provider_error.json` at those statuses, whose parsed provider error has `code ==
"synthetic_provider_code"` and `type == "synthetic_provider_error"`. Stub `status-422-type-only`
returns HTTP `422` with
`responses/provider_error_type_only.json`, whose provider error has no `code` and `type ==
"synthetic_provider_type"`. Stub `status-400-unsafe-code` returns HTTP `400` with
`responses/provider_error_bad_code.json`, whose `code` is `bad code <script> marker`. Stub
`status-500-long-code` returns HTTP `500` with `responses/provider_error_long_code.json`, whose
`code` is `84` characters long. Stub `status-401` and `status-403` return HTTP `401` and `403`
with `responses/provider_error.json`. Every provider error fixture contains
`provider-secret-marker`, `provider.invalid` and `account-9876`.

**When.** `gateway-check` sends an accepted `success_chat` request under each of those stub
scenarios.

**Then.** The responses establish these relations:

1. For `status-400`, `status-422`, `status-429`, `status-500` and `status-503`, the response
   preserves the exact upstream status, has a generic non-empty `error.message`,
   `error.type == "invalid_request_error"` for statuses below `500` and `error.type ==
   "server_error"` for statuses at or above `500`, `error.param == null`, and
   `error.code == "synthetic_provider_code"` from the provider code matching the safe alphabet
   `[A-Za-z0-9_.-]` within `64` characters.
1. For `status-422-type-only` the response preserves status `422`, has a generic non-empty
   message, `error.type == "invalid_request_error"`, `error.param == null`, and
   `error.code == "synthetic_provider_type"` taken from the provider type when the provider
   sent no code and the type matches the safe alphabet and length bound.
1. For `status-400-unsafe-code` and `status-500-long-code` the response preserves status `400`
   and `500` with `error.type == "invalid_request_error"` and `"server_error"` respectively,
   `error.param == null`, and `error.code == "upstream_error"` because the provider code fails
   the safe alphabet or `64`-character bound.
1. For `status-401` and `status-403` the response has status `502`,
   `error.code == "upstream_credential_failed"`, `error.type == "server_error"`,
   `error.param == null` and a non-empty message, never status `401` or `403`.
1. Every scenario dispatches exactly once: the credential lookup count increases by exactly `1`
   and the stub request count increases by exactly `1`; `X-Request-Id` and `Retry-After` are
   absent, under detectors that fire on a synthetic parsed response carrying both headers, when
   the upstream sent none; exactly one `Content-Type: application/json` and exactly one
   `Content-Length` equal to the decimal body byte count appear; the response body contains
   none of `provider-secret-marker`, `provider.invalid`, `account-9876`, the caller bearer or
   the provider secret under substring detectors that fire on the provider error fixtures and
   the two affirmative `Authorization: Bearer` control strings.

**Why.** Safe upstream provider errors keep their status and bounded safe code-or-type without
mirroring provider messages or payloads, while provider authentication and authorisation
rejections become a gateway-side credential failure rather than a caller `401` or `403`.

**Scenarios and group.** `upstream-status-400`, `upstream-status-422`,
`upstream-status-429`, `upstream-status-422-type-only`, `upstream-status-400-unsafe-code`,
`upstream-status-401`, `upstream-status-403`, `upstream-status-500`,
`upstream-status-500-long-code`, `upstream-status-503`; groups `upstream-errors` and
`credential` (the `401` and `403` rows).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh upstream-status-400
upstream-status-422 upstream-status-429 upstream-status-422-type-only
upstream-status-400-unsafe-code upstream-status-401 upstream-status-403 upstream-status-500
upstream-status-500-long-code upstream-status-503`

### GC8 — The gateway closure and manifest use the pinned server and direct-client packages with no OTel, core and client stay unchanged, and the route serves finite and streaming responses

**Actor.** The `gateway-import-closure-check` executable run by `tests/gateway/run.sh`, the
existing `client-check` closure run by `tests/client/run.sh`, and the raw loopback HTTP/1.1
client inside `gateway-check`.

**Boundary.** The compiler-resolved module closure and materialized `lake-manifest.json` of
`packages/gateway-leanin`; the existing client package's closure; the repository diff of the
core, client, build and existing-test paths against revision
`a6dc8bdac1db6d08d584c14c3f585016d59cf0cf`; and loopback requests to the route.

**Given.** The gateway package declares library modules under `LlmGatewayLeanin/` and check
modules under `check/`, with requirements on the root core by path `../..`, the direct client
by path `../client-leanin`, and the pinned `leanin`, `http`, `http-server-leanin`,
`transport-leanin` and inherited `sc_tls` dependencies; the route is configured as in GC1.

**When.** `tests/gateway/run.sh closure` executes the compiler-resolved closure/manifest
check; `tests/client/run.sh closure` executes the existing client closure check; the diff
check compares the existing core/client/build/test paths with the revision above; and
`gateway-check` sends the `stream: true` fixture and an accepted `success_chat` request.

**Then.** The checks establish these relations:

1. Module discovery finds the package root `LlmGatewayLeanin`, library modules including
   `LlmGatewayLeanin.Route`, `LlmGatewayLeanin.Error`, `LlmGatewayLeanin.Handoff` and
   `LlmGatewayLeanin.Delivery`, and check modules including `ImportClosureCheck`; the compiler
   resolution of every discovered module contains `LlmGatewayLeanin`,
   `LlmGatewayLeanin.Delivery`, `LlmGatewayLeanin.Handoff`, `LlmGatewayLeanin.Route`,
   `HttpServerLeanin`, `LlmClientLeanin`, `Llm`, `Http.Value` and `LeanIn.Runtime.Basic`.
1. The transitive closure contains no module whose name starts with `LlmOtel` or `Otel`, or
   equals `LeanIn.Otel` or starts with `LeanIn.Otel.`, under a forbidden-module detector that
   returns `true` on `LlmOtel`, `Otel.Tracer` and `LeanIn.Otel.Metric` and `false` on
   `LlmGatewayLeanin`, `LlmGatewayLeanin.Route`, `HttpServerLeanin`, `Http.Server`,
   `ImportClosureCheck`, `Llm` and `LlmClientLeanin` negative controls.
1. The materialized manifest contains the git-pinned entries: `leanin` url
   `https://github.com/scidonia/leanin`, inputRev `v0.37.0`, rev
   `2e26b6a4ba14334a3b6ccef70828019dda986a52`; `http` url
   `https://github.com/scidonia/sc-http-lean.git`, inputRev `v0.37.0`, rev
   `ee7b6633fe11a0d0e754cdb1200ddca83d383b18` with no subdirectory; `«http-server-leanin»`
   the same url and rev with subDir `packages/http-server-leanin`; `«transport-leanin»` the
   same url and rev with subDir `packages/transport-leanin`; inherited `sc_tls` url
   `https://github.com/scidonia/sc-tls-lean.git`, inputRev `v0.9.0`, rev
   `d6496a88f9a08288b9fb418a40144095175deb86`; root `«leanin-llm»` type `path`, dir `../..`,
   inherited `false`; and `«client-leanin»` type `path`, dir `../client-leanin`, inherited
   `false`; and no manifest package entry contains an OTel token (`otel`, `http-otel`,
   `leanin-otel-api`).
1. `gateway-import-closure-check` exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the existing client closure
   check exits `0` and reports its closure assertions passing; `git diff --stat` against
   `a6dc8bdac1db6d08d584c14c3f585016d59cf0cf` for `Llm`, `lakefile.lean`,
   `lake-manifest.json`, `flake.nix`, `packages/client-leanin`, `tests/core`, `tests/client`,
   `tests/handoff` and `tests/gate` is empty.
1. The route accepts the `stream: true` fixture as a streaming response: status `200`, exactly
   one `Content-Type: text/event-stream`, server-owned `Transfer-Encoding: chunked` with a valid
   terminal chunk and no `Content-Length`, only the streaming allowlist headers
   `{content-type, transfer-encoding, connection, x-request-id}` with
   `X-Request-Id: synthetic-request-id-stream`, decoded response body bytes equal
   `responses/stream_success.sse` byte-for-byte, credential lookup count and stub request count
   each increased by exactly `1`, and the captured upstream request is a single `POST` to
   `/chat/completions` with `Accept: text/event-stream` and body bytes equal
   `requests/stream_true.json` byte-for-byte; the accepted finite control request returns status
   `200` with body bytes equal `responses/success.json`, exactly one `Content-Length` equal to
   its decimal body byte count and no `Transfer-Encoding` header.

**Why.** The gateway builds on the pinned server and direct-client packages without adding
telemetry to itself or any dependency to the root core and client, existing areas stay
unchanged, and the route serves both finite and chunked streaming responses.

**Scenarios and group.** `closure` (gateway import closure/manifest check); the route rows are
pinned by `admission` (streaming acceptance) and `forwarding` (finite framing), and the existing
client closure by `tests/client/run.sh closure`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh closure` together with
`flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh closure`
and `git diff --stat
a6dc8bdac1db6d08d584c14c3f585016d59cf0cf -- Llm lakefile.lean lake-manifest.json flake.nix
packages/client-leanin tests/core tests/client tests/handoff tests/gate`; the route rows
re-run with `nix develop "path:$PWD" -c bash tests/gateway/run.sh admission forwarding`.
