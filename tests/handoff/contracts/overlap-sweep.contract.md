# Handoff exchange overlapping-claim sweep behavior

The handoff experiment package exposes a loopback streaming route through the pinned
`serveH1CarrierGroupPinnedStreamingSink` and an overlap check executable that drives two
overlapping claimed exchanges, reports each observable as a `name=value` line on stdout, and
exits nonzero when an assertion fails.

Command (from the repository root):

```bash
nix develop "path:$PWD" -c bash tests/handoff/run.sh
```

Concurrent handoff is deferred and the shared sweep is single-request-only: one contained
body-failure callback reaps every still-claimed exchange in the shared owner, and no isolated
reclamation is claimed for any other connection. The route's `onBodyFailure` callback carries no
exchange identity, and callback ordering is not identity; the scenario does not attribute the
callback to an exchange by invocation order. The existing H1, H2, W1, and W2 contracts are
preserved by the same `tests/handoff/run.sh` invocation.

### H3 — A contained failure on one overlapping connection sweeps every still-claimed exchange once while the other connection is released to an empty complete chunked response

**Actor.** The two loopback raw TCP peers in `tests/handoff/peer-overlap.bun.js` (connection A
requesting `/a`, connection B requesting `/b`) and the `handoff-overlap-check` executable
invocation driving the pinned streaming route.

**Boundary.** Loopback TCP connections to the pinned
`serveH1CarrierGroupPinnedStreamingSink` route on `127.0.0.1` at an ephemeral port, with `p=2`,
`count? := some 2`, `forceHandoff := true`, and an exchange owner of capacity two; the route's
two capacity-one async release gates and two ready marker files; the `handoff-overlap-check`
executable's structured stdout report (`name=value` lines) and exit status; and connection B's
raw response bytes parsed strictly by `HandoffExperiment.Wire.parse`.

**Given.** The in-process `Upstream.Stub` returns status 200 with only a `Content-Type` header
and deterministic chunks `bravo1` and `bravo2`; no external network beyond loopback is used. The
owner has capacity two, with two capacity-one release gates that start closed and separate
`/a` and `/b` ready marker files; no sleep acts as a gate. Both peer connections send bodyless
`GET` requests with `Connection: close` (`/a` then `/b`). The `/a` handler claims `exchange-a`,
writes the `/a` ready marker, and parks on its release gate; the `/b` handler claims
`exchange-b`, writes the `/b` ready marker, and parks on its release gate.

**When.** Peer A resets its connection and writes the reset marker, then the check releases only
the `/a` gate. The pinned route attempts to write `/a`'s streaming head on the reset connection;
the contained failure invokes `onBodyFailure`, whose shared sweep reaps every still-claimed
exchange through `Owner.reapAbandoned`. The check observes the sweep before releasing the `/b`
gate, then writes the `/b` release marker and lets connection B read its response to EOF.

**Then.** The parsed report establishes these relations:

1. Overlapping claims parked before the failure: `ready_a_observed=true`,
   `ready_b_observed=true`, `reset_a_observed=true`, `pre_failure_handler_runs=2`,
   `pre_failure_active_claimed=2`, `pre_failure_active_committed=0`,
   `pre_failure_permits_in_use=2`, `pre_failure_terminal_record_count=0`,
   `pre_failure_producer_entries=0`, `pre_failure_producer_runs=0`,
   `pre_failure_abandoned_reaps=0`.
1. Shared sweep from the single contained callback: `sweep_observed_before_b_release=true`,
   `on_body_failure_count=1`, `handler_runs=2`, `producer_entries=0`, `producer_runs=0`.
   One contained failure reaps both still-claimed exchanges with no producer entered.
1. One abandoned terminal record per claimed exchange: `terminal_record_count=2`,
   `terminal_record_exchange_a_count=1`, `terminal_record_exchange_a_abandoned=true`,
   `terminal_record_exchange_b_count=1`, `terminal_record_exchange_b_abandoned=true`, with
   `terminal_record_keys` binding exactly one occurrence of each of `exchange-a` and
   `exchange-b` to an `abandoned` entry in `terminal_record_outcomes`.
1. Owners state and permits released by the sweep: `active_claimed=0`, `active_committed=0`,
   `permits_in_use=0`, `abandoned_reaps=2`.
1. Connection B remains serviceable and auto-ends an empty chunked body after its gate is
   released only once the sweep is observed: `release_observed=true`, `peer_exit=0`,
   `route_outcome=ok`, `b_capture_read=true`, `b_parse=complete`, `b_status=200`,
   `b_transfer_encoding=chunked`, `b_decoded_size=0`, `b_trailers_count=0`,
   `b_trailing_size=0`, `b_terminal_chunk=true`, where `complete` structurally binds the
   zero-size terminal chunk, empty trailer section, and final CRLF with no trailing bytes.
1. Repeated reap leaves the swept records and counters unchanged: `second_reap_count=0`,
   `terminal_record_count_after_second_reap=2`,
   `abandoned_reaps_after_second_reap=2`, `final_active_claimed=0`,
   `final_permits_in_use=0`.
1. Exit status `0` with `check_passed=true` and `failed_assertions=0`.

**Why.** A contained failure on one connection must sweep every still-claimed exchange in the
shared owner exactly once and release their permits, without running either parked producer,
while the other already-claimed connection is released to a complete empty chunked response.
