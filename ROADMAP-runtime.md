# leanin-llm runtime lanes roadmap

This roadmap covers the bounded concurrency and backpressure proof for the gateway on top of the
DeepSeek core, direct client, gateway, and review-02 follow-up fixes. The proof must distinguish
bounded user-space execution and retained bytes from the kernel's physical I/O behaviour.

## Decisions

- The gateway keeps a bounded carrier executor or pool with explicit capacity and separate upstream
  ownership; it must not allocate one OS thread per exchange or let one long-running exchange
  monopolise all progress.
- A pull per completed downstream write bounds the application pump, not HTTP client read-ahead,
  internal queues or socket buffers. The proof states the actual user-space retained-byte bound and
  accounts for the configured maximum chunk size.
- Observable task settlement is not physical kernel I/O interruption. Cancellation must have a path
  that makes progress independently of queued body data, and cross-lane signalling must not
  deadlock when data capacity is exhausted.
- Bounded shutdown must drain and settle admitted exchanges without unbounded wall-clock waits or
  lost permits.

## Items

- **R1 - Bounded concurrent exchange lanes and backpressure proof.** The gateway uses a bounded
  executor/pool with explicit capacity and separate upstream ownership without per-exchange OS
  threads. Deterministic gated checks prove two simultaneous exchanges where B completes while A is
  stalled after a chunk, waiting for headers, stalled on downstream writes, or cancelled; bounded
  shutdown drains and settles; cross-lane signalling cannot deadlock when data capacity is
  exhausted; and cancellation progresses independently of queued body data. Documentation states
  the actual user-space retained-byte bound with maximum chunk size and distinguishes observable
  task settlement from kernel I/O interruption.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-runtime-v1",
  "base": "bd2f9b1522e55ef39a5aedd42e83aa366a866422",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "R1",
      "title": "Bounded concurrent exchange lanes and backpressure proof",
      "outcome": "The gateway uses a bounded executor or pool with explicit capacity and separate upstream ownership without per-exchange OS threads. Deterministic gated checks prove two simultaneous exchanges where B completes while A is stalled after a chunk, waiting for headers, stalled on downstream writes, or cancelled; bounded shutdown drains and settles admitted exchanges; cross-lane signalling cannot deadlock when data capacity is exhausted; and cancellation progresses independently of queued body data. Documentation states the actual user-space retained-byte bound with maximum chunk size and distinguishes observable task settlement from kernel I/O interruption.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/gateway-leanin/",
        "tests/gateway/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "deterministic gated gateway checks cover two simultaneous exchanges with B completing while A is stalled after a chunk, waiting for headers, stalled on downstream writes, or cancelled",
        "bounded shutdown checks prove admitted exchanges drain and settle with no lost permits or orphan work",
        "cross-lane signalling and cancellation checks prove progress when data capacity is exhausted and independent of queued body data",
        "documentation states the actual user-space retained-byte bound accounting for maximum chunk size and distinguishes observable task settlement from kernel I/O interruption",
        "behavior contracts pin the lane capacity, cancellation, shutdown and backpressure boundaries"
      ],
      "commit": "gateway: prove bounded concurrent exchange lanes"
    }
  ]
}
```
