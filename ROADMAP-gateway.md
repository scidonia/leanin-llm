# leanin-llm gateway roadmap

This roadmap covers the optional HTTP inference gateway increment on top of the pure DeepSeek core
and direct LeanIn client. The gateway accepts native DeepSeek Chat Completions requests on a
loopback HTTP route, authenticates callers, resolves one explicit deployment, and relays the
provider exchange without reserialising native bodies.

## Decisions

- The gateway is a separate package, `packages/gateway-leanin`, with its own `tests/gateway` area;
  the pure core and direct client keep no HTTP-server, gateway or telemetry dependency.
- Ingress path is `POST /deepseek/v1/chat/completions`. The deployment registry owns the upstream
  origin, path, credential reference and explicit model mapping; callers never supply a forwarding
  target or provider credential.
- Authentication is required before provider dispatch. A static bearer verifier serves loopback
  integration; an application-supplied verifier serves real deployments. Provider credentials are
  resolved only after authentication, admission and deployment selection.
- Request bodies are accepted as bounded strict JSON with native bytes preserved; duplicate keys,
  ambiguous routing fields and unsupported caller-supplied provider headers are refused before any
  provider call. Unknown inert extension fields survive byte-for-byte.
- Upstream failures are returned as bounded provider-shaped errors with safe status and machine-
  readable fields; raw provider bodies remain outside the default path. Provider credentials never
  appear in downstream headers or telemetry.
- Streaming forwards native SSE bytes unchanged. The pending-event cap is a hard exchange limit;
  downstream delivery and upstream completion remain separate facts. The handoff owner must not
  reap an unrelated concurrent exchange.

## Items

- **G1 - Gateway policy and finite DeepSeek route.** A loopback HTTP server route accepts
  `POST /deepseek/v1/chat/completions`, verifies a static bearer, admits a bounded native DeepSeek
  body, resolves one explicit deployment and performs one finite upstream exchange through the
  direct client, returning allowlisted response headers and the native body. Refusals make no
  provider call; provider credentials are injected only on the upstream leg; tests cover
  authentication, admission, deployment selection, error sanitisation, one upstream POST and
  unchanged bytes.
- **G2 - Gateway streaming DeepSeek route with bounded handoff ownership.** Depends on G1. The
  gateway streams native SSE bytes through the pinned server, enforces the pending-event hard limit,
  distinguishes upstream completion from downstream delivery, and owns handler-to-producer handoff
  with independent claim expiry or an equivalent request-scoped release so a failed head write for
  one request cannot reap another. Tests cover finite and streaming parity, tool-call fragments,
  early client close, cancellation, deadline races, sanitised pre-commit errors and sibling
  connections.

```json
{
  "version": 2,
  "collector": "dag/leanin-llm-gateway-v1",
  "base": "49e0a4fc6e54acf265be57d30975fd6150889405",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash tests/gate/run.sh",
  "interfaces": [
    {
      "id": "GATEWAY1",
      "name": "gateway package and route API",
      "owner": "G1",
      "surface": [
        "packages/gateway-leanin/"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "G1",
      "title": "Gateway policy and finite DeepSeek route",
      "outcome": "A loopback gateway route POST /deepseek/v1/chat/completions authenticates a static bearer, admits a bounded native DeepSeek Chat Completions request, resolves one explicit deployment with matching requested and upstream model, performs one finite upstream exchange through the direct client without reserialising the native body, returns allowlisted response headers and sanitised errors, and makes no provider call on refusal; provider credentials appear only on the upstream leg.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/gateway-leanin/",
        "tests/gateway/",
        "README.md",
        "AGENTS.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/gateway/run.sh covers accepted and refused authentication before provider dispatch, bounded strict JSON and routing-field admission, duplicate-key and unknown-extension handling, deployment selection and duplicate-key refusal, allowlisted response headers, sanitised upstream errors, one upstream POST and byte-identical native request body",
        "the gateway package builds with the pinned LeanIn and sc-http-lean server packages while the root core and direct client keep no server or gateway dependency",
        "behavior contracts pin the gateway route, admission, delivery and ownership boundaries"
      ],
      "commit": "gateway: add policy and finite DeepSeek route"
    },
    {
      "id": "G2",
      "title": "Gateway streaming DeepSeek route with bounded handoff ownership",
      "outcome": "The gateway streams native DeepSeek SSE bytes through the pinned server, enforces the pending-event hard exchange limit, preserves usage facts and distinguishes upstream completion from downstream delivery, and owns handler-to-producer handoff without reaping an unrelated concurrent exchange; loopback tests cover tool-call fragments, early client close, cancellation, deadline races, sanitised pre-commit errors and sibling connections.",
      "dependsOn": [
        "G1"
      ],
      "consumes": [
        "GATEWAY1"
      ],
      "ownedPaths": [
        "packages/gateway-leanin/",
        "tests/gateway/",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "packages/gateway-leanin/ and tests/gateway/ are shared with G1, which lands first; G2 builds the streaming route on the finite route and package layout G1 establishes.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "loopback gateway tests prove native SSE bytes unchanged, pending-event hard-limit settlement, usage facts retained, pre-commit sanitised errors, one upstream POST, downstream completion and upstream completion distinguished, and a failed head write does not reap a sibling exchange",
        "the gateway package builds with the pinned server and preserves the core/client import boundaries",
        "behavior contracts pin the gateway route, admission, delivery and ownership boundaries"
      ],
      "commit": "gateway: stream DeepSeek exchanges with bounded handoff ownership"
    }
  ]
}
```
