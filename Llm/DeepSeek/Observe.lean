import Llm.Limits
import Llm.Json
import Llm.Usage
import Llm.Lifecycle
import Llm.DeepSeek.Snapshot
import Llm.DeepSeek.Sse
import Llm.DeepSeek.UsageFacts

/-!
# `Llm.DeepSeek.Observe`

DeepSeek SSE stream observation over the bounded scanner. Each dispatched event is either the
terminal `[DONE]` sentinel or a strict-JSON object; malformed events and duplicate keys count as
invalid without crashing or breaching. Valid objects record the model, latest finish reason,
in-band error type/code (never the message or payload), and the latest cumulative usage snapshot.
Nested cache and reasoning counts stay separate from input/output totals, repeated usage
replaces rather than sums, and every observed fact is retained on truncation, breach or
malformed events.

Bound semantics: the scanner records both a pending-event breach (`StreamLimits.maxPendingEventBytes`)
and a response-byte breach (`StreamLimits.maxResponseBytes`) as model states and stops consuming
bytes after the first breach. In the client, a pending-event breach is a hard exchange limit
(settled promptly; only the valid leading prefix before the offending byte is delivered), while a
response-byte breach is observation-only (raw bytes continue to be delivered and the retained
breach is promoted at clean end). Both bounds record `limit + 1` as the first offending byte and
never count that byte in `observedBytes`.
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

/-- The empty observer state. -/
def observeStart : ObserveState :=
  mkObserveState {}

private def hasEmptyChoices (members : List (String × JsonNode)) : Bool :=
  match findMember "choices" members with
  | none => true
  | some (.array []) => true
  | some _ => false

private def processChunkObject (facts : ObserveFacts)
    (members : List (String × JsonNode)) : ObserveFacts :=
  let facts1 := { facts with jsonEventCount := facts.jsonEventCount + 1 }
  let facts2 :=
    match observedModelOf members with
    | some model => { facts1 with observedModel := some model }
    | none => facts1
  let facts3 := { facts2 with finishReason := latestFinishReason members facts2.finishReason }
  let facts4 :=
    match findMember "error" members with
    | some (.object errorMembers) =>
        let fields := extractErrorFields errorMembers facts3.errorEventType facts3.errorEventCode
        { facts3 with
          sawErrorEvent := true,
          errorEventType := fields.errorType,
          errorEventCode := fields.errorCode }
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

private def nextChunkState (limits : StreamLimits) (impl : ObserveStateImpl)
    (chunk : ByteArray) : ObserveStateImpl :=
  if impl.facts.done then
    impl
  else
    let whole := foldOneChunk limits impl chunk
    if whole.facts.done then
      foldUntilDone limits impl chunk.toList
    else
      whole

/-- Fold one response chunk into the observer. Events are dispatched through the bounded SSE
scanner; `[DONE]` sets `done` and stops consuming further events or bytes. -/
def observeChunk (limits : StreamLimits) (state : ObserveState) (chunk : ByteArray) :
    ObserveState :=
  let impl := observeStateImpl state
  if impl.facts.done then
    state
  else
    mkObserveState (nextChunkState limits impl chunk)

/-- The result of folding one chunk into the observer: the updated observer state, the accepted
leading byte count of the chunk and any limit breach now recorded. On a breach the accepted
count is the number of bytes strictly before the first offending byte, equal to the increase in
the scanner's `observedBytes`; the offending byte and every later byte are excluded. With no
breach the accepted count is the chunk length (or zero when observation was already finished). -/
structure ObserveProgress where
  state : ObserveState
  acceptedBytes : Nat
  breach : Option LimitBreach

/-- Fold one chunk into the observer and report how many leading bytes of the chunk were
accepted, together with any limit breach reached during the fold. This is the pure progress
projection of `observeChunk`: the returned state equals `observeChunk limits state chunk`, the
accepted prefix is the bytes strictly before the first offending byte on a breach, and earlier
usage facts remain retained on the returned state. -/
def observeChunkProgress (limits : StreamLimits) (state : ObserveState)
    (chunk : ByteArray) : ObserveProgress :=
  let impl := observeStateImpl state
  let before := (Sse.snapshot impl.sse)
  if impl.facts.done then
    { state := state, acceptedBytes := 0, breach := before.breach }
  else
    let nextImpl := nextChunkState limits impl chunk
    let after := Sse.snapshot nextImpl.sse
    { state := mkObserveState nextImpl
      acceptedBytes :=
        match after.breach with
        | some _ => after.observedBytes - before.observedBytes
        | none => chunk.size
      breach := after.breach }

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
