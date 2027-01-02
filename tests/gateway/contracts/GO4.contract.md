# Loopback OpenAI Responses gateway admission, dispatch and finite exchange behavior

The `packages/gateway-leanin` package serves loopback HTTP/1.1 requests for the DeepSeek and
OpenAI deployments over `127.0.0.1` with the exact ingress targets
`POST /deepseek/v1/chat/completions`, `POST /openai/v1/chat/completions` and
`POST /openai/v1/responses`. `tests/gateway/run.sh` builds the gateway library and its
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
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses closure
```

The `openai-responses` group runs all 42 Responses scenarios (23 admission, 9 streaming and
10 runtime); the focused Command below selects the 23 GO4 admission scenarios. Heavy build
series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GO4 — The loopback gateway admits exact POST /openai/v1/responses through operation-aware OpenAI dispatch, enforcing static authentication, ingress headers and media type, bounded body admission, deployment and credential resolution, and finite response/error classification with no credential or provider-prose leakage

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, invoked by
`tests/gateway/run.sh`, sending one raw HTTP request per probe over loopback TCP to the route at
`127.0.0.1:<port>`; the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js` recording every received request; the DeepSeek-typed and
OpenAI-typed credential-store lookup counters inside `gateway-check`; and the
`gateway-import-closure-check` executable.

**Boundary.** A loopback TCP request to the route at `127.0.0.1:<port>` and the parsed HTTP/1.1
response (status, headers, body bytes) plus provider-shaped error envelope; the stub's recorded
upstream request fields (`method`, `path`, `host`, `Authorization` value and count,
`Content-Type`, `Content-Length`, `Accept`, header names and count, body bytes) and request
count; the credential lookup counters (`lookups` and `openAILookups`); and the
compiler-resolved import-closure output.

**Given.** The route is configured with the synthetic deployments built by `buildDeployments`:
the existing DeepSeek deployments (`deepseek-chat-main`, `deepseek-reasoner-main`,
`deepseek-rewrite-main`, `deepseek-closed-main`), the existing OpenAI Chat deployments
(`openai-chat-main` model `gpt-synthetic-gateway`, `openai-rewrite-main`), and the OpenAI
Responses deployments `openai-responses-main` (provider `openai`, operation `.responses`,
requested and upstream model `gpt-synthetic-responses`, stub loopback origin, credential ref
`synthetic-gateway`) and `openai-responses-rewrite-main` (provider `openai`, operation
`.responses`, requested `gpt-synthetic-responses-rewrite`, upstream
`gpt-synthetic-responses-other`, same origin and credential ref). The static caller bearer is
`synthetic-gateway-caller-bearer`; the synthetic DeepSeek secret is
`sk-synthetic-gateway-provider-key` and the synthetic OpenAI secret is
`sk-synthetic-gateway-openai-key`; credential stores count DeepSeek- and OpenAI-typed lookups
and support modes `ok`, `missing`, `refused` and `throw`; the bounds are `maxBodyBytes := 512`,
`maxResponseBytes := 4096`, default `exchangeDeadlineMs := 1500`. The request fixtures are
`requests/openai_responses_finite.json`, `requests/openai_responses_unknown.json`,
`requests/openai_responses_rewrite.json`, `requests/openai_responses_routing_override.json`,
`requests/openai_responses_privileged_mode.json`,
`requests/openai_responses_invalid_input.json`, together with the existing controls
`requests/openai_success_chat.json`, `requests/invalid_json.json`,
`requests/non_object_root.json`, `requests/duplicate_nested_key.json` and
`requests/escaped_duplicate_key.json`. The response fixtures are
`responses/openai_responses_finite.json`, `responses/openai_responses_finite_no_usage.json`,
`responses/openai_responses_finite_tool_call.json`,
`responses/openai_responses_provider_error.json`,
`responses/openai_responses_provider_error_type_only.json`,
`responses/openai_responses_provider_error_bad_code.json`,
`responses/openai_responses_provider_error_long_code.json` and
`responses/openai_responses_malformed.json`, together with the existing controls
`responses/openai_success.json`, `responses/openai_provider_error.json` and
`responses/malformed.json`. The stub branches for these rows are the `openai-responses-*`
branches (`openai-responses-success`, `-no-usage`, `-tool-call`, `-provider-error`,
`-status-400/422/429/500/503`, `-status-422-type-only`, `-status-400-unsafe-code`,
`-status-500-long-code`, `-status-401/403`, `-status-429-retry`,
`-status-503-retry-date`, `-status-429-retry-invalid`, `-status-429-retry-oversized`,
`-status-500-retry`, `-malformed`). All fixtures and credentials are synthetic.
`run.sh` first builds the gateway library and both executables.

**When.** `gateway-check` sends separate raw HTTP/1.1 requests to the route: each route, auth,
admission, deployment, credential, finite-success, upstream-error and malformed-upstream probe
listed below, plus the closure check run separately. The focused command from the repository
root inside the pinned dev shell, under the heavy-build flock wrapper, is:

```bash
flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses-route openai-responses-auth openai-responses-admission openai-responses-deployment openai-responses-credential openai-responses-finite-success openai-responses-upstream-error openai-responses-upstream-status-400 openai-responses-upstream-status-422 openai-responses-upstream-status-429 openai-responses-upstream-status-422-type-only openai-responses-upstream-status-400-unsafe-code openai-responses-upstream-status-401 openai-responses-upstream-status-403 openai-responses-upstream-status-500 openai-responses-upstream-status-500-long-code openai-responses-upstream-status-503 openai-responses-upstream-status-429-retry openai-responses-upstream-status-503-retry-date openai-responses-upstream-status-429-retry-invalid openai-responses-upstream-status-429-retry-oversized openai-responses-upstream-status-500-retry openai-responses-upstream-malformed closure'
```

**Then.** The command exits `0`, each scenario emits its report with `check_passed=true`, the
run prints `PASS gateway` with `failed_assertions=0`, and closure prints
`gateway-leanin import closure check: all assertions passed`. Each refusal leaves the DeepSeek
lookup count, the OpenAI lookup count and the stub request count unchanged relative to its own
pre-probe snapshot; an accepted request increases only the OpenAI
lookup count by `1` and the stub request count by `1` (DeepSeek lookup unchanged `+0`), and
sends one upstream `POST /v1/responses` carrying exactly the five allowlisted headers `Host`,
`Authorization`, `Content-Type`, `Content-Length`, `Accept` (header count `5`, each name
present; no positional order is asserted), with
`Authorization: Bearer sk-synthetic-gateway-openai-key` and exactly one `Authorization` header,
`Content-Type: application/json`, `Accept: application/json`, `Content-Length` equal to the
decimal byte size of the ingress body fixture, and body bytes byte-identical to the ingress
body fixture. Every error envelope has `Content-Type: application/json`, one `Content-Length`
equal to its body byte count, non-empty `error.message`, `error.param` per row, and absence of
the caller bearer, the OpenAI provider secret and provider prose markers with same-run detector
controls. Every response binds status, fields, headers, counters and bytes to their intended
sources; the relations are:

1. **Route (`openai-responses-route`).** `GET /openai/v1/responses` returns status `405`,
   `error.code == "method_not_allowed"`, `error.type == "invalid_request_error"`,
   `error.param == null`; `POST` with `HTTP/1.0` returns status `400`,
   `error.code == "invalid_request"`, `error.param == "version"`; each of
   `/openai/v1/responses?api-version=1`, `/openai/v1/responses/`, `/openai/v1/other`,
   `/v1/responses`, `/anthropic/v1/messages`,
   `/azure/openai/deployments/synthetic/chat/completions`, `/openai/v1/completions` and
   `/openai/v1/embeddings` returns status `404`, `error.code == "route_not_found"`,
   `error.param == null`; an added `X-Forwarded-For` returns status `400`,
   `error.code == "unsupported_header"`, `error.param == "x-forwarded-for"`; a duplicate
   `Content-Type` returns status `400`, `error.code == "unsupported_header"`,
   `error.param == "content-type"`; missing and `text/plain` `Content-Type` return status `415`,
   `error.code == "unsupported_media_type"`, `error.param == null`; each of those refusals
   leaves all three counters unchanged. Request target
   `/openai/v1/responses` with `Content-Type: application/json; charset=utf-8` and
   `requests/openai_responses_finite.json` is accepted: status `200`, response body bytes equal
   `responses/openai_responses_finite.json` byte-for-byte, only allowlisted response headers,
   provider secret and caller bearer absent from the response body with same-run controls,
   OpenAI lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and the single upstream request
   is `POST /v1/responses` with exactly the five allowlisted headers (header count `5`, each of
   `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept` present), the OpenAI
   `Authorization`, `Accept: application/json`, and body bytes equal to
   `requests/openai_responses_finite.json` byte-for-byte.
1. **Auth (`openai-responses-auth`).** Missing `Authorization`, duplicated `Authorization`
   (valid bearer plus a wrong bearer), malformed `Authorization: Basic synthetic` and a wrong
   bearer on `POST /openai/v1/responses` each return status `401`, `error.code == "unauthorized"`,
   `error.type == "authentication_error"`, `error.param == null`, with the counters unchanged
   (`+0`); a missing-authorization request carrying `requests/invalid_json.json` also
   returns status `401` with `error.code == "unauthorized"`, establishing that authentication
   precedes body admission. A valid admitted request returns status `200` with response body
   bytes equal to `responses/openai_responses_finite.json` byte-for-byte, OpenAI lookup `+1`,
   DeepSeek lookup `+0`, stub request `+1`, and one upstream `POST /v1/responses` with the
   OpenAI credential and body bytes equal to `requests/openai_responses_finite.json`.
1. **Admission and body bounds (`openai-responses-admission`).**
   `requests/invalid_json.json` returns status `400`, `error.code == "invalid_json"`;
   `requests/non_object_root.json` returns status `400`, `error.code == "invalid_body"`;
   `requests/duplicate_nested_key.json` and `requests/escaped_duplicate_key.json` each return
   status `400`, `error.code == "duplicate_json_key"`;
   `requests/openai_responses_routing_override.json` returns status `400`,
   `error.code == "routing_override_forbidden"`, `error.param == "base_url"`;
   `requests/openai_responses_privileged_mode.json` returns status `400`,
   `error.code == "unsupported_mode"`, `error.param == "store"`;
   `requests/openai_responses_invalid_input.json` returns status `400`,
   `error.code == "invalid_parameter"`, `error.param == "input"`; an empty body returns status
   `400`, `error.code == "empty_body"`; each of those refusals leaves the counters unchanged
   (`+0`). A `512`-byte space-padded Responses body is accepted with status `200`,
   response body bytes equal to `responses/openai_responses_finite.json`, OpenAI lookup `+1`,
   DeepSeek lookup `+0`, stub request `+1`, and upstream body bytes equal to the exact
   `512`-byte ingress bytes byte-for-byte. A `513`-byte fixed-length body returns status `413`;
   a chunked `513`-byte body closes the connection without an HTTP response status (parsed
   status `0`); a valid chunked body with trailer `X-Synthetic-Trailer: inert` returns status
   `400`, `error.code == "invalid_request"`, `error.param == "trailer"`; each leaves the
   counters unchanged with no provider call.
1. **Deployment (`openai-responses-deployment`).** A request whose model is
   `gpt-synthetic-responses` is accepted: status `200`, response body bytes equal
   `responses/openai_responses_finite.json`, OpenAI lookup `+1`, DeepSeek lookup `+0`, stub
   request `+1`, and one upstream `POST /v1/responses` with the OpenAI credential and body bytes
   equal to `requests/openai_responses_finite.json`. A request whose model is
   `gpt-synthetic-responses-unknown` returns status `404`,
   `error.code == "deployment_not_found"`; a request whose model is
   `gpt-synthetic-responses-rewrite` returns status `400`,
   `error.code == "model_rewrite_unsupported"`; the Chat-only model `gpt-synthetic-gateway` on
   the Responses path returns status `404`, `error.code == "deployment_not_found"` (operation is
   part of deployment selection); all refusals leave the counters unchanged with no provider
   call.
1. **Credential boundary (`openai-responses-credential`).** With the OpenAI store in `missing`,
   `refused` or `throw` mode, a valid Responses request returns status `500`,
   `error.code == "provider_credential_failed"`, `error.type == "server_error"`,
   `error.param == null`, DeepSeek lookup `+0`, OpenAI lookup `+1`, stub request `+0`, and the
   provider secret absent from the response body with a same-run detector control. With mode
   `ok`, a missing-authorization request, an invalid-JSON request and an unknown-deployment
   request return respectively status `401` (`unauthorized`), status `400` (`invalid_json`) and
   status `404` (`deployment_not_found`), each leaving both lookup counts and the stub request
   count unchanged, showing no lookup before authentication, admission or deployment planning;
   a valid request then returns status `200`,
   response body bytes equal to `responses/openai_responses_finite.json`, OpenAI lookup `+1`,
   DeepSeek lookup `+0`, stub request `+1`, and one upstream `POST /v1/responses`.
1. **Finite success (`openai-responses-finite-success`).** Three rows against stub branches
   `openai-responses-success`, `openai-responses-no-usage` and `openai-responses-tool-call`
   each return status `200` with response body bytes equal to
   `responses/openai_responses_finite.json`, `responses/openai_responses_finite_no_usage.json`
   and `responses/openai_responses_finite_tool_call.json` respectively, the provider secret
   absent from the response body with a same-run detector control, OpenAI lookup `+1`, DeepSeek
   lookup `+0`, stub request `+1`, and one upstream `POST /v1/responses` with the OpenAI
   credential and body bytes equal to `requests/openai_responses_finite.json`.
1. **Provider error classification (`openai-responses-upstream-error`,
   `openai-responses-upstream-status-400`, `openai-responses-upstream-status-422`,
   `openai-responses-upstream-status-429`,
   `openai-responses-upstream-status-422-type-only`,
   `openai-responses-upstream-status-400-unsafe-code`,
   `openai-responses-upstream-status-401`, `openai-responses-upstream-status-403`,
   `openai-responses-upstream-status-500`,
   `openai-responses-upstream-status-500-long-code`,
   `openai-responses-upstream-status-503`,
   `openai-responses-upstream-status-429-retry`,
   `openai-responses-upstream-status-503-retry-date`,
   `openai-responses-upstream-status-429-retry-invalid`,
   `openai-responses-upstream-status-429-retry-oversized`,
   `openai-responses-upstream-status-500-retry`).** Each row makes exactly one upstream
   `POST /v1/responses` with the OpenAI credential and body bytes equal to
   `requests/openai_responses_finite.json`, OpenAI lookup `+1`, DeepSeek lookup `+0`, and
   returns the named response with `error.param == null`: the `200` in-band provider error body
   (`openai-responses-upstream-error`) returns status `502`,
   `error.code == "upstream_failed"`, `error.type == "server_error"`; upstream status `400`,
   `422` and `429` return that same status with
   `error.code == "synthetic_openai_responses_code"` and
   `error.type == "invalid_request_error"`; the type-only `422` row returns status `422`,
   `error.code == "synthetic_openai_responses_type"`,
   `error.type == "invalid_request_error"`; the unsafe-code `400` row returns status `400`,
   `error.code == "upstream_error"`, `error.type == "invalid_request_error"`; the long-code
   `500` row returns status `500`, `error.code == "upstream_error"`,
   `error.type == "server_error"`; upstream status `500` and `503` return that same status with
   `error.code == "synthetic_openai_responses_code"` and `error.type == "server_error"`;
   upstream status `401` and `403` each return status `502`,
   `error.code == "upstream_credential_failed"`, `error.type == "server_error"`. The
   `429-retry` row relays exactly `X-Request-Id: synthetic-responses-request-id-429` and
   `Retry-After: 120`; the `503-retry-date` row relays exactly `X-Request-Id:
   synthetic-responses-request-id-503` and `Retry-After: Wed, 21 Oct 2026 07:28:00 GMT`; the
   `429-retry-invalid`, `429-retry-oversized`, `500-retry` and every non-retry row carry
   neither `Retry-After` nor `X-Request-Id`. For every row the OpenAI provider secret and the
   provider prose markers `provider-secret-marker`, `provider.invalid` and `account-9876` are
   absent from the response body, with same-run detector controls on the provider secret
   control string and on `responses/openai_responses_provider_error.json` containing
   `provider-secret-marker`.
1. **Malformed upstream 200 (`openai-responses-upstream-malformed`).** An upstream `200`
   carrying `responses/openai_responses_malformed.json` returns status `502`,
   `error.code == "upstream_failed"`, `error.type == "server_error"`, `error.param == null`,
   with OpenAI lookup `+1`, DeepSeek lookup `+0`, one upstream
   `POST /v1/responses` with the OpenAI credential and body bytes equal to
   `requests/openai_responses_finite.json`; marker `not-valid-json-responses-marker` is absent
   from the response body with a positive detector control on the malformed fixture; the
   response carries neither `Retry-After` nor `X-Request-Id`.
1. **Closure.** `gateway-import-closure-check` exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the scenario run exits `0` and
   prints `PASS gateway`, with `failed_assertions=0` and `check_passed=true`.

**Why.** The gateway exposes the exact OpenAI Responses ingress target as an operation-aware
provider route, applies the same static authentication, header/media-type policy, bounded
native body, core Responses admission and equal-model deployment planning as the other routes,
resolves the OpenAI credential only after admission and planning, forwards one finite
`POST /v1/responses` with unchanged bytes, and classifies provider errors through the
operation-aware Responses finite parser while keeping credentials and provider prose out of
downstream bytes.

**Reachability and Base observation.** At base revision
`0142b047405d63f80f97b94ac69ff15bba2c2495`, `Reachability` for all 23 GO4 scenarios is
`new surface`. The intended external boundary is the loopback gateway ingress target
`POST /openai/v1/responses`, which is genuinely absent under any name at that revision. Absence
evidence observed on an isolated `git archive` copy of the base revision outside the
repository (the base archive's own `openai-unimplemented-targets`, `openai-finite-success` and
`openai-route` scenarios exited `0`): base `LlmGatewayLeanin/Config.lean` defines only
`chatCompletionsPath := "/deepseek/v1/chat/completions"` and
`openAIChatCompletionsPath := "/openai/v1/chat/completions"` (no `openAIResponsesPath`), base
`LlmGatewayLeanin/Policy.lean` `checkHead` accepts only those two exact targets and throws
`.routeNotFound` for every other target before any body read, and base `admitAndPlan` hardcodes
`operation := .chatCompletions`; the base archive has no Responses fixture, and its own
`openai-unimplemented-targets` scenario drives `POST /openai/v1/responses` with the base's
available valid synthetic JSON body and observes status `404` with JSON
`error.code == "route_not_found"`, `error.type == "invalid_request_error"`,
`error.param == null`, zero DeepSeek and OpenAI lookups, zero upstream requests and zero
terminal records. Because base `Policy.checkHead` refuses the target before any body read, the
base's available valid JSON body suffices to observe absence. Detector-validity control (a
separate role, same raw loopback response/header/body and counter detector): on the same
isolated base archive, the base revision's own `openai-finite-success` and `openai-route`
scenarios exited `0` and observe the byte-pinned existing operation
`POST /openai/v1/chat/completions` and the DeepSeek route control returning status `200` with
fixture byte-equal bodies and expected lookup and upstream counters through the same HTTP
parser, header allowlist, byte comparison, lookup counters and error parser, so the base `404`
is absence of the Responses boundary rather than a broken detector. Equivalent-exposure check:
the base gateway exposes no other Responses admission or dispatch surface under any name — its
only two ingress targets dispatch DeepSeek Chat and OpenAI Chat, base `Policy` never selects
`Operation.responses`, base `Exchange.providerErrorCodeOrType` has no Responses arm, and base
`tests/core/scenarios/openai_chat_check.lean` guards gateway sources against
`openai_responses`, `openai-responses`, `openairesponses` and `/v1/responses`; no equivalent
OpenAI Responses gateway exposure exists under another name. Because this is a `new surface`,
no pre-fix assertion red is reconstructed or manufactured, no staged cut and no watchdog
timeout substitute; the approved contract is pinned and green on the final bytes. Deviation
note: the base archive lacks a Responses fixture, so the base absence observation used the
base's own `openai-unimplemented-targets`, `openai-finite-success` and `openai-route` scenarios
and base source evidence rather than a raw Responses-body probe; the shared evidence roles are
unchanged. Refusal assertions at absent targets (`/v1/responses`, Anthropic, Azure, other
OpenAI paths) and pre-target method/version checks also exist at base, but each scenario's
acceptance and provider-operation boundary is the absent Responses ingress.

**Scenarios and group.** `openai-responses-route`, `openai-responses-auth`,
`openai-responses-admission`, `openai-responses-deployment`,
`openai-responses-credential`, `openai-responses-finite-success`,
`openai-responses-upstream-error`, `openai-responses-upstream-status-400`,
`openai-responses-upstream-status-422`, `openai-responses-upstream-status-429`,
`openai-responses-upstream-status-422-type-only`,
`openai-responses-upstream-status-400-unsafe-code`,
`openai-responses-upstream-status-401`, `openai-responses-upstream-status-403`,
`openai-responses-upstream-status-500`,
`openai-responses-upstream-status-500-long-code`,
`openai-responses-upstream-status-503`, `openai-responses-upstream-status-429-retry`,
`openai-responses-upstream-status-503-retry-date`,
`openai-responses-upstream-status-429-retry-invalid`,
`openai-responses-upstream-status-429-retry-oversized`,
`openai-responses-upstream-status-500-retry`, `openai-responses-upstream-malformed`;
group `openai-responses` (all 42 Responses scenarios: 23 admission, 9 streaming and 10
runtime; the focused GO4 Command below selects the 23 admission scenarios).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses-route
openai-responses-auth openai-responses-admission openai-responses-deployment
openai-responses-credential openai-responses-finite-success
openai-responses-upstream-error openai-responses-upstream-status-400
openai-responses-upstream-status-422 openai-responses-upstream-status-429
openai-responses-upstream-status-422-type-only
openai-responses-upstream-status-400-unsafe-code openai-responses-upstream-status-401
openai-responses-upstream-status-403 openai-responses-upstream-status-500
openai-responses-upstream-status-500-long-code openai-responses-upstream-status-503
openai-responses-upstream-status-429-retry openai-responses-upstream-status-503-retry-date
openai-responses-upstream-status-429-retry-invalid
openai-responses-upstream-status-429-retry-oversized
openai-responses-upstream-status-500-retry openai-responses-upstream-malformed closure`
(wrapped in `flock /tmp/maren-heavy-build.lock bash -c '...'` under the pinned dev shell).
