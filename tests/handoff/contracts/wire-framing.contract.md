# Handoff exchange wire-framing behavior

The handoff experiment package exposes a loopback streaming route through the pinned
`serveH1CarrierGroupPinnedStreamingSink` and a raw-wire check executable that reads response
bytes, parses them structurally, reports each observable as a `name=value` line on stdout, and
exits nonzero when an assertion fails.

Command (from the repository root):

```bash
nix develop "path:$PWD" -c bash tests/handoff/run.sh
```

### W1 — A producer that writes body chunks and returns normally yields a complete chunked response

**Actor.** The raw-wire loopback client inside the `handoff-wire-check` executable driving the
pinned streaming route.

**Boundary.** A loopback TCP connection to the pinned
`serveH1CarrierGroupPinnedStreamingSink` route on `127.0.0.1` at an ephemeral port, requested
with raw `GET /normal HTTP/1.1` bytes carrying `Host: 127.0.0.1` and `Connection: close`; the
response bytes read to EOF and parsed strictly by `HandoffExperiment.Wire.parse`; and the
`handoff-wire-check` executable's structured stdout report (`name=value` lines).

**Given.** The pinned route serves four carrier connections on loopback; the in-process stub
upstream returns status 200 with one `Content-Type: text/plain; charset=utf-8` header and no
`Content-Length` or `Transfer-Encoding` header, so the route chooses chunked framing; the
`/normal` handler returns a streaming plan whose producer writes chunks `alpha` and `beta`
through `ResponseSink.write` and returns normally without calling `end`.

**When.** The raw client sends the bodyless `GET /normal` request with `Connection: close`,
reads the response to EOF, and the check parses the capture and emits its report.

**Then.** The parsed report establishes these relations:

1. Connection: the client read the response to EOF (`normal_client_eof=true`).
2. Complete chunked framing: `normal_parse=complete`, `normal_status=200`,
   `normal_transfer_encoding=chunked`, `normal_terminal_chunk=true`,
   `normal_trailers_count=0`, `normal_trailing_size=0`, where `complete` structurally binds
   the zero-size chunk, the empty trailer section and the final CRLF with no trailing bytes.
3. Body equals written chunks: `normal_decoded=alphabeta` equals the concatenation of the
   chunks the producer wrote through the sink (`alpha` followed by `beta`;
   `normal_chunks_written=2`), with the check's recorded written-chunk equality and
   write-status assertions surfacing through `failed_assertions=0`.
4. Exit status `0` with `check_passed=true` and `failed_assertions=0`.

**Why.** A producer that writes body chunks and returns normally must leave a complete chunked
response whose terminal chunk and final CRLF are present with no trailing bytes; the route's
auto-end owns the terminal framing, not the producer.

### W2 — A producer failure after committing a chunk omits the terminator while a sibling connection still serves

**Actor.** The raw-wire loopback clients inside the `handoff-wire-check` executable driving the
pinned streaming route concurrently, together with the check's structured stdout report.

**Boundary.** Loopback TCP connections to the pinned
`serveH1CarrierGroupPinnedStreamingSink` route on `127.0.0.1` at ephemeral ports: one raw
`GET /fail`, one raw `GET /sibling` issued while the failing producer is parked, and a second
raw `GET /sibling` issued after the failing connection is read to EOF; each response is read
to EOF and parsed strictly by `HandoffExperiment.Wire.parse`; the `handoff-wire-check`
structured stdout report (`name=value` lines) and the route's `onBodyFailure` callback count.

**Given.** The pinned route serves four carrier connections on loopback; the stub upstream
returns status 200 with one `Content-Type: text/plain; charset=utf-8` header and no framing
headers, so the route chooses chunked framing; the `/fail` producer writes one chunk
`committed` through `ResponseSink.write`, sets its parked marker, awaits a one-shot async
`LeanIn.Task.Sync.Channel` gate, then throws
`userError "the producer failed after its committed chunk"`; the `/sibling` producer writes
chunks `one` and `two` and returns normally without calling `end`.

**When.** The client starts `GET /fail`, the check observes `fail_producer_parked=true` before
the first sibling exchange, the client requests `GET /sibling` while the failing producer
remains parked on the gate, then the check closes the gate, waits for the failing client to
reach EOF, and requests a second `GET /sibling`.

**Then.** The parsed report establishes these relations:

1. Committed failure connection: the client read to EOF (`fail_client_eof=true`) and the
   capture is an incomplete chunked body (`fail_parse=incomplete`, `fail_status=200`,
   `fail_transfer_encoding=chunked`, `fail_terminal_chunk=false`,
   `fail_detail=the response ended before a chunk-size line`), so the capture ended before any
   zero-size terminal chunk or trailer section was parsed.
2. Committed chunk present: `fail_decoded=committed` equals the single chunk the producer
   wrote through the sink before throwing (`committed`; `fail_chunks_written=1`), with the
   check's recorded written-chunk equality and write-status assertions surfacing through
   `failed_assertions=0`.
3. Ordering: the failing producer was parked before the sibling-during exchange
   (`fail_producer_parked=true`, with `failed_assertions=0` covering the check's assertion
   that parking preceded that exchange).
4. Sibling while the failing producer is held: `sibling_during_client_eof=true`,
   `sibling_during_parse=complete`, `sibling_during_status=200`,
   `sibling_during_transfer_encoding=chunked`, `sibling_during_decoded=onetwo` equal to the
   concatenation of the written chunks `one` and `two` (`sibling_during_chunks_written=2`;
   `sibling_during_trailers_count=0`, `sibling_during_trailing_size=0`,
   `sibling_during_terminal_chunk=true`).
5. Sibling after the failure: `sibling_after_client_eof=true`,
   `sibling_after_parse=complete`, `sibling_after_status=200`,
   `sibling_after_transfer_encoding=chunked`, `sibling_after_decoded=onetwo` equal to the
   concatenation of the written chunks `one` and `two` (`sibling_after_chunks_written=2`;
   `sibling_after_trailers_count=0`, `sibling_after_trailing_size=0`,
   `sibling_after_terminal_chunk=true`).
6. Route containment: `route_outcome=ok`, `on_body_failure_count=1`,
   `fail_on_body_failure_matches=true` (the single callback error equals the thrown
   `userError "the producer failed after its committed chunk"`).
7. Exit status `0` with `check_passed=true` and `failed_assertions=0`.

**Why.** A producer failure after committing a chunk must close that connection without a
terminating chunk or trailers, while the route contains the failure and the same listener
continues to serve sibling exchanges with complete chunked framing before and after the failed
exchange.
