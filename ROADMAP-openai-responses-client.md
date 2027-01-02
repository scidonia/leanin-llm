# leanin-llm OpenAI Responses direct-client roadmap

This roadmap extends the direct LeanIn client with OpenAI Responses finite and streaming
exchanges on top of the P6 Responses core provider and P7 Responses streaming observer. It
replaces the temporary direct-client Responses refusal with real operation-aware dispatch while
keeping OpenAI Responses gateway routes and other providers unimplemented.

## Decisions

- The direct client dispatches by admitted provider and operation: DeepSeek Chat, OpenAI Chat
  Completions and OpenAI Responses; DeepSeek and Chat behavior remain unchanged.
- OpenAI Responses planning, prepared upstream request, finite classification and streaming
  observation use the pure-core `Llm.OpenAI.Responses` functions and existing opaque plan/upstream
  values.
- Provider credentials are resolved only after admission and planning; no caller target, origin or
  credential is accepted in a request. Prepared upstream requests remain the only provider-prepared
  type, and the client carries the operation through exchange observation/classification.
- The client keeps loopback TLS verification, deadlines, cancellation, one upstream POST per
  attempt, one terminal observation and one cleanup release. Gateway Responses routes and other
  providers remain outside this item.

## Items

- **P8 - OpenAI Responses direct-client provider dispatch.** The direct LeanIn client submits
  OpenAI Responses finite and streaming exchanges through operation-aware provider dispatch on
  the core Responses admission/planning/prepared-upstream/finite/observer functions while
  preserving DeepSeek and OpenAI Chat behavior. Tests prove Responses finite success/error/tool/
  usage and streaming success/error/usage observations, TLS, cancellation/deadline/cleanup, one
  upstream POST per attempt, prepared-request headers and unchanged native bytes, credential
  refusal, and that Responses gateway routes remain absent.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-openai-responses-client-v1",
  "base": "81fa1f36c0e99fcbb2d1ac46c089861b46ddecd8",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "RESPONSES3",
      "name": "OpenAI Responses direct-client dispatch",
      "owner": "P8",
      "surface": [
        "packages/client-leanin/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "P8",
      "title": "OpenAI Responses direct-client provider dispatch",
      "outcome": "The direct LeanIn client submits OpenAI Responses finite and streaming exchanges through operation-aware provider dispatch on the core Responses admission, planning, prepared upstream, finite classification and streaming observer functions while preserving DeepSeek and OpenAI Chat behavior. Loopback TLS trust/CA/hostname verification, cancellation, deadlines, one upstream POST per attempt, one terminal observation, one cleanup release, prepared-request headers and unchanged native bytes, and credential refusal are proved with synthetic fixtures; Responses gateway routes and other providers remain absent.",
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
        "client checks prove OpenAI Responses finite and streaming exchanges, usage/error/tool observations, TLS trust/CA/hostname refusal, cancellation/deadline/cleanup and one upstream POST per attempt",
        "prepared-request checks prove Responses upstream path/headers/credentials and unchanged native request bytes",
        "the previous direct-client Responses refusal is replaced by operation-aware dispatch and obsolete refusal assertions are removed",
        "DeepSeek and OpenAI Chat client checks remain unchanged green, no gateway or other provider route is added, and import closure stays telemetry/server free",
        "behavior contracts pin the Responses client dispatch, credential and terminal-observation boundaries"
      ],
      "commit": "client: add OpenAI Responses provider dispatch"
    }
  ]
}
```
