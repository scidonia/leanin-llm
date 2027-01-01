import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Delivery
import LlmGatewayLeanin.Handoff
import LlmGatewayLeanin.Headers
import LlmGatewayLeanin.Body
import LlmGatewayLeanin.Policy
import LlmGatewayLeanin.Exchange
import LlmGatewayLeanin.Route

/-!
# `LlmGatewayLeanin`

The loopback HTTP/1.1 gateway for native DeepSeek Chat Completions requests over the pinned
LeanIn `v0.37.0` and `http-server-leanin` `v0.37.0` server packages and the direct
`LlmClientLeanin` client.

The public vocabulary is re-exported here: `chatCompletionsPath`, `StaticBearer`,
`GatewayConfig`, `GatewayError`, `Error.toResponse`, `Headers`, `Body`, `Policy`,
`Delivery`, `Handoff`, `Exchange.Runner`, `Route.start` and `Route.GatewayServer`.
-/
