import Llm.Limits
import Llm.Lifecycle

/-!
# `LlmGatewayLeanin.Delivery`

The payload-free terminal record of one admitted streaming gateway exchange. The record carries
the local gateway exchange id, the single `Llm.Lifecycle.Observation` produced by the direct
client, whether the upstream exchange verified protocol completion, and the downstream delivery
outcome. Observation truncation is carried separately in `observation.observationTruncated`,
apart from the observation outcome and the delivery outcome, so no separate record field is
needed. The record carries no request or response body, header, URL or credential.
-/

namespace LlmGatewayLeanin

namespace Delivery

/-- How downstream delivery of one exchange ended, kept separate from the upstream observation. -/
inductive DeliveryOutcome where
  /-- The exchange failed before a streaming head was committed. -/
  | preCommitError
  /-- The exchange was reaped before its producer claimed the handoff. -/
  | notRun
  /-- Every upstream byte and the terminal framing were delivered. -/
  | delivered
  /-- The downstream response closed before delivery completed. -/
  | closedEarly
  /-- Delivery stopped at a stream limit breach. -/
  | limitBreach (breach : Llm.Limits.LimitBreach)
  /-- Delivery failed for another upstream or producer reason, including an upstream clean end
  without verified provider completion. -/
  | failed
  /-- The exchange settled at its absolute deadline. -/
  | deadline
deriving DecidableEq, Repr

/-- The single payload-free terminal record of one observed streaming exchange. -/
structure GatewayExchangeRecord where
  /-- The local gateway exchange id, unique per outbound submission. -/
  exchangeId : Nat
  /-- The single terminal observation produced by the direct client. -/
  observation : Llm.Lifecycle.Observation
  /-- Whether the upstream exchange settled `success` on verified protocol completion: the client
  observed the provider completion marker on a clean upstream end. Unverified completion, such as
  a clean upstream HTTP end without the marker after the observation-only response budget ran
  out, records `false`. -/
  upstreamCompleted : Bool
  /-- The downstream delivery outcome, kept separate from upstream completion. -/
  delivery : DeliveryOutcome
deriving DecidableEq, Repr

/-- The observer callback invoked once with the terminal record of each streaming exchange that
  yields an observation. -/
abbrev ExchangeObserver := GatewayExchangeRecord → IO Unit

end Delivery

end LlmGatewayLeanin
