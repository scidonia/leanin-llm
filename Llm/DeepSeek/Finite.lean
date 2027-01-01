import Llm.Json
import Llm.Usage
import Llm.Limits
import Llm.Lifecycle
import Llm.DeepSeek.Snapshot
import Llm.DeepSeek.UsageFacts

/-!
# `Llm.DeepSeek.Finite`

Pure interpretation of a complete DeepSeek JSON response body. Classification checks the HTTP
status first: a non-200 response is a provider error carrying only the status with no code
extraction; a 200 body is parsed as a strict JSON object, a top-level `error` object is a
provider error carrying only the bounded code-or-type, and only then is the minimum completion
shape required: a non-empty `choices` array of objects with at least one choice carrying a
`message` object. Message text is never required or inspected, so a tool-call response without
text content succeeds. Malformed bodies use the existing `.malformedStream` outcome. The
payload-free snapshot retains model, latest finish reason and usage facts, with no provider
message or raw bytes.
-/

namespace Llm.DeepSeek

open Llm.Json
open Llm.Usage
open Llm.Limits

/-- The observed snapshot of a malformed finite body: no usage, model or finish reason, with
the response byte count retained. -/
def malformedSnapshot (bytes : ByteArray) : ObserveSnapshot :=
  {
    usage := UsageReport.empty
    finishReason := none
    observedModel := none
    done := false
    trailingUsage := false
    eventCount := 0
    jsonEventCount := 0
    invalidEventCount := 0
    usageEventCount := 0
    observedBytes := bytes.size
    breach := none
    sawErrorEvent := false
    errorEventType := none
    errorEventCode := none
    pendingEventAtEnd := false
    observationTruncated := false
  }

private def hasErrorObject (members : List (String × JsonNode)) : Bool :=
  match findMember "error" members with
  | some (.object _) => true
  | _ => false

private def errorFieldsOfMembers (members : List (String × JsonNode)) : ErrorFields :=
  match findMember "error" members with
  | some (.object errorMembers) => extractErrorFields errorMembers
  | _ => {}

private def snapshotOfMembers (members : List (String × JsonNode))
    (observedBytes : Nat) : ObserveSnapshot :=
  let errorFields := errorFieldsOfMembers members
  let (usage, usageEventCount) :=
    match findMember "usage" members with
    | some (.object usageMembers) =>
        ({ parseUsageObject usageMembers with availability := .complete }, 1)
    | _ => (UsageReport.empty, 0)
  {
    usage := usage
    finishReason := latestFinishReason members
    observedModel := observedModelOf members
    done := true
    trailingUsage := false
    eventCount := 0
    jsonEventCount := 1
    invalidEventCount := 0
    usageEventCount := usageEventCount
    observedBytes := observedBytes
    breach := none
    sawErrorEvent := hasErrorObject members
    errorEventType := errorFields.errorType
    errorEventCode := errorFields.errorCode
    pendingEventAtEnd := false
    observationTruncated := false
  }

/-- Strictly parse a complete finite response body as a JSON object and return its payload-free
observation snapshot. A parse or root-shape failure is returned as the strict-JSON error; the
body-size bound admits the body itself so only JSON validity and nesting bounds apply. -/
def parseFiniteSnapshot (body : ByteArray) : Except Llm.Error.Error ObserveSnapshot := do
  let limits : RequestLimits := { RequestLimits.default with maxBodyBytes := body.size }
  let members ← parseStrictObject limits body
  pure (snapshotOfMembers members body.size)

private def hasCompletionShape (members : List (String × JsonNode)) : Bool :=
  match findMember "choices" members with
  | some (.array items) =>
      !items.isEmpty &&
      items.all (fun item =>
        match item with
        | .object _ => true
        | _ => false) &&
      items.any (fun item =>
        match item with
        | .object choice =>
            match findMember "message" choice with
            | some (.object _) => true
            | _ => false
        | _ => false)
  | _ => false

/-- The pure finite response classification: the terminal outcome and its payload-free
observation snapshot. -/
structure FiniteResult where
  outcome : Llm.Lifecycle.AttemptOutcome
  snapshot : ObserveSnapshot
deriving DecidableEq, Repr

/-- Classify a complete finite response body under its HTTP status. Non-200 yields a provider
error carrying only the status and no code extraction; for 200, strict JSON parse failure or a
non-object root is malformed, a top-level error object is a provider error carrying only the
bounded code-or-type before any success-shape check, then the minimum completion shape yields
success, otherwise the body is malformed. -/
def classifyFinite (status : Nat) (body : ByteArray) : FiniteResult :=
  if status != 200 then
    { outcome := .providerError (some status) none
      snapshot := malformedSnapshot body }
  else
    let limits : RequestLimits := { RequestLimits.default with maxBodyBytes := body.size }
    match parseStrictObject limits body with
    | .error _ =>
        { outcome := .malformedStream, snapshot := malformedSnapshot body }
    | .ok members =>
        match findMember "error" members with
        | some (.object errorMembers) =>
            let fields := extractErrorFields errorMembers
            { outcome := .providerError none fields.codeOrType
              snapshot := snapshotOfMembers members body.size }
        | _ =>
            if hasCompletionShape members then
              { outcome := .success, snapshot := snapshotOfMembers members body.size }
            else
              { outcome := .malformedStream, snapshot := malformedSnapshot body }

end Llm.DeepSeek
