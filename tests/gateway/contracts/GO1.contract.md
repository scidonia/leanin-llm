# Loopback OpenAI gateway ingress behavior

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` route over a
loopback HTTP/1.1 server on `127.0.0.1` with the exact request target
`POST /openai/v1/chat/completions`. `tests/gateway/run.sh` builds the gateway library and its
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
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai closure
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GO1 — An OpenAI deployment on the loopback route admits only exact POST /openai/v1/chat/completions requests, resolves its OpenAI credential after authentication and admission, forwards one finite POST /v1/chat/completions with the OpenAI secret, and classifies provider errors and malformed upstream bodies without leaking provider or caller secrets

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, invoked by
`tests/gateway/run.sh`, sending one raw HTTP request per probe over loopback TCP to the route
at `127.0.0.1:<port>`; the scripted loopback HTTPS upstream stub `tests/gateway/upstream-stub.bun.js`
recording every received request; the DeepSeek-typed and OpenAI-typed credential-store lookup
counters inside `gateway-check`; and the `gateway-import-closure-check` executable.

**Boundary.** A loopback TCP request to the route at `127.0.0.1:<port>` and the parsed HTTP
response (status, headers, body bytes) plus provider-shaped error envelope; the stub's recorded
upstream requests (method, path, host, Authorization value and count, Content-Type,
Content-Length, Accept, header count and names, body bytes) and its request count; the DeepSeek
and OpenAI credential lookup counters; and the compiler-resolved import-closure output.

**Given.** The route is configured with the synthetic OpenAI deployments `openai-chat-main`
(provider `openai`, requested and upstream model `gpt-synthetic-gateway`, desired stub loopback
origin, credential ref `synthetic-gateway`) and `openai-rewrite-main` (provider `openai`,
requested `gpt-synthetic-rewrite`, upstream `gpt-synthetic-other`, same origin), together with
the DeepSeek deployments; synthetic static caller bearer `synthetic-gateway-caller-bearer`;
synthetic OpenAI provider secret `sk-synthetic-gateway-openai-key`; request body bound
`maxBodyBytes := 512`; and credential stores that count deepseek- and OpenAI-typed lookups and
return the synthetic secrets, with the OpenAI store selectable among modes `ok`, `missing`,
`refused` and `throw`. The request fixtures are `requests/openai_success_chat.json`,
`requests/invalid_json.json`, `requests/non_object_root.json`, `requests/duplicate_nested_key.json`,
`requests/escaped_duplicate_key.json`, `requests/routing_override.json`,
`requests/privileged_mode.json`; the response fixtures are `responses/openai_success.json`,
`responses/openai_provider_error.json`, `responses/openai_provider_error_type_only.json`,
`responses/openai_provider_error_bad_code.json`,
`responses/openai_provider_error_long_code.json` and `responses/malformed.json`. The
exact-limit and over-limit OpenAI bodies are the same `gpt-synthetic-gateway` JSON request padded
with ASCII spaces to exactly `512` bytes and `513` bytes. `run.sh` first builds the gateway
library and both executables.

**When.** `gateway-check` sends separate raw HTTP/1.1 requests to the route: each route, auth,
admission, deployment, credential, finite-success, upstream-error and malformed-upstream probe
listed below, plus the closure check run separately.

**Then.** Each request produces the named response and counters, where every refusal leaves the
DeepSeek lookup count, OpenAI lookup count and stub request count unchanged (`+0` each), an
accepted request increases only the OpenAI lookup count by `1` and the stub request count by
`1` while the DeepSeek lookup count stays unchanged (`+0`), and every error envelope has
`Content-Type: application/json`, a single `Content-Length` equal to its body byte count, a
non-empty `error.message`, absent caller bearer and provider secret with same-run detector
controls, and the relations below:

1. **Route (`openai-route`).** `GET /openai/v1/chat/completions` returns status `405`,
   `error.code == "method_not_allowed"`, `error.type == "invalid_request_error"`,
   `error.param == null`; `POST` with `HTTP/1.0` returns status `400`,
   `error.code == "invalid_request"`, `error.param == "version"`; each of
   `/openai/v1/chat/completions?api-version=1`, `/openai/v1/chat/completions/`,
   `/openai/v1/other`, `/v1/chat/completions` and `/openai/v1/completions` returns status `404`,
   `error.code == "route_not_found"`, `error.param == null`; an added `X-Forwarded-For` returns
   status `400`, `error.code == "unsupported_header"`, `error.param == "x-forwarded-for"`; a
   duplicate `Content-Type` returns status `400`, `error.code == "unsupported_header"`,
   `error.param == "content-type"`; missing and `text/plain` `Content-Type` return status `415`,
   `error.code == "unsupported_media_type"`, `error.param == null`; each of those refusals
   leaves all three counters unchanged (`+0`). `Content-Type: application/json; charset=utf-8`
   is accepted: status `200`, response body bytes equal `responses/openai_success.json`, exactly
   one `Content-Type: application/json` and one `Content-Length` equal to its body byte count,
   no forbidden response headers, OpenAI lookup `+1`, DeepSeek lookup `+0`, stub request `+1`,
   the OpenAI provider secret absent from the response body with a same-run detector control on
   `Authorization: Bearer sk-synthetic-gateway-openai-key`, and the single captured upstream
   request is `POST /v1/chat/completions` on `127.0.0.1:<stubPort>` with
   `Authorization: Bearer sk-synthetic-gateway-openai-key` with exactly `1` Authorization
   header, `Content-Type: application/json`, `Accept: application/json`, `Content-Length` equal
   to the decimal size of `requests/openai_success_chat.json`, header count `5` over exactly
   `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept`, body bytes equal to
   `requests/openai_success_chat.json` byte-for-byte, and upstream Authorization lacking the
   caller bearer while the same detector fires on the caller-bearer control string.
1. **Auth (`openai-auth`).** Missing `Authorization`, duplicated `Authorization` (valid bearer
   plus a wrong bearer), malformed `Authorization: Basic synthetic` and a wrong bearer each
   return status `401`, `error.code == "unauthorized"`, `error.type == "authentication_error"`,
   `error.param == null`, leaving the counters unchanged (`+0`); the missing-authorization
   request carrying the `requests/invalid_json.json` body also returns status `401` with
   `error.code == "unauthorized"`, establishing that authentication precedes body admission. A
   valid admitted request whose `Authorization` is `Bearer synthetic-gateway-caller-bearer`
   returns status `200`, response body bytes equal `responses/openai_success.json`, OpenAI
   lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and a single upstream
   `POST /v1/chat/completions` with `Authorization: Bearer sk-synthetic-gateway-openai-key` and
   body bytes equal to `requests/openai_success_chat.json` byte-for-byte.
1. **Admission and body bounds (`openai-admission`).** `requests/invalid_json.json` returns
   status `400`, `error.code == "invalid_json"`, `error.type == "invalid_request_error"`,
   `error.param == null`; `requests/non_object_root.json` returns status `400`,
   `error.code == "invalid_body"`, `error.param == null`; `requests/duplicate_nested_key.json`
   and `requests/escaped_duplicate_key.json` each return status `400`,
   `error.code == "duplicate_json_key"`, `error.param == null`;
   `requests/routing_override.json` returns status `400`,
   `error.code == "routing_override_forbidden"`, `error.param == "base_url"`;
   `requests/privileged_mode.json` returns status `400`, `error.code == "unsupported_mode"`,
   `error.param == "web_search"`; an empty body returns status `400`,
   `error.code == "empty_body"`, `error.param == null`; each of those refusals leaves all three
   counters unchanged (`+0`). The exact `512`-byte padded body is accepted: status `200`,
   response body bytes equal `responses/openai_success.json`, OpenAI lookup `+1`, DeepSeek
   lookup `+0`, stub request `+1`, and the upstream body bytes equal the exact `512`-byte
   ingress bytes byte-for-byte. The `513`-byte padded body returns status `413` with no
   credential lookup and no upstream request; the chunked `513`-byte body closes the connection
   without an HTTP response status (parsed `status == 0`) with no credential lookup and no
   upstream request; a valid chunked body carrying the trailer `X-Synthetic-Trailer: inert`
   returns status `400`, `error.code == "invalid_request"`,
   `error.type == "invalid_request_error"`, `error.param == "trailer"`, with no credential
   lookup and no upstream request.
1. **Deployment (`openai-deployment`).** The configured `gpt-synthetic-gateway` request is
   accepted: status `200`, response body bytes equal `responses/openai_success.json`, OpenAI
   lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream
   `POST /v1/chat/completions` with `Authorization: Bearer sk-synthetic-gateway-openai-key` and
   body bytes equal `requests/openai_success_chat.json`. A request whose model is
   `gpt-synthetic-unknown` returns status `404`, `error.code == "deployment_not_found"`,
   `error.type == "invalid_request_error"`, `error.param == null`; a request whose model is
   `gpt-synthetic-rewrite` returns status `400`,
   `error.code == "model_rewrite_unsupported"`, `error.type == "invalid_request_error"`,
   `error.param == null`; both refusals leave all three counters unchanged (`+0`).
1. **Credential boundary (`openai-credential`).** With the OpenAI store in `missing`, `refused`
   or `throw` mode, a valid request returns status `500`,
   `error.code == "provider_credential_failed"`, `error.type == "server_error"`,
   `error.param == null`, with DeepSeek lookup `+0`, OpenAI lookup `+1`, stub request `+0`, and
   the OpenAI provider secret absent from the response body with its detector control. With
   mode `ok`, requests with missing authorization, the `requests/invalid_json.json` body, and
   the unknown `gpt-synthetic-unknown` model return respectively status `401`
   (`unauthorized`), status `400` (`invalid_json`) and status `404`
   (`deployment_not_found`), and all three leave the DeepSeek lookup count, OpenAI lookup count
   and stub request count unchanged (`+0`), showing no credential lookup before authentication,
   admission or deployment planning; a valid request then returns status `200`, response body
   bytes equal `responses/openai_success.json`, OpenAI lookup `+1`, DeepSeek lookup `+0`, stub
   request `+1`, and one upstream `POST /v1/chat/completions` with the OpenAI secret and body
   bytes equal to `requests/openai_success_chat.json`.
1. **Finite success (`openai-finite-success`).** A valid request returns status `200`,
   response body bytes equal `responses/openai_success.json`, the OpenAI provider secret absent
   from the response body with its detector control, OpenAI lookup `+1`, DeepSeek lookup `+0`,
   stub request `+1`, and one upstream `POST /v1/chat/completions` with header count `5` over
   exactly `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept`,
   `Content-Length` equal to the decimal size of `requests/openai_success_chat.json`,
   `Accept: application/json`, `Authorization: Bearer sk-synthetic-gateway-openai-key`, and
   body bytes equal to `requests/openai_success_chat.json` byte-for-byte.
1. **Provider error classification (`openai-upstream-error`, `openai-upstream-status-400`,
   `openai-upstream-status-422`, `openai-upstream-status-429`,
   `openai-upstream-status-422-type-only`, `openai-upstream-status-400-unsafe-code`,
   `openai-upstream-status-401`, `openai-upstream-status-403`, `openai-upstream-status-500`,
   `openai-upstream-status-500-long-code`, `openai-upstream-status-503`,
   `openai-upstream-status-429-retry`, `openai-upstream-status-503-retry-date`,
   `openai-upstream-status-429-retry-invalid`,
   `openai-upstream-status-429-retry-oversized`, `openai-upstream-status-500-retry`).** Each row
   returns exactly one upstream `POST /v1/chat/completions` with
   `Authorization: Bearer sk-synthetic-gateway-openai-key` and body bytes equal to
   `requests/openai_success_chat.json`, OpenAI lookup `+1`, DeepSeek lookup `+0`, and the named
   response with `error.param == null`: the `200` in-band provider error body
   (`openai-upstream-error`) returns status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`; upstream status `400`, `422` and `429` return that same
   status with `error.code == "synthetic_openai_code"`,
   `error.type == "invalid_request_error"`; upstream status `500` and `503` return that same
   status with `error.code == "synthetic_openai_code"`, `error.type == "server_error"`; the
   type-only `422` row returns status `422`, `error.code == "synthetic_openai_type"`,
   `error.type == "invalid_request_error"`; the unsafe-code `400` row returns status `400`,
   `error.code == "upstream_error"`, `error.type == "invalid_request_error"`; the long-code
   `500` row returns status `500`, `error.code == "upstream_error"`,
   `error.type == "server_error"`; upstream status `401` and `403` each return status `502`,
   `error.code == "upstream_credential_failed"`, `error.type == "server_error"`. The
   `429-retry` row relays exactly `X-Request-Id: synthetic-openai-request-id-429` and
   `Retry-After: 120`; the `503-retry-date` row relays exactly
   `X-Request-Id: synthetic-openai-request-id-503` and
   `Retry-After: Wed, 21 Oct 2026 07:28:00 GMT`; the `429-retry-invalid`,
   `429-retry-oversized` and `500-retry` rows carry neither `Retry-After` nor `X-Request-Id`.
   For every row the OpenAI provider secret, `provider-secret-marker`, `provider.invalid` and
   `account-9876` are absent from the response body, with same-run detector controls on the
   secret control string and on `responses/openai_provider_error.json` containing
   `provider-secret-marker`.
1. **Malformed upstream 200 (`openai-upstream-malformed`).** An upstream `200` carrying the
   malformed JSON body returns status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, with OpenAI lookup `+1`, DeepSeek
   lookup `+0`, one upstream `POST /v1/chat/completions` carrying the OpenAI credential and
   body bytes equal to `requests/openai_success_chat.json`; the OpenAI provider secret and
   `not-valid-json-provider-marker` are absent from the response body with same-run detector
   controls on the secret control string and on `responses/malformed.json` containing
   `not-valid-json-provider-marker`; the response carries neither `Retry-After` nor
   `X-Request-Id`.
1. The closure check exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the scenario run exits `0` and
   prints `PASS gateway`, with `failed_assertions=0` and `check_passed=true`.

**Why.** The loopback route admits the OpenAI ingress target only under its exact method,
version, target, header policy and JSON body rules, authenticates before admission, resolves
the OpenAI credential only after planning a known deployment, forwards one finite upstream
request with the OpenAI secret and unchanged ingress bytes, classifies upstream failures into
sanitized provider-shaped envelopes with bounded retry metadata, and keeps both provider and
caller secrets out of downstream bytes.

**Scenarios and group.** `openai-route`, `openai-auth`, `openai-admission`, `openai-deployment`,
`openai-credential`, `openai-finite-success`, `openai-upstream-error`,
`openai-upstream-status-400`, `openai-upstream-status-422`, `openai-upstream-status-429`,
`openai-upstream-status-422-type-only`, `openai-upstream-status-400-unsafe-code`,
`openai-upstream-status-401`, `openai-upstream-status-403`, `openai-upstream-status-500`,
`openai-upstream-status-500-long-code`, `openai-upstream-status-503`,
`openai-upstream-status-429-retry`, `openai-upstream-status-503-retry-date`,
`openai-upstream-status-429-retry-invalid`, `openai-upstream-status-429-retry-oversized`,
`openai-upstream-status-500-retry`, `openai-upstream-malformed`; group `openai` (all 23).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-route openai-auth
openai-admission openai-deployment openai-credential openai-finite-success
openai-upstream-error openai-upstream-status-400 openai-upstream-status-422
openai-upstream-status-429 openai-upstream-status-422-type-only
openai-upstream-status-400-unsafe-code openai-upstream-status-401
openai-upstream-status-403 openai-upstream-status-500
openai-upstream-status-500-long-code openai-upstream-status-503
openai-upstream-status-429-retry openai-upstream-status-503-retry-date
openai-upstream-status-429-retry-invalid openai-upstream-status-429-retry-oversized
openai-upstream-status-500-retry openai-upstream-malformed closure`
