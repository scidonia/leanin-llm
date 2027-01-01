# Draft upstream request: request-scoped pre-head cancellation for H1 streaming handlers

This document is a draft feature request for `sc-http-lean` at the versions this experiment pins:
`sc-http-lean` `v0.37.0` (`packages/http-server-leanin`, tag `v0.37.0`) with `leanin` `v0.37.0`.
It describes a current limitation observed through the pinned public streaming route and proposes
a request-scoped cancellation and observation signal for a streaming handler before it commits a
response head.

The pinned route's shared-sweep limitation for overlapping claims in this experiment, including
why `onBodyFailure` carries no exchange identity and why the gateway uses a separate independently
expiring per-exchange handoff owner, is recorded in
[concurrent-handoff-limits.md](concurrent-handoff-limits.md).

## Context at the pinned versions

In `http-server-leanin` `v0.37.0`, the streaming H1 route dispatches a `PinnedResponsePlanHandler`
that receives only a `Context` and a `PinnedStreamingRequest` (the parsed request head plus the
request body cursor). The route then:

1. drains the request body according to the plan's body handling,
1. previews and validates the response plan head, and
1. writes the head through the connection's send operation.

Only after the head write succeeds does the route spawn the streaming producer with an opaque
`ResponseSink`. A producer can therefore observe a closed or failed sink only after the response
head is already on the wire.

A contained failure anywhere in this path, including a failure to write the head because the
peer has already reset the connection, is reported only through the route-level `onBodyFailure`
callback after the route attempts a write or refuses a plan. The handler itself has no
per-request pre-head cancellation or observation signal while it waits for an upstream response
head. In particular, a handler waiting on an upstream provider's response head cannot learn that
the peer has departed or that the route is stopping until it attempts to write the head (or
until an unrelated later failure surfaces through `onBodyFailure`).

## Requested capability

Provide a request-scoped pre-head cancellation and observation mechanism for a streaming request
handler:

- A per-request cancellation token or scope that the handler can inspect or await while waiting
  for an upstream response head.
- Notified when the peer closes or resets the connection, when the route is stopping, or when the
  request itself is abandoned.
- Scoped strictly to that request: another request on the same connection is unaffected.
- Cooperative at await points, with one cleanup or terminal notification per request.
- Before the head is committed, an observing handler can abort or refuse without committing any
  response bytes.
- After the head is committed, cancellation keeps the existing `ResponseSink` closed and
  producer-cancel semantics; this request does not change post-head behavior.
- The handler must not have to write the head to discover peer departure.

## H1 half-close and pipelining semantics

The mechanism must respect HTTP/1.1 connection semantics:

- **Half-close.** A client write-side FIN or `shutdown` is observable as read EOF, not as a
  cancellation of responses already requested. The server still owes a response for every request
  it has received. Request-scoped cancellation must not equate half-close with abandoning an
  in-flight response unless the protocol or caller explicitly cancels it.
- **Pipelining.** HTTP/1.1 permits multiple request heads on one connection before earlier
  responses are written, and responses must remain in wire order. Cancelling one request must not
  close the connection or cancel sibling pipelined requests. Today a pre-head wait on request N
  blocks later pipelined requests, so cancellation and/or an explicit caller timeout must bound
  that wait. After cancelling request N, the connection must either carry request N+1 in order or
  close cleanly without emitting any out-of-order bytes.
- **Full close and reset.** A peer reset or full close is observable as a connection error or
  closed state. Where the transport allows, distinguish it from a half-close.

## Observable versus timeout-bounded behavior

The proposed signal covers only what the connection and route can actually observe:

- **Observable:**
  - peer FIN / half-close (read EOF);
  - peer reset / full close (connection error or closed state);
  - route shutdown or cancellation;
  - committed-sink closed;
  - cooperative cancellation at handler await points.
- **Not observable; bounded only by an explicit timeout:**
  - a silent peer that neither sends nor closes is indistinguishable from a slow client and
    produces no event;
  - the wait for an upstream provider's response head is bounded by the handler or caller's
    explicit deadline, not by any pre-head disconnect signal;
  - notification latency is bounded by how the route services the connection, not by a fixed
    guarantee;
  - blocking handler work that is not at an await point is not interrupted by cooperative
    cancellation.

## Illustrative API shape and acceptance expectations

The following shape is illustrative; names and placement are suggestions only.

```lean
-- Illustrative names.
structure PinnedStreamingRequest where
  -- existing request head and body cursor fields ...
  cancellation : RequestCancellation  -- request-scoped, one cleanup notification

structure RequestCancellation where
  cancelled : LeanIn.Task.Promise Unit
  isCancelled : IO Bool
  -- or an equivalent awaitable/inspectable token, plus a reason if the transport provides one
```

An upstream change should satisfy loopback checks such as:

- a half-closed peer does not cancel an in-flight response;
- a peer reset or full close notifies a handler waiting before the head write;
- cancelling one pipelined request does not disturb a sibling request on the same connection;
- a silent peer is bounded only by the caller's explicit timeout;
- after the head is committed, cancellation continues to follow existing `ResponseSink`
  closed and producer-cancel behavior.

## Non-goals

- No HTTP/2 or WebSocket changes.
- No change to chunked framing or automatic response ending.
- No automatic retry of failed requests or responses.
- No requirement on socket options.
- No breaking change to existing `ResponsePlan` or route signatures or defaults.
