# Deadline race settles first-wins once

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against the scripted loopback TLS stub for the `deadline-race`
scenario, validating both the Lean `name=value` report and the stub's recorded requests and
connection observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh deadline-race
```

### CL9 — A per-exchange deadline settles a head-withholding exchange once as deadline while a completion-before-deadline control stays success

**Actor.** The LeanIn `client-check` program (scenario `deadline-race`) run by
`tests/client/run.sh` in the pinned dev shell against the scripted loopback TLS stub; the
check runs two exchanges with `requests/finite.json`: (a) `deadlineMs := some 150`, awaiting
`head` against a stub that withholds the response head, then `result` twice and
`cleanupCount`; (b) a control exchange with `deadlineMs := some 5000` against the stub's
second request, which replies `200 application/json` with `responses/finite.json`, reading
`head`, draining the body, calling `result`, sleeping 100 ms, calling `result` again, and
reading `cleanupCount`. The stub logs both requests and the peer close.

**Boundary.** The public `LlmClientLeanin.Client.openExchange` / `ExchangeOptions.deadlineMs`
/ `ExchangeHandle` (`head`, `next`, `result`, `cleanupCount`) API and the stub's recorded
requests, body bytes, and `peer_closed`. `ClientConfig` uses `caFile := some <temp>/ca.crt`,
`serverName := none`, deployment origin `https://127.0.0.1:<port>`, synthetic credential store
and registry; the clock is the running LeanIn runtime clock; no real provider or network is
reached.

**Given.** `run.sh` generates at runtime `ca.crt` and `leaf.crt` (SAN
`IP:127.0.0.1,DNS:localhost`); the stub's `deadline-race` mode withholds the response head for
request 1 and replies `200 application/json` with `responses/finite.json` for request 2;
fixtures `requests/finite.json` (114 bytes) and `responses/finite.json` (394 bytes).

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh deadline-race`.

**Then.** The command exits 0, prints `PASS deadline-race` and final `PASS client`, and
prints no `FAIL` line; the validated check and stub reports establish:

1. **Deadline settles the head-withholding exchange once.**
   `deadline_head_result=error:deadline`, `deadline_observation_outcome=deadline`,
   `deadline_signalled=true`, `deadline_terminal_observations=1` with
   `deadline_result_calls=2` (the two `result` calls return the same single observation),
   `deadline_cleanup_count=1`.
1. **Completion-before-deadline control succeeds and is unchanged by a later result.**
   `control_head_status=200`, `control_body_match=true` (the drained body equals
   `responses/finite.json`), `control_observation_outcome=success`,
   `control_later_outcome=success`, `control_terminal_observations=1` (both `result` calls
   return the same observation), `control_cleanup_count=1`.
1. **One dispatch per exchange and peer released.** `credential_lookup_count=2`, stub
   `request_count=2`, `peer_closed=true`; request 1 and request 2 both equal
   `request_<n>_method=POST`, `request_<n>_path=/chat/completions`,
   `request_<n>_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (exact
   observed wire order; five headers each once), `request_<n>_header_count=5`,
   `request_<n>_authorization_count=1`,
   `request_<n>_authorization=Bearer sk-synthetic-client-test`,
   `request_<n>_accept=application/json`, `request_<n>_host=127.0.0.1:<port>`,
   `request_<n>_content_length` equal to the byte size of `requests/finite.json` (114),
   `request_<n>_body_size=114`, with `request-<n>.body` byte-identical via `cmp` to
   `requests/finite.json`.

**Why.** A per-exchange deadline against a head-withholding peer must settle first-wins once
as `deadline`, release the connection, and clean up once, while an exchange that completes
before its deadline settles `success` and a later `result` returns that same success
observation unchanged. The internal finish counter is not part of the public boundary; the
relations bind public observation identity, cleanup count, and stub reports.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the
client package, its deadline option/path, the `client-check` executable, the
`tests/client/run.sh` harness, the stub, and fixtures are absent under any name at that
revision.
