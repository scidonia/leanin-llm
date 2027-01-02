# leanin-llm OpenAI Chat gateway roadmap

This roadmap completes OpenAI Chat Completions support in the optional HTTP gateway on top of
the P4 direct-client provider dispatch. It makes the gateway route OpenAI Chat requests as well
as DeepSeek while keeping OpenAI Responses, Anthropic Messages and Azure hosting unimplemented.

## Decisions

- Gateway provider selection follows the admitted request provider and the configured deployment
  registry; DeepSeek remains supported and unchanged.
- The gateway uses the existing policy, admission, prepared-request, direct-client provider
  dispatch, limits, handoff ownership, terminal exchange records and instrumentation surfaces.
- Credentials are resolved only after admission and planning and never become caller fields,
  response data or hook facts. OpenAI Responses, Anthropic Messages and Azure remain absent.
- The core package OpenAI-route guard is narrowed from the gateway to the still-unimplemented
  providers, because the gateway now intentionally carries OpenAI Chat support.

## Items

- **P5 - OpenAI Chat gateway route.** The optional gateway admits and dispatches configured
  OpenAI Chat Completions finite and streaming exchanges through provider dispatch, enforces static
  authentication, admission/body limits, deployment/credential resolution, deadlines,
  cancellation, early-close handoff ownership, terminal exchange records and instrumentation, and
  preserves DeepSeek behavior. Tests prove OpenAI finite and streaming success/error/usage/limit,
  credential and deployment refusal, downstream close/cancellation, terminal records and hook
  facts; no OpenAI Responses, Anthropic or Azure route is added.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-gateway-v1",
  "base": "fda8d8d79120482243e44aa8fbee6844e19a1613",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "OPENAI4",
      "name": "OpenAI Chat gateway route",
      "owner": "P5",
      "surface": [
        "packages/gateway-leanin/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P5",
      "title": "OpenAI Chat gateway route",
      "outcome": "The optional gateway admits and dispatches configured OpenAI Chat Completions finite and streaming exchanges through provider dispatch, enforcing static authentication, admission and body limits, deployment and credential resolution, deadlines, cancellation, early-close handoff ownership, terminal exchange records and instrumentation, while preserving DeepSeek behavior and adding no OpenAI Responses, Anthropic or Azure route.",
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
        "gateway checks prove OpenAI Chat finite and streaming success/error/usage/limit exchanges, deployment and credential refusal, downstream close/cancellation, handoff ownership, terminal exchange records and telemetry hook facts",
        "DeepSeek gateway checks remain unchanged green, no OpenAI Responses/Anthropic/Azure route is added, and gateway import closure stays core/client/server dependency bounded",
        "the core package guard is updated to guard only still-unimplemented providers",
        "behavior contracts pin the gateway OpenAI admission, dispatch, delivery and ownership boundaries"
      ],
      "commit": "gateway: add OpenAI Chat route"
    }
  ]
}
```
