# leanin-llm provider expansion roadmap

This roadmap starts the provider expansion sequence after the DeepSeek core, direct client, gateway,
telemetry hooks and runtime-lane proof. The accepted provider order is DeepSeek Chat Completions,
OpenAI Chat Completions, OpenAI Responses, Anthropic Messages, then Azure hosting variants. The
first item records small synthetic counterexamples before any second provider is implemented.

## Decisions

- DeepSeek remains the only implemented provider in this increment. No OpenAI Chat, OpenAI
  Responses, Anthropic Messages or Azure protocol implementation is added here.
- Synthetic, hand-written fixtures capture the cross-provider differences early: named SSE events
  with no unnamed `data` event, streams without `[DONE]`, completion in named terminal events,
  usage in first, last or intermediate frames rather than always a final usage-only frame, and
  provider-specific options or deployment/query selection outside the JSON body.
- Shared framing and observation code must not assume DeepSeek's `[DONE]`, unnamed-event or
  final-usage conventions. Any shared abstraction is exercised across chunk splits and named
  events with no raw customer data.

## Items

- **P1 - Provider wire counterexamples.** Add synthetic fixtures for OpenAI Chat Completions,
  OpenAI Responses, Anthropic Messages and Azure hosting conventions, and a pure check that
  exercises the shared SSE scanner/observer boundaries across those fixtures: named events, no
  `[DONE]`, completion in named terminal events, usage in first/last/intermediate frames, and
  provider-specific options or deployment/query selection. The check proves event names, data
  and split invariance are preserved and that DeepSeek's `[DONE]` and final-usage assumptions are
  not applied to the counterexamples; documentation records the provider order and the
  DeepSeek-only implementation boundary.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-providers-v1",
  "base": "fa1154932e7d08b88d890adeb680421b0401a1e5",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "P1",
      "title": "Provider wire counterexamples",
      "outcome": "Synthetic hand-written fixtures for OpenAI Chat Completions, OpenAI Responses, Anthropic Messages and Azure hosting conventions and a pure check exercise the shared SSE scanner/observer boundaries: named SSE events, no [DONE], completion in named terminal events, usage in first/last/intermediate frames, and provider-specific options or deployment/query selection. The check proves event names, data and split invariance are preserved and that DeepSeek [DONE] and final-usage assumptions are not applied to the counterexamples; documentation records the provider order and DeepSeek-only implementation boundary. No new provider protocol is implemented.",
      "dependsOn": [],
      "ownedPaths": [
        "Llm/",
        "tests/core/",
        "tests/fixtures/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "synthetic fixtures cover OpenAI Chat, OpenAI Responses, Anthropic Messages and Azure counterexamples without raw customer data",
        "a pure core check exercises named events, no [DONE], non-final usage and provider-specific options/deployment query conventions across chunk splits",
        "the core import boundary remains provider-neutral and absent-provider checks prove no second protocol is implemented",
        "behavior contracts pin the counterexample fixtures and scanner boundary"
      ],
      "commit": "core: add provider wire counterexamples"
    }
  ]
}
```
