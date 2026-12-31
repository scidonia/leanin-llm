import Llm.Error
import Llm.Limits
import Llm.Json
import Llm.Deployment
import Llm.DeepSeek.Inspect

/-!
# `Llm.Request`

Provider-dispatched request admission and the opaque validated request. A caller supplies only a
provider, an operation, native body bytes and optional native headers; there is no field for a
host, URL, origin, path, query, authority or caller credential, so a caller target cannot be
expressed. Admission preserves the input bytes unchanged and exposes only a payload-free summary.
-/

namespace Llm.Request

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.DeepSeek.Inspect

/-- A provider-native request as supplied by the caller. -/
structure RequestInput where
  provider : ProviderId
  operation : Operation
  body : ByteArray
  nativeHeaders : List (String × String) := []

/-- The admission summary of a validated request. It carries no payload bytes. -/
structure RequestSummary where
  provider : ProviderId
  operation : Operation
  requestedModel : String
  mode : Mode
  bodyBytesCount : Nat
  nativeHeaderCount : Nat
deriving DecidableEq, Repr

private structure ValidatedRequestImpl where
  summaryValue : RequestSummary
  bodyValue : ByteArray

/-- An admitted request binding its summary and original body bytes. It is built only by
admission and exposes only its summary; the body bytes stay sealed. -/
@[irreducible] def ValidatedRequest : Type := ValidatedRequestImpl

private def mkValidatedRequest (summaryValue : RequestSummary) (bodyValue : ByteArray) :
    ValidatedRequest := by
  unfold ValidatedRequest
  exact { summaryValue := summaryValue, bodyValue := bodyValue }

/-- The payload-free summary of an admitted request. -/
def summary (request : ValidatedRequest) : RequestSummary := by
  unfold ValidatedRequest at request
  have impl : ValidatedRequestImpl := request
  exact impl.summaryValue

private def admitDeepSeek (limits : RequestLimits) (input : RequestInput) :
    Except Error ValidatedRequest := do
  match input.operation with
  | .chatCompletions => pure ()
  | _ => throw { code := .unsupportedParameter, param := some "operation" }
  match input.nativeHeaders with
  | [] => pure ()
  | _ :: _ => throw { code := .unsupportedHeader }
  if limits.exceedsBodyBytes input.body.size then
    throw { code := .requestTooLarge }
  let inspected ← inspectBody limits input.body
  let summaryValue : RequestSummary := {
    provider := input.provider
    operation := input.operation
    requestedModel := inspected.model
    mode := inspected.mode
    bodyBytesCount := input.body.size
    nativeHeaderCount := input.nativeHeaders.length
  }
  pure (mkValidatedRequest summaryValue input.body)

/-- Admit a native request under the request limits, dispatching by provider. Unknown providers,
unsupported operations, caller native headers for DeepSeek and over-limit bodies are refused
before any JSON is parsed. -/
def admit (limits : RequestLimits) (input : RequestInput) : Except Error ValidatedRequest :=
  match input.provider.value with
  | "deepseek" => admitDeepSeek limits input
  | _ => .error { code := .unsupportedParameter, param := some "provider" }

end Llm.Request
