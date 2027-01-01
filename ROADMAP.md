# leanin-llm roadmap

`leanin-llm` is a LeanIn-native library for provider-native LLM inference exchanges, with an
optional inference gateway added later. The first deliverable is the dependency-free DeepSeek
Chat Completions core and a direct LeanIn client over that core. An HTTP gateway is a separate
later increment; one server-ownership experiment validates the handoff contract before that
gateway is built.

## Decisions

- Provider-native JSON request bodies and response bytes are preserved. There is no common chat
  schema, no automatic retry, no redirect following, and no model/model-version substitution.
- A caller identifies a provider, operation and model. Trusted deployment configuration controls
  the destination origin, API version, credential reference, usage role and explicit model
  mapping. Callers never supply a forwarding target.
- The root `Llm` library is dependency-free and runtime-free: it imports no LeanIn, HTTP transport,
  server or telemetry package. The pure HTTP package would be permitted for value types, but the
  first path keeps the core independent and converts the provider's prepared upstream request at
  the client boundary.
- Strict JSON admission rejects duplicate keys at every depth after escape decoding, bounded
  bodies, non-object roots and routing/authority override fields. Valid unknown inert extension
  fields survive byte-for-byte.
- A bounded SSE observer enforces response and pending-event limits before buffering, accepts
  arbitrary chunk splits including UTF-8 and CR/LF/CRLF boundaries, and returns the facts it
  learned even when the stream failed or was truncated. Missing usage stays missing; a reported
  zero is a known zero; nested cache/reasoning counts are never added into input/output totals.
  Pure finite-response classification lives in the core and classifies provider errors before
  permissive success shapes, retaining native bytes and keeping error messages out of terminal
  telemetry. In the client, the pending-event cap is a hard stream-exchange limit that settles
  promptly and preserves the valid prefix; the transport body cap is distinct, and
  `StreamLimits.maxResponseBytes` remains observation-only over continued delivery.
- One admitted attempt has one first-wins terminal outcome and one cleanup. A client supplies one
  fresh stop/deadline control per exchange; cancellation during opening or a pending head must
  settle the exchange once.
- Gateway pre-response head disconnect observation is not available from the pinned HTTP server
  handler surface; the gateway path defers that acceptance row and bounds the head wait with an
  explicit timeout. A small experiment validates the single-request handler-to-producer ownership
  handoff and the committed-stream failure framing rule before gateway work expands; because the
  pinned route callback has no exchange identity, the experiment's shared sweep is
  single-request-only. The gateway owns each exchange with an independently expiring
  pending-handoff entry and keeps that callback a no-op.
- The first path pins LeanIn v0.37.0, sc-http-lean v0.37.0, transitive sc-tls v0.9.0, and optional
  leanin-otel-api v0.4.0. Compatibility is confirmed by independent package builds and matching
  materialized manifests.

## Interfaces

| Id | Owner | Surface | Meaning |
| --- | --- | --- | --- |
| CORE1 | M0 | `Llm.lean`, `Llm/` | Pure exchange model: request inspection and summary, deployment registry, opaque validated request/plan/prepared upstream, first-wins lifecycle, bounded DeepSeek observer, finite-response classification, usage and pricing. |

## Items

- **M0 — Pure DeepSeek core and fixtures.** The root library admits strict bounded DeepSeek Chat
  Completions requests, preserves native bytes through an opaque plan and fresh allowlisted upstream
  request, observes bounded SSE streams retaining partial facts, estimates versioned prices and
  settles one first-wins attempt outcome, with synthetic fixtures, a passing core check
  (`tests/core/run.sh`), and a gate script (`tests/gate/run.sh`) that builds the root library and
  runs each discovered `tests/*/run.sh` area except itself.
- **M1 — Direct LeanIn client.** Builds on CORE1. A LeanIn program with no HTTP server submits
  native DeepSeek JSON, handles a finite response, streams a second response, observes usage and
  obtains one terminal observation, with loopback TLS acceptance/refusal, cancellation during
  opening and a pending head, early scope exit, deadline races, one upstream POST per attempt and
  no gateway or OTel import. M1 shares ownership of `tests/core/contracts/C9h.lean` and
  `tests/core/contracts/c9.contract.md` with M0 so the repository `tests/*/run.sh` area-set
  assertion is revised structurally when `tests/client` is added.
- **M2 — Handoff ownership and committed-framing experiment.** Independent of M0 and M1. A
  disposable experiment over the pinned HTTP server proves a bounded claim-once handler-to-producer
  exchange owner that reaps an abandoned exchange when the head write fails for a single-request
  exchange, and records on the wire that normal producer return auto-ends a stream while a
  committed producer failure omits the chunk terminator with a sibling still served. The pinned
  route callback has no exchange identity, so the experiment's shared sweep is single-request-only;
  no isolated concurrent reclamation is claimed for that sweep. The gateway instead owns each
  exchange with an independently expiring pending-handoff entry and keeps the callback a no-op. It
  also records a draft upstream request for request-scoped pre-head cancellation.

M0 and M2 run concurrently; M1 starts after M0 lands because it consumes CORE1.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "C9h hardcodes the repository tests/*/run.sh area set; M1 adds tests/client and must reconcile that contract structurally.",
      "changes": [
        {
          "item": "M1",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "packages/client-leanin",
            "tests/client"
          ],
          "to": [
            "packages/client-leanin",
            "tests/client",
            "tests/core/contracts/C9h.lean",
            "tests/core/contracts/c9.contract.md"
          ],
          "basis": "shared-surface"
        }
      ]
    }
  ],
  "collector": "dag/leanin-llm-v1",
  "base": "0054eacea39e04b037dbd2a0317ada1d3a3d39d5",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "CORE1",
      "name": "pure core exchange API",
      "owner": "M0",
      "surface": [
        "Llm.lean",
        "Llm/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "M0",
      "title": "Pure DeepSeek core and fixtures",
      "outcome": "The dependency-free root Llm library admits strict bounded DeepSeek Chat Completions requests, preserves native bytes through an opaque plan and fresh allowlisted upstream request, observes bounded SSE streams retaining partial facts, estimates versioned prices and settles one first-wins attempt outcome, with synthetic fixtures, a passing core check and the gate script that runs each discovered tests area.",
      "dependsOn": [],
      "ownedPaths": [
        "Llm/",
        "Llm.lean",
        "lakefile.lean",
        "lake-manifest.json",
        "tests/core/",
        "tests/fixtures/",
        "tests/gate/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/core/run.sh passes strict JSON and admission, deployment/plan and fresh upstream headers, bounded SSE split-invariance and limit checks, lifecycle first-wins and pricing checks, and opaque negative probes",
        "the root package builds with no LeanIn, HTTP transport or OpenTelemetry requirement",
        "each contract is pinned per the build-first-review workflow"
      ],
      "commit": "core: add pure DeepSeek exchange model and fixtures"
    },
    {
      "id": "M1",
      "title": "Direct LeanIn client for DeepSeek finite and streaming exchanges",
      "outcome": "A LeanIn program with no HTTP server submits native DeepSeek JSON, handles a finite response, streams a second response, observes usage and obtains one terminal observation, with loopback TLS acceptance/refusal, cancellation during opening and a pending head, early scope exit, deadline races, one upstream POST per attempt, one cleanup and no gateway or OTel import.",
      "dependsOn": [
        "M0"
      ],
      "consumes": [
        "CORE1"
      ],
      "ownedPaths": [
        "packages/client-leanin",
        "tests/client",
        "tests/core/contracts/C9h.lean",
        "tests/core/contracts/c9.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/client/run.sh covers finite and streaming exchanges against a loopback TLS stub, trusted CA and unknown CA and wrong hostname refusals, cancellation during opening and pending head, early scope exit, deadline races, exactly one POST per attempt, one terminal observation and cleanup release",
        "the client package builds without gateway or OTel requirements and against the pinned LeanIn and sc-http-lean releases",
        "each contract is pinned per the build-first-review workflow"
      ],
      "commit": "client: add direct LeanIn DeepSeek exchange client"
    },
    {
      "id": "M2",
      "title": "Handoff ownership and committed-framing experiment",
      "outcome": "A pinned-server experiment demonstrates a bounded claim-once handler-to-producer exchange owner that reaps an abandoned exchange when the head write fails for a single-request exchange with no orphan task or leaked permit and one terminal record, records on the wire that normal producer return auto-ends a stream while a committed producer failure omits the chunk terminator and leaves a sibling connection serving, and includes a draft upstream request for request-scoped pre-head cancellation with H1 half-close and pipelining semantics. The pinned route callback has no exchange identity, so the experiment's shared sweep is single-request-only and no isolated concurrent reclamation is claimed for that sweep; the gateway owns each exchange with an independently expiring pending-handoff entry and keeps the callback a no-op.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/handoff-experiment/",
        "tests/handoff/"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "the experiment check forces a head write failure after a valid upstream head and shows the handoff owner reaps the exchange once with no orphan task or leaked permit and one terminal record for a single-request exchange, while a two-claim check makes the shared sweep's single-request-only limitation observable",
        "the raw-wire check proves normal producer return produces clean terminal framing, while a committed producer failure leaves no chunk terminator and a sibling connection still serves",
        "the draft upstream request describes request-scoped pre-head cancellation and what is observable versus bounded by timeout",
        "each contract is pinned per the build-first-review workflow"
      ],
      "commit": "experiment: prove exchange handoff ownership and streaming failure framing"
    }
  ]
}
```
