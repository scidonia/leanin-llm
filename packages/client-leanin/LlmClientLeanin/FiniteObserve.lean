import Llm.Json
import Llm.Usage
import Llm.Limits
import Llm.DeepSeek.Snapshot

/-!
# `LlmClientLeanin.FiniteObserve`

Pure observation of a complete bounded DeepSeek finite JSON response. The strict JSON object is
parsed through `Llm.Json.parseStrictObject` and its top-level `model`, latest `finish_reason` and
`usage` object are mapped into the core's `Llm.DeepSeek.ObserveSnapshot`, mirroring the pinned
SSE observer's usage mapping: `prompt_tokens`, `completion_tokens`, `total_tokens`,
`prompt_cache_hit_tokens`, `prompt_cache_miss_tokens` and
`completion_tokens_details.reasoning_tokens` (nested cache/reasoning kept separate from
input/output totals, repeated keys rejected, malformed responses counted as invalid). Usage
availability is `complete` only when a usage object is present, `unknown` otherwise; the snapshot
records `eventCount = 0`, `trailingUsage = false` and `observedBytes = body.size`.
-/

namespace LlmClientLeanin.FiniteObserve

open Llm.Json
open Llm.Usage
open Llm.Limits
open Llm.DeepSeek

private def isAsciiDigit (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

private def natOfJson? : JsonNode → Option Nat
  | .number lexeme =>
      if lexeme.isEmpty || !lexeme.toList.all isAsciiDigit then
        none
      else
        some (lexeme.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0)
  | _ => none

private def countOfJson? (node : Option JsonNode) : Count :=
  match node with
  | some n =>
      match natOfJson? n with
      | some value => .known value
      | none => .missing
  | none => .missing

private def findMember (name : String) (members : List (String × JsonNode)) :
    Option JsonNode :=
  match members.find? (fun (key, _) => key == name) with
  | some (_, value) => some value
  | none => none

private def parseUsageObject (members : List (String × JsonNode)) : UsageReport :=
  let input := countOfJson? (findMember "prompt_tokens" members)
  let output := countOfJson? (findMember "completion_tokens" members)
  let totalReported := countOfJson? (findMember "total_tokens" members)
  let cacheRead := countOfJson? (findMember "prompt_cache_hit_tokens" members)
  let reasoning :=
    match findMember "completion_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "reasoning_tokens" details)
    | _ => .missing
  let nativeExtras :=
    match findMember "prompt_cache_miss_tokens" members with
    | some node =>
        match natOfJson? node with
        | some value => [("prompt_cache_miss_tokens", value)]
        | none => []
    | none => []
  {
    availability := .complete
    input := input
    output := output
    totalReported := totalReported
    cacheRead := cacheRead
    cacheWrite := .missing
    reasoning := reasoning
    nativeExtras := nativeExtras
  }

private def hasErrorObject (members : List (String × JsonNode)) : Bool :=
  match findMember "error" members with
  | some (.object _) => true
  | _ => false

private def latestFinishReason (members : List (String × JsonNode)) : Option String :=
  match findMember "choices" members with
  | some (.array items) =>
      items.foldl (fun acc item =>
        match item with
        | .object choice =>
            match findMember "finish_reason" choice with
            | some (.string value) => some value
            | _ => acc
        | _ => acc) none
  | _ => none

private def snapshotOfMembers (members : List (String × JsonNode))
    (observedBytes : Nat) : ObserveSnapshot :=
  let observedModel :=
    match findMember "model" members with
    | some (.string model) => some model
    | _ => none
  let (usage, usageEventCount) :=
    match findMember "usage" members with
    | some (.object usageMembers) =>
        (parseUsageObject usageMembers, 1)
    | _ => (UsageReport.empty, 0)
  {
    usage := usage
    finishReason := latestFinishReason members
    observedModel := observedModel
    done := true
    trailingUsage := false
    eventCount := 0
    jsonEventCount := 1
    invalidEventCount := 0
    usageEventCount := usageEventCount
    observedBytes := observedBytes
    breach := none
    sawErrorEvent := hasErrorObject members
    errorEventType := none
    errorEventCode := none
    pendingEventAtEnd := false
  }

/-- The observed snapshot of a malformed finite body: no usage, model or finish reason, with the
response byte count retained. -/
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
  }

/-- Parse a complete finite response body strictly and return its observation snapshot. -/
def parseSnapshot (bytes : ByteArray) : Except Llm.Error.Error ObserveSnapshot := do
  let limits : RequestLimits := { RequestLimits.default with maxBodyBytes := bytes.size }
  let members ← parseStrictObject limits bytes
  pure (snapshotOfMembers members bytes.size)

end LlmClientLeanin.FiniteObserve
