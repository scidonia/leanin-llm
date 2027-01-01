# leanin-llm OpenAI Chat streaming roadmap

This roadmap covers the pure-core streaming observer and usage extraction for OpenAI Chat
Completions on top of the P2 OpenAI admission/planning/finite provider. It completes the pure-core
OpenAI Chat surface before any direct-client or gateway integration.

## Decisions

- The OpenAI Chat streaming observer lives in the pure core and consumes the shared SSE scanner
  with the P1 counterexample fixture conventions: unnamed `data:` chunks, `[DONE]` termination,
  final usage-only chunks, `choices[].delta` text/tool-call fragments and `finish_reason`.
- Missing usage stays missing, a reported zero is a known zero, and prompt/completion/total usage is
  extracted from the OpenAI Chat usage object without adding unrelated cache/reasoning fields.
- Hard stream limits remain enforced before buffering; a breach preserves observed facts and the
  accepted valid prefix, and native chunks are not reserialised.
- The direct client and gateway remain DeepSeek-only in this increment; OpenAI Responses, Anthropic
  Messages and Azure protocols remain unimplemented.

## Items

- **P3 - OpenAI Chat streaming observer and usage extraction.** The pure core observes OpenAI Chat
  Completions SSE chunks with split invariance across CR/LF/CRLF, UTF-8 and chunk boundaries,
  accumulates text and tool-call fragments, model and finish reason, distinguishes missing from
  zero usage and extracts prompt/completion/total token counts from the final usage-only chunk,
  honors `[DONE]` without treating clean EOF as completion, enforces hard pending-event/response
  limits on the accepted prefix, and preserves observed facts and unchanged native bytes on
  truncation, malformed events or breach. Synthetic fixtures and checks prove these boundaries;
  DeepSeek and P2 OpenAI finite behavior remain unchanged.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-stream-v1",
  "base": "c0aeab594dabe715ac89505beedb9c7b5067728d",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "OPENAI2",
      "name": "OpenAI Chat streaming observer",
      "owner": "P3",
      "surface": [
        "Llm/OpenAI/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P3",
      "title": "OpenAI Chat streaming observer and usage extraction",
      "outcome": "The pure core observes OpenAI Chat Completions SSE with split invariance across CR/LF/CRLF, UTF-8 and chunk boundaries, accumulates text and tool-call fragments, model and finish reason, distinguishes missing from zero usage, extracts prompt/completion/total tokens from the final usage-only chunk, honors [DONE] without treating clean EOF as completion, enforces hard pending-event/response limits on the accepted prefix, and preserves observed facts and unchanged native bytes on truncation, malformed events or breach. DeepSeek and P2 OpenAI finite behavior remain unchanged; the direct client and gateway remain DeepSeek-only.",
      "dependsOn": [],
      "ownedPaths": [
        "Llm/",
        "Llm.lean",
        "tests/core/",
        "tests/fixtures/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "core checks prove split invariance, text and tool-call delta accumulation, model and finish reason extraction, missing-vs-zero usage and final usage-only extraction",
        "checks prove [DONE] versus clean EOF, hard pending-event/response limits on the accepted prefix, malformed/truncated facts and native byte preservation",
        "DeepSeek and P2 OpenAI finite/provider checks remain unchanged green and no OpenAI client/gateway route is added",
        "behavior contracts pin the OpenAI Chat streaming observation and usage boundaries"
      ],
      "commit": "core: observe OpenAI Chat Completions streams"
    }
  ]
}
```
