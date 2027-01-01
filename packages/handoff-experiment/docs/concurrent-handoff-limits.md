# Concurrent handoff limits in the pinned streaming route

This experiment pins `sc-http-lean` `v0.37.0` (`packages/http-server-leanin`, tag `v0.37.0`)
with `leanin` `v0.37.0`. Under that pinned public surface, this experiment's shared sweep is
single-request-only: it must not be used for concurrent traffic, and no isolated reclamation is
claimed for overlapping exchanges. The gateway package instead owns each exchange with an
independently expiring pending-handoff entry and keeps the route callback a no-op.

## Why the pinned surface cannot identify one exchange

In `http-server-leanin` `v0.37.0`, `Server.lean` declares the contained-failure callback at line
4178 as:

```lean
onBodyFailure : IO.Error → IO Unit := fun _ => pure ()
```

That signature carries no exchange, request, connection, sink, or callback identity (see
`Server.lean` lines 3728-3737 and 3765-3775, where the callback is applied with only the error
at lines 3735 and 3772, and `onContainedFailure := some onBodyFailure` at line 4194). The route
invokes the callback on its owner lane with only the `IO.Error`; it does not pass an exchange key
or request handle. Callback ordering is not identity and is not used to attribute a failure to
an exchange.

`PinnedStreamingRequest` (structure at `Server.lean` lines 221-225) similarly carries only the
parsed request `head` (line 223) and the `body` cursor (line 225). The streaming route exposes no
request-scoped cancellation,
release, or identity hook: a handler cannot register per-request cleanup that the route invokes
when that request's head write fails, and it cannot ask the route whether its own request is
still live.

The experiment's `HandoffExperiment.Owner.reapAbandoned` is therefore a shared sweep: it records
every currently `.claimed` exchange as terminal `.abandoned`, releases each of their permits
once, and leaves committed or already-terminal exchanges untouched. A repeated call reaps zero
and changes no record. Any contained failure wired to `onBodyFailure` calls that shared sweep
for the whole owner, not for one exchange.

## What H3 makes observable

`tests/handoff/contracts/overlap-sweep.contract.md` (H3) and the `handoff-overlap-check`
executable drive two overlapping loopback connections against the pinned
`serveH1CarrierGroupPinnedStreamingSink` route with a capacity-two owner:

1. Connection A (`/a`) claims `exchange-a` and connection B (`/b`) claims `exchange-b`; both
   hold permits and park on separate release gates before either head is written.
1. Peer A resets its connection and only A's gate is opened. The route attempts to write A's
   streaming head on the reset connection; that contained failure invokes `onBodyFailure` once
   and runs the shared sweep.
1. The shared sweep abandons **both** claimed exchanges and releases both permits before B is
   released. Each exchange has exactly one terminal record, both `.abandoned`, and
   `abandoned_reaps=2`.
1. B's producer never enters (`producer_entries=0`, `producer_runs=0`). When B is released, the
   route writes its head and auto-ends the response as a complete chunked `200` with an empty
   body (`b_parse=complete`, `b_status=200`, `b_transfer_encoding=chunked`, `b_decoded_size=0`,
   `b_terminal_chunk=true`).
1. All permits return (`permits_in_use=0`), and a repeated reap is a no-op
   (`second_reap_count=0`).

Thus a failure on one connection does not isolate cleanup to that connection: the shared sweep
abandons the other still-claimed exchange too. B's late producer discovers only that its claim
was reaped; in this experiment the late producer returns normally after `enterProducer` refuses
it, rather than failing visibly, and the route completes B with an empty body. That is the
current limitation, not a supported handoff for the overlapping request.

## Use constraints and successor

- This experiment's shared sweep is single-request-only and must not be used for concurrent
  traffic. No isolated reclamation is claimed for the shared sweep; callback ordering is not
  identity.
- The gateway package owns handler-to-producer handoff per exchange with an independently
  expiring pending-handoff entry (`LlmGatewayLeanin.Handoff.HandoffOwner`); a failed head write
  for one connection does not reap an unrelated concurrent exchange, and the pinned
  `onBodyFailure` callback remains a no-op.
- The single-request head-failure behavior (H1/H2) and streaming wire framing (W1/W2) remain the
  only checked behaviors on this experiment's pinned surface.
- A request-specific release hook on the pinned streaming route remains future upstream work.
  The draft request in [upstream-request.md](upstream-request.md) describes a request-scoped
  pre-head cancellation and observation signal for that follow-up.
