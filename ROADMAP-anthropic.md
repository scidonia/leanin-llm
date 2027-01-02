# leanin-llm Anthropic Messages core roadmap

This roadmap starts the Anthropic Messages provider on top of the completed OpenAI Chat and
Responses work. It covers pure-core admission, planning, prepared upstream request and finite
classification; streaming observation and client/gateway integration are later increments.

## Decisions

- Provider identity is `anthropic`; the operation identifies Anthropic Messages.
- The Messages request surface admits strict bounded JSON with non-empty `model`, non-empty
  `messages` and required `max_tokens`, preserves native bytes and unknown non-routing fields,
  and rejects routing/authority overrides and unsupported privileged fields.
- Planning resolves the Anthropic deployment through the validated registry and builds the
  provider-prepared `/v1/messages` upstream request with the required `anthropic-version` header,
  deployment-selected `anthropic-beta` where configured, and sealed body bytes unchanged.
- Finite classification handles Anthropic Messages success/error shapes, content text/tool-use
  blocks, stop reasons, input/output usage tokens and malformed/empty/non-200 responses.
- Streaming observation, direct client and gateway integration for Anthropic remain outside this
  item. DeepSeek, OpenAI Chat and OpenAI Responses behavior is unchanged.

## Items

- **P10 - Anthropic Messages core provider.** The pure core admits `anthropic` Messages requests
  and classifies finite Anthropic Messages success and error responses, plans the deployment
  through the validated registry and prepares the Messages upstream request with allowlisted
  headers and unchanged sealed body bytes. Tests use the synthetic Anthropic counterexample
  fixtures plus additional hand-written fixtures; no Anthropic streaming, client or gateway route
  is added.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-anthropic-v1",
  "base": "e97e9731320fcb8b14252811a267b907491c9007",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "ANTHROPIC1",
      "name": "Anthropic Messages core provider",
      "owner": "P10",
      "surface": [
        "Llm/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P10",
      "title": "Anthropic Messages core provider",
      "outcome": "The pure core admits anthropic Messages requests under strict bounded JSON with non-empty model/messages and required max_tokens, rejects routing/authority overrides and unsupported privileged modes while preserving native bytes; planning resolves the deployment through the validated registry and builds the provider-prepared /v1/messages upstream request with allowlisted headers (including anthropic-version and configured anthropic-beta) and sealed body bytes; finite classification covers Anthropic Messages success/error shapes, text/tool-use content blocks, stop reasons, input/output usage tokens, missing/zero usage, malformed/empty bodies and non-200 errors. DeepSeek, OpenAI Chat and OpenAI Responses behavior remain unchanged; Anthropic streaming, direct client and gateway remain unimplemented.",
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
        "core checks prove strict Anthropic Messages admission, native byte preservation, routing/authority refusal and model/messages/max_tokens selectors",
        "planning checks prove deployment resolution, /v1/messages path, anthropic-version/configured anthropic-beta headers and unchanged sealed body bytes",
        "finite classification checks cover Anthropic success, provider errors, text/tool-use content, stop reasons, usage tokens, missing/zero usage, malformed/empty and non-200 responses",
        "DeepSeek and OpenAI core/client/gateway checks remain unchanged green and no Anthropic client/gateway/streaming route is added",
        "behavior contracts pin the Anthropic Messages admission, planning and finite-classification boundaries"
      ],
      "commit": "core: add Anthropic Messages provider"
    }
  ]
}
```
