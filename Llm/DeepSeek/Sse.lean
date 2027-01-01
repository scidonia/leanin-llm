import Llm.Limits

/-!
# `Llm.DeepSeek.Sse`

A bounded, split-invariant Server-Sent Events byte scanner. Bytes are scanned one at a time;
the hard pending-event bound is checked before buffering, so a non-line-break byte that would
exceed `StreamLimits.maxPendingEventBytes` is never stored, is never counted in the observed or
framed byte totals, and a huge single chunk cannot defeat the bound. On a tie with a response
cap, the hard pending-event breach wins because it is checked first.

The optional `StreamLimits.maxResponseBytes` bound limits observation only. Once a byte would
exceed it, the scanner records `observationTruncated`, stops admitting bytes to observation and
stops dispatching optional events, while lightweight framing continues: line endings, line and
event boundaries, pending-byte accounting and the hard pending-event limit stay active. The
offending observation byte is still accepted into framing, so a later oversized event is
detected even after observation has stopped.

Line endings may be LF, CRLF or CR-only (including CR at one chunk boundary and LF at the
next); lines are decoded as UTF-8 only once complete, so multi-byte characters split across
chunks join correctly and invalid UTF-8 in a line is treated as a malformed data line without
crashing or breaching. Comments and other fields are ignored, multiple `data:` lines join
with `"\n"`, and a blank line completes a record with non-empty data; an empty data buffer
dispatches nothing. A record's `event:` name is preserved on the dispatched event: the last
`event:` value before the blank line wins, with one leading space stripped, and a completed
record resets the pending event name.
-/

namespace Llm.DeepSeek.Sse

open Llm.Limits

/-- A dispatched event payload: the record's `data:` lines joined with `"\n"`, together with
the record's optional `event:` name. -/
structure SseEvent where
  data : String
  eventName : Option String := none
deriving DecidableEq, Repr

/-- Read-only facts of a reached SSE scanner state. `observedBytes` counts bytes admitted to
observation, `framedBytes` counts bytes accepted by lightweight framing before any hard
breach, and `breach` records only the hard pending-event breach. -/
structure SseSnapshot where
  observedBytes : Nat
  framedBytes : Nat
  eventCount : Nat
  breach : Option LimitBreach
  pendingEventAtEnd : Bool
  observationTruncated : Bool
deriving DecidableEq, Repr

private structure SseStateImpl where
  /-- Buffered bytes of the current line, reversed (`head` is the last byte read). -/
  pendingLine : List UInt8
  /-- Buffered `data:` line values of the current event, reversed. -/
  pendingData : List String
  /-- The current event's `event:` name, if any (last value before a blank line wins). -/
  pendingEventName : Option String
  /-- Bytes buffered for the current pending event block (line and data bytes). -/
  pendingBytes : Nat
  /-- Whether the previous accepted byte was a CR whose LF continuation is still possible. -/
  pendingCR : Bool
  observedBytes : Nat
  framedBytes : Nat
  eventCount : Nat
  breach : Option LimitBreach
  pendingEventAtEnd : Bool
  observationTruncated : Bool

/-- Opaque bounded scanner state. It exposes only read-only snapshot facts and has no public
pending-buffer projection. -/
@[irreducible] def SseState : Type := SseStateImpl

private def mkSseState (state : SseStateImpl) : SseState := by
  unfold SseState
  exact state

private def sseStateImpl (state : SseState) : SseStateImpl := by
  unfold SseState at state
  exact state

/-- The empty scanner state. -/
def empty : SseState :=
  mkSseState {
    pendingLine := []
    pendingData := []
    pendingEventName := none
    pendingBytes := 0
    pendingCR := false
    observedBytes := 0
    framedBytes := 0
    eventCount := 0
    breach := none
    pendingEventAtEnd := false
    observationTruncated := false
  }

private def joinDataLines : List String → String
  | [] => ""
  | [line] => line
  | line :: rest => line ++ "\n" ++ joinDataLines rest

private def extractField (line : String) : String × String :=
  match line.splitOn ":" with
  | [] => ("", "")
  | [only] => (only, "")
  | head :: rest => (head, String.intercalate ":" rest)

private def stripLeadingSpace (value : String) : String :=
  match value.toList with
  | ' ' :: rest => String.ofList rest
  | _ => value

/-- Complete the current line: decode it as UTF-8, interpret the SSE field and dispatch the
event record on a blank line. While observation is active the event is dispatched to `onEvent`
and counted; after observation truncation it is routed to `onFramedEvent` without counting or
changing observation facts. -/
private def finishLine {α} (onEvent onFramedEvent : α → SseEvent → α)
    (observationActive : Bool) (st : SseStateImpl) (acc : α) : SseStateImpl × α :=
  let bytes := ByteArray.mk st.pendingLine.reverse.toArray
  let st0 := { st with pendingLine := [] }
  match String.fromUTF8? bytes with
  | none =>
      -- Invalid UTF-8 in a line is a malformed data line: ignore it without crashing or
      -- breaching, and leave the rest of the event block intact.
      (st0, acc)
  | some line =>
      if line.isEmpty then
        let data := joinDataLines st.pendingData.reverse
        let eventName := st.pendingEventName
        let st1 := { st0 with pendingData := [], pendingEventName := none, pendingBytes := 0 }
        if data.isEmpty then
          (st1, acc)
        else if observationActive then
          let acc1 := onEvent acc { data := data, eventName := eventName }
          ({ st1 with eventCount := st1.eventCount + 1 }, acc1)
        else
          let acc1 := onFramedEvent acc { data := data, eventName := eventName }
          (st1, acc1)
      else if line.startsWith ":" then
        (st0, acc)
      else
        let (field, value) := extractField line
        if field == "data" then
          ({ st0 with pendingData := (stripLeadingSpace value :: st0.pendingData) }, acc)
        else if field == "event" then
          let eventValue := stripLeadingSpace value
          ({ st0 with pendingEventName :=
              if eventValue.isEmpty then none else some eventValue }, acc)
        else
          (st0, acc)

/-- Process one byte under the stream bounds. The hard pending-event bound is checked first for
non-line-break bytes; on a breach the offending byte is never buffered or counted and the
recorded breach carries `observed = limit + 1`. Only an admitted framing byte reaches the
observation budget: a byte that would exceed `maxResponseBytes` sets `observationTruncated` and
stops observation admission while still advancing framing, pending-byte accounting and line
state. -/
private def stepByte {α} (limits : StreamLimits) (onEvent onFramedEvent : α → SseEvent → α)
    (st : SseStateImpl) (acc : α) (b : UInt8) : SseStateImpl × α :=
  let isLineBreak := b == 13 || b == 10
  if !isLineBreak && limits.exceedsPendingEventBytes (st.pendingBytes + 1) then
    ({ st with breach := some (LimitBreach.pendingEventBytesAt limits.maxPendingEventBytes) }, acc)
  else
    let admitObservation :=
      !st.observationTruncated && !limits.exceedsResponseBytes (st.observedBytes + 1)
    let observationTruncated := st.observationTruncated || !admitObservation
    let st1 := {
      st with
      observedBytes := if admitObservation then st.observedBytes + 1 else st.observedBytes
      framedBytes := st.framedBytes + 1
      observationTruncated := observationTruncated
      pendingCR := false
    }
    let observationActive := !observationTruncated
    if st.pendingCR && b == 10 then
      -- LF continuing a CR line ending: the CR already completed the line.
      (st1, acc)
    else if b == 13 then
      let (st2, acc2) := finishLine onEvent onFramedEvent observationActive st1 acc
      ({ st2 with pendingCR := true }, acc2)
    else if b == 10 then
      finishLine onEvent onFramedEvent observationActive st1 acc
    else
      ({ st1 with
          pendingLine := (b :: st1.pendingLine)
          pendingBytes := st1.pendingBytes + 1 }, acc)

private def foldBytes {α} (limits : StreamLimits) (onEvent onFramedEvent : α → SseEvent → α) :
    List UInt8 → SseStateImpl → α → SseStateImpl × α
  | [], st, acc => (st, acc)
  | b :: rest, st, acc =>
      if st.breach.isSome then
        (st, acc)
      else
        let (st1, acc1) := stepByte limits onEvent onFramedEvent st acc b
        if st1.breach.isSome then
          (st1, acc1)
        else
          foldBytes limits onEvent onFramedEvent rest st1 acc1

/-- Fold a chunk of response bytes into the scanner state and an arbitrary accumulator.
Completed non-empty events are routed to `onEvent` while observation is active and to
`onFramedEvent` once observation truncation has stopped optional dispatch, so lightweight
framing can keep recognizing protocol completion without changing observation facts. The hard
pending-event bound is enforced before buffering; after a hard breach further bytes are
ignored. -/
def foldChunkFramed {α} (limits : StreamLimits) (state : SseState) (acc : α)
    (chunk : ByteArray)
    (onEvent : α → SseEvent → α)
    (onFramedEvent : α → SseEvent → α) : SseState × α :=
  let (st', acc') :=
    foldBytes limits onEvent onFramedEvent chunk.toList (sseStateImpl state) acc
  (mkSseState st', acc')

/-- Fold a chunk of response bytes into the scanner state and an arbitrary accumulator,
dispatching every completed non-empty event observed before observation truncation to
`onEvent`. Bounds are enforced before buffering; after observation truncation no event is
dispatched, while framing and the hard pending-event limit continue, and after a hard breach
further bytes are ignored. -/
def foldChunk {α} (limits : StreamLimits) (state : SseState) (acc : α)
    (chunk : ByteArray) (onEvent : α → SseEvent → α) : SseState × α :=
  foldChunkFramed limits state acc chunk onEvent (fun acc _ => acc)

/-- Record whether an incomplete pending line or event existed at end of stream and drop it
without dispatching. Idempotent. -/
def finish (state : SseState) : SseState :=
  let st := sseStateImpl state
  let hasPending := !st.pendingLine.isEmpty || !st.pendingData.isEmpty ||
    st.pendingEventName.isSome
  mkSseState {
    st with
    pendingLine := [],
    pendingData := [],
    pendingEventName := none,
    pendingBytes := 0,
    pendingCR := false,
    pendingEventAtEnd := st.pendingEventAtEnd || hasPending
  }

/-- Read-only facts of a scanner state: bytes admitted to observation, bytes accepted by
framing, actively dispatched event count, any hard limit breach, whether an incomplete pending
line/event was dropped at end, and whether observation truncation was recorded. -/
def snapshot (state : SseState) : SseSnapshot :=
  let st := sseStateImpl state
  {
    observedBytes := st.observedBytes
    framedBytes := st.framedBytes
    eventCount := st.eventCount
    breach := st.breach
    pendingEventAtEnd := st.pendingEventAtEnd
    observationTruncated := st.observationTruncated
  }

end Llm.DeepSeek.Sse
