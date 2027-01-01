# leanin-llm OpenAI Chat direct-client roadmap

This roadmap covers direct-client provider dispatch for OpenAI Chat Completions on top of the P2
OpenAI admission/planning/finite provider and P3 OpenAI streaming observer. It makes the OpenAI
Chat provider usable through the direct LeanIn client while keeping the gateway DeepSeek-only.

## Decisions

- The direct client dispatches by request provider between DeepSeek and OpenAI Chat Completions;
  DeepSeek behavior, public client behavior and credentials remain unchanged.
- OpenAI Chat planning, prepared upstream headers/path, finite classification and streaming
  observation use the pure-core `Llm.OpenAI` functions and existing opaque plan/upstream values.
- Provider credentials are resolved only after admission and planning; no caller target, origin or
  credential is accepted in a request. Prepared upstream requests remain the only provider-prepared
  type.
- The direct client keeps loopback TLS verification, deadlines, cancellation, one upstream POST per
  attempt, one terminal observation and one cleanup release. The gateway route and other providers
  remain outside this item.

## Items

- **P4 - OpenAI Chat direct-client provider dispatch.** The direct LeanIn client submits OpenAI
  Chat Completions finite and streaming exchanges as well as DeepSeek exchanges through provider
  dispatch on the core admission/planning/prepared-upstream/finite/observer functions. Tests prove
  OpenAI finite success/error/tool/usage and streaming success/error/usage observations, TLS
  trust/CA/hostname verification, cancellation/deadline/cleanup, one upstream POST per attempt,
  prepared-request headers and unchanged native bytes, credential refusal, and unchanged DeepSeek
  behavior. The gateway stays DeepSeek-only.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-client-v1",
  "base": "c880d69bac5c63834c7a7a70241a86beccd44f4f",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "OPENAI3",
      "name": "OpenAI Chat direct-client dispatch",
      "owner": "P4",
      "surface": [
        "packages/client-leanin/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P4",
      "title": "OpenAI Chat direct-client provider dispatch",
      "outcome": "The direct LeanIn client submits OpenAI Chat Completions finite and streaming exchanges as well as DeepSeek exchanges through provider dispatch on the core OpenAI admission, planning, prepared upstream, finite classification and streaming observer functions. Loopback TLS trust/CA/hostname verification, cancellation, deadlines, one upstream POST per attempt, one terminal observation, one cleanup release, prepared-request headers and unchanged native bytes, and credential refusal are proved with synthetic fixtures; DeepSeek behavior is unchanged and the gateway remains DeepSeek-only.",
      "dependsOn": [],
      "ownedPaths": [
        "Llm/",
        "Llm.lean",
        "packages/client-leanin/",
        "tests/client/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "client checks prove OpenAI Chat finite and streaming exchanges, usage/error/tool observations, TLS trust/CA/hostname refusal, cancellation/deadline/cleanup and one upstream POST per attempt",
        "prepared-request checks prove provider-selected headers/path/credentials and unchanged native request bytes",
        "DeepSeek client checks remain unchanged green, no gateway or other provider route is added, and import closure stays telemetry/server free",
        "behavior contracts pin the client provider-dispatch, credential and terminal-observation boundaries"
      ],
      "commit": "client: add OpenAI Chat provider dispatch"
    }
  ]
}
```
