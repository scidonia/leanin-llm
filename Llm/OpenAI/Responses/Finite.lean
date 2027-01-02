import Llm.OpenAI.Finite

/-!
# `Llm.OpenAI.Responses.Finite`

Pure interpretation of a complete OpenAI Responses JSON response body. Classification checks
the HTTP status first: a non-200 response is a provider error carrying only the status with no
JSON parse or code extraction; a 200 body is parsed as a strict JSON object, a top-level
`error` object is a provider error carrying only the bounded code-or-type before any success
shape check, and only then is the minimum response shape required: a non-empty `output` array
of JSON objects with at least one recognized text message item (`type` `"message"` with an
array `content`) or tool item (`type` `"function_call"`, `"custom_tool_call"` or `"tool_call"`
with a string `name`). Item content and arguments are never inspected. Malformed bodies use the
existing `.malformedStream` outcome. The payload-free snapshot retains model, top-level status
or finish reason, and mapped Responses usage facts, with no provider message or raw bytes.
-/

namespace Llm.OpenAI.Responses

open Llm.Json
open Llm.Usage
open Llm.Limits
open Llm.OpenAI

private def hasErrorObject (members : List (String × JsonNode)) : Bool :=
  match findMember "error" members with
  | some (.object _) => true
  | _ => false

private def errorFieldsOfMembers (members : List (String × JsonNode)) : ErrorFields :=
  match findMember "error" members with
  | some (.object errorMembers) => extractErrorFields errorMembers
  | _ => {}

private def statusOf (members : List (String × JsonNode)) : Option String :=
  match findMember "status" members with
  | some (.string value) => some value
  | _ =>
      match findMember "finish_reason" members with
      | some (.string value) => some value
      | _ => none

private def responsesUsage (members : List (String × JsonNode)) : UsageReport :=
  let input := countOfJson? (findMember "input_tokens" members)
  let output := countOfJson? (findMember "output_tokens" members)
  let totalReported := countOfJson? (findMember "total_tokens" members)
  let cacheRead :=
    match findMember "input_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "cached_tokens" details)
    | _ => .missing
  let reasoning :=
    match findMember "output_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "reasoning_tokens" details)
    | _ => .missing
  {
    availability := .unknown
    input := input
    output := output
    totalReported := totalReported
    cacheRead := cacheRead
    cacheWrite := .missing
    reasoning := reasoning
    nativeExtras := []
  }

private def snapshotOfMembers (members : List (String × JsonNode))
    (observedBytes : Nat) : Llm.Snapshot.ObserveSnapshot :=
  let errorFields := errorFieldsOfMembers members
  let (usage, usageEventCount) :=
    match findMember "usage" members with
    | some (.object usageMembers) =>
        ({ responsesUsage usageMembers with availability := .complete }, 1)
    | _ => (UsageReport.empty, 0)
  {
    usage := usage
    finishReason := statusOf members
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

/-- Strictly parse a complete finite Responses body as a JSON object and return its payload-free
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

private def isRecognizedOutputItem (node : JsonNode) : Bool :=
  match node with
  | .object item =>
      match findMember "type" item with
      | some (.string "message") =>
          match findMember "content" item with
          | some (.array _) => true
          | _ => false
      | some (.string "function_call") =>
          match findMember "name" item with
          | some (.string _) => true
          | _ => false
      | some (.string "custom_tool_call") =>
          match findMember "name" item with
          | some (.string _) => true
          | _ => false
      | some (.string "tool_call") =>
          match findMember "name" item with
          | some (.string _) => true
          | _ => false
      | _ => false
  | _ => false

private def hasResponseShape (members : List (String × JsonNode)) : Bool :=
  match findMember "output" members with
  | some (.array items) =>
      !items.isEmpty &&
      items.all isObject &&
      items.any isRecognizedOutputItem
  | _ => false

/-- Classify a complete finite Responses body under its HTTP status. Non-200 yields a
provider error carrying only the status with no parse or code extraction; for 200, strict JSON
parse failure or a non-object root is malformed, a top-level error object is a provider error
carrying only the bounded code-or-type before any success-shape check, then the minimum response
shape yields success, otherwise the body is malformed. -/
def classifyFinite (status : Nat) (body : ByteArray) : Llm.OpenAI.FiniteResult :=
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
            if hasResponseShape members then
              { outcome := .success, snapshot := snapshotOfMembers members body.size }
            else
              { outcome := .malformedStream, snapshot := malformedSnapshot body }

end Llm.OpenAI.Responses
