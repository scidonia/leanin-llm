import Llm.Limits
import Llm.Json
import Llm.Usage
import Llm.Lifecycle
import Llm.DeepSeek.Sse

/-!
# `Llm.DeepSeek.Observe`

DeepSeek SSE stream observation over the bounded scanner. Each dispatched event is either the
terminal `[DONE]` sentinel or a strict-JSON object; malformed events and duplicate keys count as
invalid without crashing or breaching. Valid objects record the model, latest finish reason,
in-band error type/code (never the message or payload), and the latest cumulative usage snapshot.
Nested cache and reasoning counts stay separate from input/output totals, repeated usage
replaces rather than sums, and every observed fact is retained on truncation, breach or
malformed events.
-/

namespace Llm.DeepSeek

open Llm.Limits
open Llm.Usage
open Llm.Json
open Llm.DeepSeek.Sse

private structure ObserveFacts where
  usage : UsageReport := UsageReport.empty
  finishReason : Option String := none
  observedModel : Option String := none
  done : Bool := false
  trailingUsage : Bool := false
  eventCount : Nat := 0
  jsonEventCount : Nat := 0
  invalidEventCount : Nat := 0
  usageEventCount : Nat := 0
  sawErrorEvent : Bool := false
  errorEventType : Option String := none
  errorEventCode : Option String := none
  usageObserved : Bool := false

private structure ObserveStateImpl where
  sse : SseState := Sse.empty
  facts : ObserveFacts := {}

/-- Opaque observer state: a bounded SSE scanner plus accumulated DeepSeek facts and the
current usage snapshot. It exposes no pending-buffer projection. -/
@[irreducible] def ObserveState : Type := ObserveStateImpl

private def mkObserveState (state : ObserveStateImpl) : ObserveState := by
  unfold ObserveState
  exact state

private def observeStateImpl (state : ObserveState) : ObserveStateImpl := by
  unfold ObserveState at state
  exact state

/-- Read-only facts of an observed DeepSeek stream, with no payload, message or raw bytes. -/
structure ObserveSnapshot where
  usage : UsageReport
  finishReason : Option String
  observedModel : Option String
  done : Bool
  trailingUsage : Bool
  eventCount : Nat
  jsonEventCount : Nat
  invalidEventCount : Nat
  usageEventCount : Nat
  observedBytes : Nat
  breach : Option LimitBreach
  sawErrorEvent : Bool
  errorEventType : Option String
  errorEventCode : Option String
  pendingEventAtEnd : Bool
deriving DecidableEq, Repr

/-- The empty observer state. -/
def observeStart : ObserveState :=
  mkObserveState {}

private def maxErrorFieldChars : Nat := 256

private def boundedString (value : String) : String :=
  String.ofList (value.toList.take maxErrorFieldChars)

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
    availability := .unknown
    input := input
    output := output
    totalReported := totalReported
    cacheRead := cacheRead
    cacheWrite := .missing
    reasoning := reasoning
    nativeExtras := nativeExtras
  }

private def hasEmptyChoices (members : List (String × JsonNode)) : Bool :=
  match findMember "choices" members with
  | none => true
  | some (.array []) => true
  | some _ => false

private def latestFinishReason (members : List (String × JsonNode))
    (current : Option String) : Option String :=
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

private def processChunkObject (facts : ObserveFacts)
    (members : List (String × JsonNode)) : ObserveFacts :=
  let facts1 := { facts with jsonEventCount := facts.jsonEventCount + 1 }
  let facts2 :=
    match findMember "model" members with
    | some (.string model) => { facts1 with observedModel := some model }
    | _ => facts1
  let facts3 := { facts2 with finishReason := latestFinishReason members facts2.finishReason }
  let facts4 :=
    match findMember "error" members with
    | some (.object errorMembers) =>
        let errorType :=
          match findMember "type" errorMembers with
          | some (.string value) => some (boundedString value)
          | _ => facts3.errorEventType
        let errorCode :=
          match findMember "code" errorMembers with
          | some (.string value) => some (boundedString value)
          | _ => facts3.errorEventCode
        { facts3 with
          sawErrorEvent := true,
          errorEventType := errorType,
          errorEventCode := errorCode }
    | _ => facts3
  match findMember "usage" members with
  | some (.object usageMembers) =>
      let usage := parseUsageObject usageMembers
      { facts4 with
        usage := usage,
        usageObserved := true,
        usageEventCount := facts4.usageEventCount + 1,
        trailingUsage := facts4.trailingUsage || hasEmptyChoices members }
  | _ => facts4

private def handleEvent (facts : ObserveFacts) (event : SseEvent) : ObserveFacts :=
  if facts.done then
    facts
  else
    let facts1 := { facts with eventCount := facts.eventCount + 1 }
    if event.data == "[DONE]" then
      { facts1 with done := true }
    else
      match parseStrictJson RequestLimits.default event.data.toUTF8 with
      | .error _ =>
          { facts1 with invalidEventCount := facts1.invalidEventCount + 1 }
      | .ok (.object members) => processChunkObject facts1 members
      | .ok _ =>
          { facts1 with invalidEventCount := facts1.invalidEventCount + 1 }

private def foldOneChunk (limits : StreamLimits) (impl : ObserveStateImpl)
    (chunk : ByteArray) : ObserveStateImpl :=
  let (sse', facts') :=
    Sse.foldChunk limits impl.sse impl.facts chunk
      (fun facts event => handleEvent facts event)
  { sse := sse', facts := facts' }

/-- Replay a chunk byte by byte, stopping immediately after the byte that dispatches the
`[DONE]` event, so no trailing event or byte in the chunk is consumed. -/
private partial def foldUntilDone (limits : StreamLimits) (impl : ObserveStateImpl)
    (bytes : List UInt8) : ObserveStateImpl :=
  match bytes with
  | [] => impl
  | b :: rest =>
      if impl.facts.done || (Sse.snapshot impl.sse).breach.isSome then
        impl
      else
        let next := foldOneChunk limits impl (ByteArray.mk #[b])
        foldUntilDone limits next rest

/-- Fold one response chunk into the observer. Events are dispatched through the bounded SSE
scanner; `[DONE]` sets `done` and stops consuming further events or bytes. -/
def observeChunk (limits : StreamLimits) (state : ObserveState) (chunk : ByteArray) :
    ObserveState :=
  let impl := observeStateImpl state
  if impl.facts.done then
    state
  else
    let whole := foldOneChunk limits impl chunk
    if whole.facts.done then
      mkObserveState (foldUntilDone limits impl chunk.toList)
    else
      mkObserveState whole

/-- End the stream observation: finish the SSE scanner and return every observed fact, with
usage availability derived from whether usage was observed and the stream ended cleanly with
`[DONE]` and no breach. -/
def observeEnd (state : ObserveState) : ObserveSnapshot :=
  let impl := observeStateImpl state
  let sseFinished := Sse.finish impl.sse
  let sseSnapshot := Sse.snapshot sseFinished
  let facts := impl.facts
  let availability : UsageAvailability :=
    if !facts.usageObserved then
      .unknown
    else if facts.done && sseSnapshot.breach.isNone then
      .complete
    else
      .partial
  {
    usage := { facts.usage with availability := availability }
    finishReason := facts.finishReason
    observedModel := facts.observedModel
    done := facts.done
    trailingUsage := facts.trailingUsage
    eventCount := facts.eventCount
    jsonEventCount := facts.jsonEventCount
    invalidEventCount := facts.invalidEventCount
    usageEventCount := facts.usageEventCount
    observedBytes := sseSnapshot.observedBytes
    breach := sseSnapshot.breach
    sawErrorEvent := facts.sawErrorEvent
    errorEventType := facts.errorEventType
    errorEventCode := facts.errorEventCode
    pendingEventAtEnd := sseSnapshot.pendingEventAtEnd
  }

/-- Deterministically classify a clean transport end from the observed facts: a limit breach
wins, then an in-band provider error (with the recorded code, never a payload), then malformed
events, then success only when `[DONE]` was observed, otherwise truncation. -/
def classifyCleanEnd (snapshot : ObserveSnapshot) : Llm.Lifecycle.AttemptOutcome :=
  match snapshot.breach with
  | some breach => .limitBreach breach
  | none =>
      if snapshot.sawErrorEvent then
        let code :=
          match snapshot.errorEventCode with
          | some code => some code
          | none => snapshot.errorEventType
        .providerError none code
      else if snapshot.invalidEventCount > 0 then
        .malformedStream
      else if snapshot.done then
        .success
      else
        .truncated

end Llm.DeepSeek
