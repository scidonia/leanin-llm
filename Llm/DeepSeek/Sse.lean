import Llm.Limits

/-!
# `Llm.DeepSeek.Sse`

A bounded, split-invariant Server-Sent Events byte scanner. Bytes are scanned one at a time;
response-byte and pending-event bounds are enforced before buffering, so a byte that would
exceed a bound is never stored and a huge single chunk cannot defeat the bound. Line endings
may be LF, CRLF or CR-only (including CR at one chunk boundary and LF at the next); lines are
decoded as UTF-8 only once complete, so multi-byte characters split across chunks join
correctly and invalid UTF-8 in a line is treated as a malformed data line without crashing or
breaching. Comments and non-data fields are ignored, multiple `data:` lines join with `"\n"`,
and a blank line dispatches a non-empty event payload.
-/

namespace Llm.DeepSeek.Sse

open Llm.Limits

/-- A dispatched event payload: the record's `data:` lines joined with `"\n"`. -/
structure SseEvent where
  data : String
deriving DecidableEq, Repr

/-- Read-only facts of a reached SSE scanner state. -/
structure SseSnapshot where
  observedBytes : Nat
  eventCount : Nat
  breach : Option LimitBreach
  pendingEventAtEnd : Bool
deriving DecidableEq, Repr

private structure SseStateImpl where
  /-- Buffered bytes of the current line, reversed (`head` is the last byte read). -/
  pendingLine : List UInt8
  /-- Buffered `data:` line values of the current event, reversed. -/
  pendingData : List String
  /-- Bytes buffered for the current pending event block (line and data bytes). -/
  pendingBytes : Nat
  /-- Whether the previous accepted byte was a CR whose LF continuation is still possible. -/
  pendingCR : Bool
  observedBytes : Nat
  eventCount : Nat
  breach : Option LimitBreach
  pendingEventAtEnd : Bool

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
    pendingBytes := 0
    pendingCR := false
    observedBytes := 0
    eventCount := 0
    breach := none
    pendingEventAtEnd := false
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
event record on a blank line. -/
private def finishLine {α} (onEvent : α → SseEvent → α) (st : SseStateImpl) (acc : α) :
    SseStateImpl × α :=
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
        let st1 := { st0 with pendingData := [], pendingBytes := 0 }
        if data.isEmpty then
          (st1, acc)
        else
          let acc1 := onEvent acc { data := data }
          ({ st1 with eventCount := st1.eventCount + 1 }, acc1)
      else if line.startsWith ":" then
        (st0, acc)
      else
        let (field, value) := extractField line
        if field == "data" then
          ({ st0 with pendingData := (stripLeadingSpace value :: st0.pendingData) }, acc)
        else
          (st0, acc)

/-- Process one byte under the stream bounds. Both response and pending-event bounds are
checked strictly before the byte is observed or buffered; the offending byte is never
buffered and the recorded breach carries `observed = limit + 1`. -/
private def stepByte {α} (limits : StreamLimits) (onEvent : α → SseEvent → α)
    (st : SseStateImpl) (acc : α) (b : UInt8) : SseStateImpl × α :=
  if limits.exceedsResponseBytes (st.observedBytes + 1) then
    match limits.maxResponseBytes with
    | some limit => ({ st with breach := some (LimitBreach.responseBytesAt limit) }, acc)
    | none => (st, acc)
  else if st.pendingCR && b == 10 then
    -- LF continuing a CR line ending: the CR already completed the line.
    ({ st with observedBytes := st.observedBytes + 1, pendingCR := false }, acc)
  else
    let isLineBreak := b == 13 || b == 10
    if !isLineBreak && limits.exceedsPendingEventBytes (st.pendingBytes + 1) then
      ({ st with breach := (some (LimitBreach.pendingEventBytesAt limits.maxPendingEventBytes)) },
        acc)
    else
      let st1 := { st with observedBytes := st.observedBytes + 1, pendingCR := false }
      if b == 13 then
        let (st2, acc2) := finishLine onEvent st1 acc
        ({ st2 with pendingCR := true }, acc2)
      else if b == 10 then
        finishLine onEvent st1 acc
      else
        ({ st1 with pendingLine := (b :: st1.pendingLine), pendingBytes := st1.pendingBytes + 1 }, acc)

private def foldBytes {α} (limits : StreamLimits) (onEvent : α → SseEvent → α) :
    List UInt8 → SseStateImpl → α → SseStateImpl × α
  | [], st, acc => (st, acc)
  | b :: rest, st, acc =>
      if st.breach.isSome then
        (st, acc)
      else
        let (st1, acc1) := stepByte limits onEvent st acc b
        if st1.breach.isSome then
          (st1, acc1)
        else
          foldBytes limits onEvent rest st1 acc1

/-- Fold a chunk of response bytes into the scanner state and an arbitrary accumulator,
dispatching every completed non-empty event to `onEvent`. Bounds are enforced before
buffering; after a breach further bytes are ignored. -/
def foldChunk {α} (limits : StreamLimits) (state : SseState) (acc : α)
    (chunk : ByteArray) (onEvent : α → SseEvent → α) : SseState × α :=
  let (st', acc') := foldBytes limits onEvent chunk.toList (sseStateImpl state) acc
  (mkSseState st', acc')

/-- Record whether an incomplete pending line or event existed at end of stream and drop it
without dispatching. Idempotent. -/
def finish (state : SseState) : SseState :=
  let st := sseStateImpl state
  let hasPending := !st.pendingLine.isEmpty || !st.pendingData.isEmpty
  mkSseState {
    st with
    pendingLine := [],
    pendingData := [],
    pendingBytes := 0,
    pendingCR := false,
    pendingEventAtEnd := st.pendingEventAtEnd || hasPending
  }

/-- Read-only facts of a scanner state: observed bytes, dispatched event count, any limit
breach and whether an incomplete pending line/event was dropped at end. -/
def snapshot (state : SseState) : SseSnapshot :=
  let st := sseStateImpl state
  {
    observedBytes := st.observedBytes
    eventCount := st.eventCount
    breach := st.breach
    pendingEventAtEnd := st.pendingEventAtEnd
  }

end Llm.DeepSeek.Sse
