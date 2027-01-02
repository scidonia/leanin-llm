# leanin-llm OpenAI Responses streaming roadmap

This roadmap adds the pure-core OpenAI Responses streaming observer and usage extraction on top
of the P6 Responses admission, planning and finite provider. It completes the pure-core Responses
surface before direct-client or gateway integration.

## Decisions

- The Responses streaming observer lives in the pure core, consumes the shared SSE scanner and
  preserves named `event:` names and event payloads across CR/LF/CRLF, UTF-8 and chunk splits.
- Completion follows Responses event types (`response.completed`, `response.failed`,
  `response.incomplete`, error events) rather than `[DONE]`; clean EOF is not completion and
  `[DONE]` is not required.
- Text and tool item deltas are accumulated, model/status/finish facts and usage tokens are
  extracted from the terminal response payload, missing usage is distinguished from zero usage,
  and hard pending-event/response limits apply on the accepted prefix with unchanged native bytes.
- Direct-client dispatch, gateway routes and other providers remain outside this item; the client
  continues to refuse `(openai, .responses)` until its observer/classification integration lands.

## Items

- **P7 - OpenAI Responses streaming observer.** The pure core observes OpenAI Responses SSE across
  split boundaries, accumulates text and tool item deltas, honors Responses terminal event types
  and error events without requiring `[DONE]`, extracts response usage and distinguishes missing
  from zero usage, enforces hard pending-event/response limits on the accepted prefix, and
  preserves observed facts and unchanged native bytes on truncation, malformed events or breach.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-responses-stream-v1",
  "base": "76e34c7fcbb9606bcb842b98e9d20d860e2d0ada",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "RESPONSES2",
      "name": "OpenAI Responses streaming observer",
      "owner": "P7",
      "surface": [
        "Llm/OpenAI/Responses/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P7",
      "title": "OpenAI Responses streaming observer",
      "outcome": "The pure core observes OpenAI Responses SSE with split invariance across CR/LF/CRLF, UTF-8 and chunk boundaries, preserves named event names and payloads, accumulates text and tool item deltas, honors response.completed/response.failed/response.incomplete and error events without requiring [DONE] or treating clean EOF as completion, extracts model/status/usage tokens and distinguishes missing from zero usage, enforces hard pending-event and response limits on the accepted prefix, and preserves observed facts and unchanged native bytes on truncation, malformed events or breach. DeepSeek, OpenAI Chat and Responses finite behavior remain unchanged; direct client, gateway and other providers remain outside this item.",
      "dependsOn": [],
      "ownedPaths": [
        "Llm/",
        "Llm.lean",
        "tests/core/",
        "tests/fixtures/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "core checks prove Responses named-event framing, split invariance and absence of [DONE] dependence",
        "observer checks prove text/tool deltas, terminal completed/failed/incomplete and error events, missing versus zero usage and unchanged native bytes",
        "hard-limit checks prove accepted-prefix accounting, prompt settlement, truncation facts and unchanged DeepSeek/OpenAI Chat behavior",
        "client retains its Responses refusal and no gateway or other provider route is added",
        "behavior contracts pin the Responses streaming observation and limit boundaries"
      ],
      "commit": "core: observe OpenAI Responses streams"
    }
  ]
}
```
