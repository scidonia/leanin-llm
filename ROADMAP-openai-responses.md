# leanin-llm OpenAI Responses core roadmap

This roadmap starts the OpenAI Responses provider on top of the completed OpenAI Chat core,
streaming, direct-client and gateway work. It covers the pure core admission, planning, prepared
upstream request and finite-response classification; streaming observation and client/gateway
integration are later increments.

## Decisions

- Provider identity remains `openai`; operation identifies Chat Completions versus Responses.
- The Responses request surface admits strict bounded JSON with a non-empty `model` and `input`
  (string or array) and optional boolean `stream`, rejects routing/authority overrides and
  unsupported privileged fields, and preserves native bytes and unknown non-routing fields.
- Planning resolves the OpenAI deployment through the validated registry and builds the
  provider-prepared Responses upstream request without caller targets, credentials or model
  rewrites. Finite classification handles Responses success/error shapes, output text/tool items,
  finish/status reasons, usage tokens and malformed/empty/non-200 responses.
- Streaming observation, direct client and gateway integration for Responses remain outside this
  item. DeepSeek and OpenAI Chat Completions behavior is unchanged.

## Items

- **P6 - OpenAI Responses core provider.** The pure core admits `openai` Responses requests and
  classifies finite OpenAI Responses success and error responses, plans the deployment through the
  validated registry and prepares the Responses upstream request with allowlisted headers and
  unchanged sealed body bytes. Tests use the synthetic Responses counterexample fixtures plus
  additional hand-written fixtures; no Responses streaming, client or gateway route is added.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-responses-v1",
  "base": "7962f1d1241b94ddb51f4ae85cfee5f6fdeff202",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "RESPONSES1",
      "name": "OpenAI Responses core provider",
      "owner": "P6",
      "surface": [
        "Llm/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P6",
      "title": "OpenAI Responses core provider",
      "outcome": "The pure core admits openai Responses requests under strict bounded JSON with non-empty model and input and optional boolean stream, rejects routing/authority overrides and unsupported privileged modes while preserving native bytes; planning resolves the deployment through the validated registry and builds the provider-prepared Responses upstream request with allowlisted headers and sealed body bytes; finite classification covers OpenAI Responses success/error shapes, output text/tool items, finish/status reasons, usage tokens, missing/zero usage, malformed/empty bodies and non-200 errors. DeepSeek and OpenAI Chat Completions behavior are unchanged; Responses streaming, direct client and gateway remain unimplemented.",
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
        "core checks prove strict OpenAI Responses admission, native byte preservation, routing/authority refusal and model/input/stream selectors",
        "planning checks prove deployment resolution, provider-prepared Responses upstream path/headers and unchanged sealed body bytes",
        "finite classification checks cover Responses success, provider errors, output text/tool items, finish/status reasons, usage tokens, missing/zero usage, malformed/empty and non-200 responses",
        "DeepSeek and OpenAI Chat core/client/gateway checks remain unchanged green and no Responses client/gateway/streaming route is added",
        "behavior contracts pin the OpenAI Responses admission, planning and finite-classification boundaries"
      ],
      "commit": "core: add OpenAI Responses provider"
    }
  ]
}
```
