import Llm.Error
import Llm.Limits

/-!
# `LlmClientLeanin.Error`

The client's closed error vocabulary. Credential lookup refuses with a closed code that carries
no secret material; every pre-dispatch, head, body and lifecycle refusal maps to one closed
`ExchangeError` constructor with no URL, credential, payload or provider prose.
-/

namespace LlmClientLeanin

/-- A closed credential-lookup refusal: the store had no entry for the reference, or the store
refused the lookup. No constructor carries the reference label or any secret material. -/
inductive CredentialError where
  | missing
  | refused
deriving DecidableEq, Repr

/-- The closed error vocabulary of one exchange. Admission and planning refusals carry the pure
core's payload-free `Llm.Error.Error`; credential, transport, protocol and lifecycle refusals
carry only their closed kind and, for a body bound, the bounded size. A stream pending-event
limit breach carries only the core's `Llm.Limits.LimitBreach` counts. No constructor carries a
URL, credential, request or response payload, or provider prose. -/
inductive ExchangeError where
  | refused (error : Llm.Error.Error)
  | credential (error : CredentialError)
  | cancelled
  | deadline
  | tlsFailure
  | transportFailure
  | protocolFailure
  | bodyTooLarge (bytes : Nat)
  | limitBreach (breach : Llm.Limits.LimitBreach)
  | closed
  | wrongLane
deriving DecidableEq, Repr

end LlmClientLeanin
