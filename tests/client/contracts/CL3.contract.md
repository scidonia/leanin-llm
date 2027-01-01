# Loopback TLS trusted-CA acceptance

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against the runtime-generated CA and leaf certificate for the
`tls-trusted` scenario, validating both the Lean `name=value` report and the stub's recorded
TLS and wire observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh tls-trusted
```

### CL3 — A client trusting the runtime-generated CA completes TLS acceptance and one request

**Actor.** The LeanIn `client-check` program (scenario `tls-trusted`) run by
`tests/client/run.sh` against the scripted loopback TLS stub serving the runtime-generated leaf
certificate; the stub records accepted connections, TLS handshake failures and the received
request bytes.

**Boundary.** The public `Client` / `ExchangeHandle` API and the stub's recorded TLS and wire
observations. `ClientConfig` uses `caFile := some <temp>/ca.crt`, `serverName := none`,
deployment origin `https://127.0.0.1:<port>`, synthetic credential store and registry; no real
provider, network, model, or clock is reached.

**Given.** `run.sh` generates at runtime a self-signed test CA `ca.crt` (`CN=leanin-llm test
CA`) and a leaf `leaf.crt` signed by `ca.crt` with SAN `IP:127.0.0.1,DNS:localhost`; the stub
serves `leaf.crt` / `leaf.key` on `127.0.0.1:<port>`; the client connects to
`https://127.0.0.1:<port>` trusting only `ca.crt` and sending `requests/finite.json` (114
bytes); the stub replies `200 application/json` with `responses/finite.json` (394 bytes).

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh tls-trusted`.

**Then.** The command exits 0, prints `PASS tls-trusted` and final `PASS client`, and prints no
`FAIL` line; the validated check and stub reports establish:

1. **TLS acceptance.** `tls_handshake_failures=0` and `request_count=1`: the TLS handshake
   against the CA-signed leaf completed and the stub received exactly one HTTP request over that
   connection (no refusal before request bytes).
1. **Request wire relation.** Request 1 equals `request_1_method=POST`,
   `request_1_path=/chat/completions`,
   `request_1_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (exact
   observed wire order; five allowlisted headers each once), `request_1_header_count=5`,
   `request_1_authorization_count=1`,
   `request_1_authorization=Bearer sk-synthetic-client-test`,
   `request_1_accept=application/json`, `request_1_host=127.0.0.1:<port>`,
   `request_1_content_length` equal to the byte size of `requests/finite.json` (114),
   `request_1_body_size=114`, and `request-1.body` byte-identical via `cmp` to
   `requests/finite.json`.
1. **Response and terminal observation.** The check report equals
   `scenario=tls-trusted`, `head_status=200`, `body_match=true` (response body bytes equal
   `responses/finite.json`), `observation_outcome=success`, `usage_availability=complete`,
   `terminal_observations=1` (two `result` calls return the same observation), `result_calls=2`,
   `cleanup_count=1`, `credential_lookup_count=1`.

**Why.** A client configured with the runtime-generated CA file must complete a TLS handshake
with the loopback stub serving a leaf signed by that CA (SAN `IP:127.0.0.1`), send one request,
receive status 200, settle success with one cleanup, and observe zero TLS handshake failures.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the client
package, TLS client exchange path, `client-check`, `tests/client/run.sh`, stub and runtime
certificate generation are absent under any name at that revision.
