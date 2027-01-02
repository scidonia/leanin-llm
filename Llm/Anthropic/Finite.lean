import Llm.OpenAI.Finite

/-!
# `Llm.Anthropic.Finite`

Pure interpretation of a complete Anthropic Messages JSON response body. Classification checks
the HTTP status first: a non-200 response is a provider error carrying only the status with no
JSON parse or code extraction; a 200 body is parsed as a strict JSON object, a top-level `error`
object is a provider error carrying only the bounded code-or-type before any success-shape
check, and only then is the minimum message shape required: a top-level `type` of `"message"`
and a non-empty `content` array of objects with at least one recognized `text` or `tool_use`
block. Block payload text, arguments and input are never inspected or retained. Malformed bodies
use the existing `.malformedStream` outcome. The payload-free snapshot retains model, raw
`stop_reason` and mapped usage facts, with no provider message or raw bytes.
-/

namespace Llm.Anthropic

open Llm.Json
open Llm.Usage
open Llm.Limits
open Llm.OpenAI

/-- The observed snapshot of a malformed finite body: no usage, model or finish reason, with
the response byte count retained. -/
def malformedSnapshot (bytes : ByteArray) : Llm.Snapshot.ObserveSnapshot :=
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

private def stopReasonOf (members : List (String × JsonNode)) : Option String :=
  match findMember "stop_reason" members with
  | some (.string value) => some value
  | _ => none

private def anthropicUsage (members : List (String × JsonNode)) : UsageReport :=
  let input := countOfJson? (findMember "input_tokens" members)
  let output := countOfJson? (findMember "output_tokens" members)
  let cacheRead := countOfJson? (findMember "cache_read_input_tokens" members)
  let cacheWrite := countOfJson? (findMember "cache_creation_input_tokens" members)
  {
    availability := .unknown
    input := input
    output := output
    totalReported := .missing
    cacheRead := cacheRead
    cacheWrite := cacheWrite
    reasoning := .missing
    nativeExtras := []
  }

private def snapshotOfMembers (members : List (String × JsonNode))
    (observedBytes : Nat) : Llm.Snapshot.ObserveSnapshot :=
  let errorFields := errorFieldsOfMembers members
  let (usage, usageEventCount) :=
    match findMember "usage" members with
    | some (.object usageMembers) =>
        ({ anthropicUsage usageMembers with availability := .complete }, 1)
    | _ => (UsageReport.empty, 0)
  {
    usage := usage
    finishReason := stopReasonOf members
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
def parseFiniteSnapshot (body : ByteArray) :
    Except Llm.Error.Error Llm.Snapshot.ObserveSnapshot := do
  let limits : RequestLimits := { RequestLimits.default with maxBodyBytes := body.size }
  let members ← parseStrictObject limits body
  pure (snapshotOfMembers members body.size)

private def isObject (node : JsonNode) : Bool :=
  match node with
  | .object _ => true
  | _ => false

private def isRecognizedBlock (node : JsonNode) : Bool :=
  match node with
  | .object block =>
      match findMember "type" block with
      | some (.string "text") =>
          match findMember "text" block with
          | some (.string _) => true
          | _ => false
      | some (.string "tool_use") =>
          match findMember "name" block with
          | some (.string _) => true
          | _ => false
      | _ => false
  | _ => false

private def hasMessageShape (members : List (String × JsonNode)) : Bool :=
  match findMember "type" members with
  | some (.string "message") =>
      match findMember "content" members with
      | some (.array items) =>
          !items.isEmpty &&
          items.all isObject &&
          items.any isRecognizedBlock
      | _ => false
  | _ => false

/-- The pure finite response classification: the terminal outcome and its payload-free
observation snapshot. -/
structure FiniteResult where
  outcome : Llm.Lifecycle.AttemptOutcome
  snapshot : Llm.Snapshot.ObserveSnapshot
deriving DecidableEq, Repr

/-- Classify a complete finite response body under its HTTP status. Non-200 yields a provider
error carrying only the status and no parse or code extraction; for 200, strict JSON parse
failure or a non-object root is malformed, a top-level error object is a provider error carrying
only the bounded code-or-type before any success-shape check, then the minimum message shape
yields success, otherwise the body is malformed. -/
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
            if hasMessageShape members then
              { outcome := .success, snapshot := snapshotOfMembers members body.size }
            else
              { outcome := .malformedStream, snapshot := malformedSnapshot body }

end Llm.Anthropic
