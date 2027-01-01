# leanin-llm telemetry roadmap

This roadmap covers optional telemetry instrumentation on top of the DeepSeek core, direct LeanIn
client, and HTTP gateway. Core, client and gateway remain usable with no telemetry package installed;
telemetry is an optional adapter over an OTel-independent lifecycle hook surface.

## Decisions

- Instrumentation starts at ingress and attempt boundaries, not only at terminal observation. An
  ingress start hook and an attempt start hook each return an opaque handle that is passed to the
  matching end hook, so live parent spans, child context propagation and in-flight gauges are
  possible without importing OpenTelemetry types into the core, client or gateway.
- The hook surface is optional and defaults to a no-op. Hook failures are contained and never fail
  an inference exchange. No collector I/O runs on the inference path.
- The adapter is a separate optional package against `leanin-otel-api` `v0.4.0`, subject to an
  independent build check. Applications install exporters and own flush/shutdown; the core, client
  and gateway keep no telemetry package dependency.
- Telemetry never exports raw request or response content, URLs, credentials or arbitrary exception
  text. Model labels are bounded by configured values; raw caller strings are not labels.
- Bounded queues count drops, and the adapter avoids duplicate server/client spans when an HTTP
  server already emits HTTP spans.

## Items

- **H1 - Lifecycle instrumentation hooks.** The core exposes an OTel-independent hook interface for
  ingress start/end and attempt start/end, with an opaque handle returned at start and passed to the
  matching end, plus a no-op default. The direct client and gateway invoke the hooks at ingress and
  attempt boundaries for finite and streaming exchanges, including cancellation, deadline and
  failure paths, and carry handles across async boundaries without passing raw content, URLs,
  credentials or exception text. Existing behavior remains unchanged with the default hooks.
- **H2 - Optional OpenTelemetry adapter.** An optional package implements the lifecycle hook surface
  over `leanin-otel-api` `v0.4.0` (build-checked), with bounded queues, drop counters, exception
  containment, live ingress and attempt spans, terminal usage counters and structured logs, bounded
  configured model labels, no raw content/URL/credential/exception export, and no duplicate
  server/client spans when HTTP spans are already enabled. Recording-implementation tests exercise
  spans, metrics, logs, queue pressure and the no-collector-I/O inference path.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-otel-v1",
  "base": "2d8efc7c789e67789a8581a817c8c6505f0c8bcc",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "OTEL1",
      "name": "lifecycle hook surface",
      "owner": "H1",
      "surface": [
        "Llm/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "H1",
      "title": "Lifecycle instrumentation hooks",
      "outcome": "The core exposes an OTel-independent lifecycle hook surface for ingress start/end and attempt start/end, returning an opaque handle at start and passing it to the matching end, with a no-op default. The direct client and gateway invoke the hooks at ingress and attempt boundaries for finite and streaming exchanges, including cancellation, deadline and failure paths, and carry handles across async boundaries without passing raw request or response content, URLs, credentials or exception text. Existing client and gateway behavior is unchanged with the default hooks, and concurrent exchanges never cross-correlate handles.",
      "dependsOn": [],
      "ownedPaths": [
        "Llm/",
        "packages/client-leanin/",
        "packages/gateway-leanin/",
        "tests/core/",
        "tests/client/",
        "tests/gateway/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "recording-hook checks prove ingress and attempt start/end fire once with matching handles for finite, streaming, cancellation, deadline and failure exchanges in both client and gateway",
        "concurrent exchange checks prove handles stay isolated and the no-op hook path preserves existing client and gateway behavior",
        "import-closure checks prove the core, client and gateway import no OpenTelemetry package",
        "behavior contracts pin the hook start/end, handle correlation and payload-free boundaries"
      ],
      "commit": "core: add lifecycle instrumentation hooks"
    },
    {
      "id": "H2",
      "title": "Optional OpenTelemetry adapter",
      "outcome": "An optional package packages/otel-leanin implements the OTel-independent lifecycle hook surface over leanin-otel-api v0.4.0, with bounded queues, drop counters, exception containment, live ingress and attempt spans, terminal usage counters and structured logs from terminal observations, model labels bounded by configured values, no raw content, URL, credential or arbitrary exception text export, and no duplicate server/client spans when HTTP spans are already enabled. Recording-implementation tests prove spans, metrics, logs, queue pressure, drops and absence of collector I/O on the inference path.",
      "dependsOn": [
        "H1"
      ],
      "consumes": [
        "OTEL1"
      ],
      "ownedPaths": [
        "packages/otel-leanin/",
        "tests/otel/",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "packages/otel-leanin/ and tests/otel/ are new paths; README.md and AGENTS.md are shared with H1, which lands first.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "recording-implementation tests prove ingress and attempt spans, terminal usage counters and structured logs, bounded queues and drop counts, exception containment and configured model labels",
        "the adapter package builds independently against leanin-otel-api v0.4.0 while the root core, client and gateway build without telemetry packages",
        "privacy checks prove no raw body, URL, credential or arbitrary exception text is exported and HTTP-span deduplication holds",
        "behavior contracts pin the adapter mapping, queue and export boundaries"
      ],
      "commit": "otel: add optional OpenTelemetry adapter"
    }
  ]
}
```
