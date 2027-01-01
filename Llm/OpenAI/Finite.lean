import Llm.Json
import Llm.Usage
import Llm.Limits
import Llm.Lifecycle
import Llm.Snapshot

/-!
# `Llm.OpenAI.Finite`

Pure interpretation of a complete OpenAI Chat Completions JSON response body. Classification
checks the HTTP status first: a non-200 response is a provider error carrying only the status
with no code extraction; a 200 body is parsed as a strict JSON object, a top-level `error`
object is a provider error carrying only the bounded code-or-type, and only then is the minimum
completion shape required: a non-empty `choices` array of objects with at least one choice
carrying a `message` object. Message text is never required or inspected, so a tool-call
response without text content succeeds. Malformed bodies use the existing `.malformedStream`
outcome. The payload-free snapshot retains model, latest finish reason and usage facts, with no
provider message or raw bytes.
-/

namespace Llm.OpenAI

open Llm.Json
open Llm.Usage
open Llm.Limits

/-- Look up a member by decoded key name in an object's ordered member list. -/
def findMember (name : String) (members : List (String × JsonNode)) : Option JsonNode :=
  match members.find? (fun (key, _) => key == name) with
  | some (_, value) => some value
  | none => none

private def isAsciiDigit (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

/-- Decode a non-negative integer JSON number lexeme, rejecting signs, fractions and
exponents. -/
def natOfJson? : JsonNode → Option Nat
  | .number lexeme =>
      if lexeme.isEmpty || !lexeme.toList.all isAsciiDigit then
        none
      else
        some (lexeme.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0)
  | _ => none

/-- Map an optional JSON member to a usage count; absent or non-natural-number values stay
`missing`. -/
def countOfJson? (node : Option JsonNode) : Count :=
  match node with
  | some n =>
      match natOfJson? n with
      | some value => .known value
      | none => .missing
  | none => .missing

/-- The maximum number of characters retained from an error type or code field. -/
def maxErrorFieldChars : Nat := 256

/-- Bound an error type or code field to `maxErrorFieldChars` characters. -/
def boundedErrorField (value : String) : String :=
  String.ofList (value.toList.take maxErrorFieldChars)

/-- Bounded in-band error type and code fields, never the provider message or payload. -/
structure ErrorFields where
  errorType : Option String := none
  errorCode : Option String := none
deriving DecidableEq, Repr

/-- Extract the bounded `type` and `code` string fields of a JSON error object, retaining the
previous value for a field that is absent or not a string. -/
def extractErrorFields (members : List (String × JsonNode))
    (previousType : Option String := none)
    (previousCode : Option String := none) : ErrorFields :=
  let errorType :=
    match findMember "type" members with
    | some (.string value) => some (boundedErrorField value)
    | _ => previousType
  let errorCode :=
    match findMember "code" members with
    | some (.string value) => some (boundedErrorField value)
    | _ => previousCode
  { errorType := errorType, errorCode := errorCode }

/-- Prefer the error code when present, otherwise the error type; never a provider message. -/
def errorCodeOrType (errorCode errorType : Option String) : Option String :=
  match errorCode with
  | some code => some code
  | none => errorType

/-- The code-or-type of an extracted error object. -/
def ErrorFields.codeOrType (fields : ErrorFields) : Option String :=
  errorCodeOrType fields.errorCode fields.errorType

/-- The string `model` member of an object, if present. -/
def observedModelOf (members : List (String × JsonNode)) : Option String :=
  match findMember "model" members with
  | some (.string model) => some model
  | _ => none

/-- The latest string `finish_reason` among an object's `choices` array, retaining `current`
when no choice carries one. -/
def latestFinishReason (members : List (String × JsonNode))
    (current : Option String := none) : Option String :=
  match findMember "choices" members with
  | some (.array items) =>
      items.foldl (fun acc item =>
        match item with
        | .object choice =>
            match findMember "finish_reason" choice with
            | some (.string value) => some value
            | _ => acc
        | _ => acc) current
  | _ => current

/-- Map an OpenAI Chat Completions usage object's members into a `UsageReport` with `unknown`
availability; the caller decides terminal availability. -/
def parseUsageObject (members : List (String × JsonNode)) : UsageReport :=
  let input := countOfJson? (findMember "prompt_tokens" members)
  let output := countOfJson? (findMember "completion_tokens" members)
  let totalReported := countOfJson? (findMember "total_tokens" members)
  let cacheRead :=
    match findMember "prompt_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "cached_tokens" details)
    | _ => .missing
  let reasoning :=
    match findMember "completion_tokens_details" members with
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

private def snapshotOfMembers (members : List (String × JsonNode))
    (observedBytes : Nat) : Llm.Snapshot.ObserveSnapshot :=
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
def parseFiniteSnapshot (body : ByteArray) :
    Except Llm.Error.Error Llm.Snapshot.ObserveSnapshot := do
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
  snapshot : Llm.Snapshot.ObserveSnapshot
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

end Llm.OpenAI
