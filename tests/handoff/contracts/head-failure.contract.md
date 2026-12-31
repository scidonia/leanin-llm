# Handoff exchange head-failure behavior

The handoff experiment package exposes a bounded, claim-once handler-to-producer exchange owner
and wires it into a streaming route, together with a check executable that reports each
observable as a `name=value` line on stdout and exits nonzero when an assertion fails.

Command (from the repository root):

```bash
nix develop "path:$PWD" -c bash tests/handoff/run.sh
```

### H1 — A bounded claim-once owner refuses excess or repeated claims without consuming state

**Actor.** The handoff experiment check invocation, as a consumer of the package's public
`HandoffExperiment.Owner` API through the `handoff-experiment-check` executable.

**Boundary.** The `handoff-experiment-check` executable's invocation and structured stdout
report (`name=value` lines), exercising `HandoffExperiment.Owner` operations (`new`, `claim`,
`finish`, `reapAbandoned`, `stats`, `records`) as wired into the experiment server.

**Given.** The check starts an owner at capacity one, runs the head-failure exchange (one
claimed `exchange-0` reaped abandoned with its permit returned), then claims `fresh-1`. Before
the refusal probes the owner holds one active claim (`fresh-1`), one terminal record
(`exchange-0`), and one permit in use.

**When.** In the same check invocation the caller probes the owner at capacity one: a duplicate
claim of the live key `fresh-1`, a claim of the distinct key `fresh-2` beyond capacity, a
duplicate claim of the terminal key `exchange-0`, then `finish` on `fresh-1` with `.completed`
and a repeated `reapAbandoned`.

**Then.** The parsed report establishes these relations:

1. Bounded permit pool: `permits_in_use_while_fresh_claimed=1`,
   `capacity_claim_refused=true`, `permits_in_use_after_capacity_refusal=1`,
   `capacity_refusals=1`.
1. Claim-once by key: `duplicate_claim_refused=true`,
   `terminal_duplicate_claim_refused=true`, `duplicate_claim_refusals=2`.
1. Refusals consume no permit and alter no records:
   `terminal_record_count_while_fresh_claimed=1`,
   `terminal_record_count_after_capacity_refusal=1`, and after `fresh-1` completes
   `final_terminal_record_count=2` (one record per exchange: `exchange-0` abandoned, `fresh-1`
   completed), with the `fresh-1` record's `key` field bound to `"fresh-1"` and its `outcome`
   field bound to `.completed` (`fresh_exchange_completed_record`).
1. At most one terminal record per exchange: before the fresh claim
   `terminal_record_count=1`, `terminal_record_key=exchange-0`,
   `terminal_record_outcome=abandoned`, and after the repeated reap `second_reap_count=0`,
   `terminal_record_count_after_second_reap=1`, `abandoned_reaps_after_second_reap=1`.
1. Permit release: `final_permits_in_use=0`.
1. Exit status `0` with `check_passed=true` and `failed_assertions=0`.

**Why.** The owner bounds in-flight handler-to-producer exchanges, accepts at most one claim
per exchange key, consumes no state on a refusal, and gives each exchange one terminal record.

### H2 — A head-write failure after a valid streaming head reaps the exchange once as abandoned without orphaning a producer or leaking a permit

**Actor.** The loopback peer (Bun raw TCP client) and the handoff experiment check invocation
driving the pinned streaming route.

**Boundary.** A loopback TCP connection to the pinned
`serveH1CarrierGroupPinnedStreamingSink` route on `127.0.0.1` at an ephemeral port, together
with the `handoff-experiment-check` executable's structured stdout report.

**Given.** The owner has capacity one; the in-process stub upstream returns status 200 with one
`Content-Type` header and chunks `alpha` and `beta`; the handler claims `exchange-0`, writes
the ready marker, and parks on the async release gate; the Bun peer sends a bodyless GET with
`Connection: close`, observes the ready marker, resets the socket with RST, waits 100 ms as
fault-injection coordination, and writes the release marker; the handler then returns the
stub's streaming plan whose producer closure records entry and execution if entered.

**When.** The pinned route attempts to write the valid streaming head on the reset loopback
connection.

**Then.** The parsed report establishes these relations:

1. Contained head-write failure: `route_outcome=ok`, `handler_runs=1`,
   `on_body_failure_count=1`, `release_observed=true`, `peer_exit=0`.
1. Reaped once as abandoned for the claimed key: `terminal_record_count=1`,
   `terminal_record_key=exchange-0` and `terminal_record_outcome=abandoned` bound to the
   record's `key` and `outcome` fields, `abandoned_reaps=1`, `active_claimed=0`,
   `active_committed=0`.
1. Producer never runs: `producer_entries=0` and `producer_runs=0`.
1. Permit returns at capacity one: `permits_in_use=0`, then `fresh_claim_succeeded=true` and
   `permits_in_use_while_fresh_claimed=1`.
1. Repeated reap leaves one terminal record: `second_reap_count=0`,
   `terminal_record_count_after_second_reap=1`, `abandoned_reaps_after_second_reap=1`.
1. Exit status `0` with `check_passed=true` and `failed_assertions=0`.

**Why.** A head write failure after a claim must not orphan a producer task, leak a permit, or
duplicate the exchange's terminal record.
