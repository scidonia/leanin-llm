# leanin-llm OpenAI Responses gateway roadmap

This roadmap completes OpenAI Responses support in the optional HTTP gateway on top of the P8
direct-client operation-aware dispatch. It makes the gateway route DeepSeek, OpenAI Chat
Completions and OpenAI Responses while keeping Anthropic Messages and Azure hosting unimplemented.

## Decisions

- Gateway provider selection follows the admitted provider and operation and the configured
  deployment registry; DeepSeek and OpenAI Chat remain supported and unchanged.
- The gateway uses the existing policy, admission, prepared-request, direct-client provider
  dispatch, limits, handoff ownership, terminal exchange records and instrumentation surfaces.
- Credentials are resolved only after admission and planning and never become caller fields,
  response data or hook facts. Anthropic Messages and Azure remain absent.
- The core package provider guard is narrowed to the still-unimplemented providers, because the
  gateway now intentionally carries OpenAI Responses support.

## Items

- **P9 - OpenAI Responses gateway route.** The optional gateway admits and dispatches configured
  OpenAI Responses finite and streaming exchanges through operation-aware provider dispatch,
  enforcing static authentication, admission/body limits, deployment/credential resolution,
  deadlines, cancellation, early-close handoff ownership, terminal exchange records and
  instrumentation, and preserving DeepSeek and OpenAI Chat behavior. Tests prove Responses finite
  and streaming success/error/usage/tool/limit, credential and deployment refusal, downstream
  close/cancellation, terminal records and hook facts; no Anthropic or Azure route is added.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-responses-gateway-v1",
  "base": "799b194c7285b0e5d5d4920889b3d873201d55af",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "RESPONSES4",
      "name": "OpenAI Responses gateway route",
      "owner": "P9",
      "surface": [
        "packages/gateway-leanin/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P9",
      "title": "OpenAI Responses gateway route",
      "outcome": "The optional gateway admits and dispatches configured OpenAI Responses finite and streaming exchanges through operation-aware provider dispatch, enforcing static authentication, admission and body limits, deployment and credential resolution, deadlines, cancellation, early-close handoff ownership, terminal exchange records and instrumentation, while preserving DeepSeek and OpenAI Chat behavior and adding no Anthropic or Azure route.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/gateway-leanin/",
        "tests/gateway/",
        "tests/core/scenarios/openai_chat_check.lean",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "gateway checks prove OpenAI Responses finite and streaming success/error/usage/tool/limit exchanges, deployment and credential refusal, downstream close/cancellation, handoff ownership, terminal exchange records and telemetry hook facts",
        "DeepSeek and OpenAI Chat gateway checks remain unchanged green, no Anthropic/Azure route is added, and gateway import closure stays bounded",
        "the core package guard is updated to guard only still-unimplemented providers",
        "behavior contracts pin the gateway Responses admission, dispatch, delivery and ownership boundaries"
      ],
      "commit": "gateway: add OpenAI Responses route"
    }
  ]
}
```
