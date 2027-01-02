import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import Llm.Deployment
import Llm.DeepSeek.Plan
import Llm.OpenAI.Plan
import Llm.Lifecycle
import Llm.Limits
import LlmClientLeanin.Error

/-!
# `LlmClientLeanin.Config`

The public value vocabulary the client exchanges use: the response head, per-exchange options,
the finite result, and the trusted deployment, TLS and runtime configuration. Every value is
payload-free or configuration only; the provider credential lookups are caller-supplied functions
that run at dispatch and are never stored.
-/

namespace LlmClientLeanin

/-- The exact provider response status and header list. No body or credential projection exists. -/
structure ResponseHead where
  status : Nat
  headers : List (String × String)
deriving DecidableEq, Repr

/-- Per-exchange options. `deadlineMs` is an optional absolute offset in milliseconds on the
client's clock; no option is shared between exchanges. -/
structure ExchangeOptions where
  deadlineMs : Option Nat := none
deriving DecidableEq, Repr

/-- The native finite response bytes and the single terminal observation of the exchange. -/
structure FiniteResult where
  head : ResponseHead
  body : ByteArray
  observation : Llm.Lifecycle.Observation
deriving DecidableEq

/-- Trusted deployment, TLS and runtime configuration of a client. The deployment registry and
limits are pure values, the caller supplies the runtime hooks and clock, and each provider's
credential store is consulted exactly once per dispatch with the planned credential reference.
No field stores a credential, connection or socket. -/
structure ClientConfig where
  /-- The validated deployment registry the core plans against. -/
  deployments : Llm.Deployment.DeploymentRegistry
  /-- Request admission bounds. -/
  requestLimits : Llm.Limits.RequestLimits := {}
  /-- Stream observation bounds. In stream mode `StreamLimits.maxPendingEventBytes` is a hard
  exchange limit that remains active after optional observation stops: a breach settles promptly
  without waiting for EOF, delivers only the valid leading framed prefix strictly before the
  offending byte, retains earlier usage facts and observation truncation, and releases upstream
  once. `StreamLimits.maxResponseBytes` is observation-only: exceeding it stops optional event
  dispatch and JSON/usage observation while native byte delivery, lightweight framing and the
  hard pending-event limit continue; observation truncation is exposed separately from the
  terminal outcome, earlier usage facts are retained at partial availability, and clean end is
  classified by verified `[DONE]` completion. -/
  streamLimits : Llm.Limits.StreamLimits := {}
  /-- Transport-level bound on the assembled finite response body, distinct from `streamLimits`. -/
  finiteMaxResponseBytes : Nat := 1048576
  /-- Transport-level bound on a streamed or error response body enforced by the HTTP body
  policy, distinct from the observation-only `StreamLimits.maxResponseBytes`. -/
  maxResponseBytes : Nat := 1048576
  /-- The DeepSeek credential lookup run once at dispatch with the planned credential reference. -/
  credentialStore : Llm.Deployment.CredentialRef →
    IO (Except CredentialError Llm.DeepSeek.Credential)
  /-- The OpenAI credential lookup run once at dispatch with the planned credential reference.
  Defaults to closed refusal so an unconfigured client resolves no OpenAI credential. -/
  openAICredentialStore : Llm.Deployment.CredentialRef →
    IO (Except CredentialError Llm.OpenAI.Credential) := fun _ => pure (.error .refused)
  /-- The caller's runtime hooks. -/
  hooks : LeanIn.Runtime.Hooks
  /-- The caller's clock, used for every per-exchange deadline. -/
  clock : LeanIn.Runtime.Clock
  /-- Optional additional PEM CA file; verification is always enabled and never disabled. -/
  caFile : Option String := none
  /-- Optional TLS server-name override for SNI and peer-certificate verification. -/
  serverName : Option String := none
  /-- The total connect budget. -/
  connectTimeout : Std.Time.Millisecond.Offset := Std.Time.Millisecond.Offset.ofNat 10000
  /-- The finite drain deadline in milliseconds. -/
  drainDeadlineMs : Nat := 5000

end LlmClientLeanin
