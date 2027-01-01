# leanin-llm OpenAI Chat Completions roadmap

This roadmap covers the first non-DeepSeek provider in the accepted provider order. It adds pure
core admission, planning and finite-response classification for OpenAI Chat Completions on top of
the generic deployment/request model and the P1 provider wire counterexamples. The direct client
and gateway remain DeepSeek-only in this increment.

## Decisions

- Provider identity is `openai`; operation is Chat Completions. OpenAI Chat request admission,
  planning and finite classification live in the pure core and use the existing opaque request,
  plan and prepared-upstream types where their provider-neutral invariants hold.
- Admission preserves native request bytes, requires a strict bounded JSON object with a non-empty
  string model, a non-empty messages array and an optional boolean stream, and rejects routing or
  authority override fields and unsupported privileged/provider-hosted modes.
- Deployment selection uses the existing validated registry keyed by `(provider, operation,
  requestedModel)`; a caller cannot supply an origin, path, credential or upstream model rewrite.
- Finite classification handles OpenAI Chat success and provider error shapes, tool calls, finish
  reasons, missing/zero usage, malformed and empty bodies, and non-200 errors without reserialising
  the body. Streaming observation, the direct client and the gateway route are not part of this
  item.

## Items

- **P2 - OpenAI Chat Completions core provider.** The pure core admits `openai` Chat Completions
  requests under the request limits, plans them through the validated deployment registry, builds the
  provider-prepared upstream request for a planned exchange, and classifies finite OpenAI Chat
  responses and provider errors. Synthetic fixtures and checks prove strict admission and native
  byte preservation, routing/authority refusal, deployment resolution without model rewrite,
  prepared-request credential and target invariants, finite success/error/tool/usage/malformed
  classification, and that DeepSeek behavior is unchanged. The direct client and gateway stay
  DeepSeek-only.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-v1",
  "base": "3d575282a4985633abd7dfd2599324e7a93897a0",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "OPENAI1",
      "name": "OpenAI Chat Completions core provider",
      "owner": "P2",
      "surface": [
        "Llm/OpenAI/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P2",
      "title": "OpenAI Chat Completions core provider",
      "outcome": "The pure core admits openai Chat Completions requests under request limits with strict bounded JSON, a non-empty model and messages array and optional boolean stream, rejecting routing/authority override fields and unsupported privileged modes while preserving native bytes. Planning resolves the deployment through the validated registry without caller target or model rewrite, builds the provider-prepared upstream request with allowlisted headers and sealed body bytes, and classifies finite OpenAI Chat success and error responses including tool calls, finish reasons, missing/zero usage, malformed/empty bodies and non-200 errors. DeepSeek behavior is unchanged and the direct client and gateway remain DeepSeek-only.",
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
        "core checks prove strict OpenAI Chat admission, native byte preservation, routing/authority refusal and model/messages/stream selectors",
        "planning and prepared-request checks prove deployment selection without caller target, credential or model rewrite",
        "finite classification checks cover OpenAI success, provider errors, tool calls, finish reasons, missing/zero usage, malformed/empty and non-200 responses",
        "DeepSeek core/client/gateway checks remain unchanged green and no OpenAI client/gateway route is added",
        "behavior contracts pin the OpenAI admission, planning and finite-classification boundaries"
      ],
      "commit": "core: add OpenAI Chat Completions provider"
    }
  ]
}
```
