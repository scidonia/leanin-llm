import Llm

open Llm
open Llm.Limits
open Llm.DeepSeek

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def observeWith (limits : StreamLimits) (stream : String) : ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def main : IO Unit := do
  let combinedText := "data: 1234567"
  let combinedChunk := combinedText.toUTF8
  ensure (combinedChunk.size == 13)
    s!"combined fixture size {combinedChunk.size}, expected 13"
  let combinedLimits : StreamLimits :=
    { maxResponseBytes := some 8, maxPendingEventBytes := 12 }
  ensure (combinedLimits.maxResponseBytes == some 8 &&
      combinedLimits.maxPendingEventBytes == 12)
    "combined limits are not response 8 / pending 12"

  -- 1. Observation-only response cap followed by a hard pending-event breach in one chunk.
  let pCombined := observeChunkProgress combinedLimits observeStart combinedChunk
  ensure (pCombined.breach == some (.pendingEventBytes 13 12))
    s!"combined: breach {repr pCombined.breach}, expected pendingEventBytes 13 12"
  ensure (pCombined.acceptedBytes == 12)
    s!"combined: acceptedBytes {pCombined.acceptedBytes}, expected 12"
  let combinedSnap := observeEnd pCombined.state
  ensure (combinedSnap.observedBytes == 8)
    s!"combined: observedBytes {combinedSnap.observedBytes}, expected 8"
  ensure (combinedSnap.breach == some (.pendingEventBytes 13 12))
    s!"combined: snapshot breach {repr combinedSnap.breach}, expected pendingEventBytes 13 12"
  ensure (!combinedSnap.done)
    "combined: snapshot done is true"
  ensure (classifyCleanEnd combinedSnap == .limitBreach (.pendingEventBytes 13 12))
    s!"combined: classification {repr (classifyCleanEnd combinedSnap)}, expected limitBreach pendingEventBytes 13 12"

  -- 2. The same bytes split after byte 8 (after observation stop, before the pending breach).
  let firstChunk := "data: 12".toUTF8
  ensure (firstChunk.size == 8)
    s!"split: first chunk size {firstChunk.size}, expected 8"
  let secondChunk := "34567".toUTF8
  ensure (secondChunk.size == 5)
    s!"split: second chunk size {secondChunk.size}, expected 5"
  ensure (firstChunk.toList ++ secondChunk.toList == combinedChunk.toList)
    "split: chunks do not reassemble to the combined fixture"
  let pFirst := observeChunkProgress combinedLimits observeStart firstChunk
  ensure (pFirst.breach == none)
    s!"split: first breach {repr pFirst.breach}, expected none"
  ensure (pFirst.acceptedBytes == 8)
    s!"split: first acceptedBytes {pFirst.acceptedBytes}, expected 8"
  ensure (!(observeEnd pFirst.state).done)
    "split: first state is not live"
  let pSecond := observeChunkProgress combinedLimits pFirst.state secondChunk
  ensure (pSecond.breach == some (.pendingEventBytes 13 12))
    s!"split: second breach {repr pSecond.breach}, expected pendingEventBytes 13 12"
  ensure (pSecond.acceptedBytes == 4)
    s!"split: second acceptedBytes {pSecond.acceptedBytes}, expected 4"
  ensure (pFirst.acceptedBytes + pSecond.acceptedBytes == 12)
    s!"split: total acceptedBytes {pFirst.acceptedBytes + pSecond.acceptedBytes}, expected 12"
  ensure (observeEnd pSecond.state == combinedSnap)
    "split: snapshot differs from the single-chunk snapshot"

  -- 3. Tie on both limits: the hard pending-event breach wins at the limit.
  let tieLimits : StreamLimits :=
    { maxResponseBytes := some 12, maxPendingEventBytes := 12 }
  let pTie := observeChunkProgress tieLimits observeStart combinedChunk
  ensure (pTie.breach == some (.pendingEventBytes 13 12))
    s!"tie: breach {repr pTie.breach}, expected pendingEventBytes 13 12"
  ensure (pTie.acceptedBytes == 12)
    s!"tie: acceptedBytes {pTie.acceptedBytes}, expected 12"
  let tieSnap := observeEnd pTie.state
  ensure (tieSnap.observedBytes == 12)
    s!"tie: observedBytes {tieSnap.observedBytes}, expected 12"
  ensure (tieSnap.breach == some (.pendingEventBytes 13 12))
    s!"tie: snapshot breach {repr tieSnap.breach}, expected pendingEventBytes 13 12"
  ensure (classifyCleanEnd tieSnap == .limitBreach (.pendingEventBytes 13 12))
    s!"tie: classification {repr (classifyCleanEnd tieSnap)}, expected limitBreach pendingEventBytes 13 12"

  -- 4. Framing continues while optional dispatch stops after the observation budget stops.
  let okStream := "data: ok\n\n".toUTF8
  ensure (okStream.size == 10)
    s!"framing: okStream size {okStream.size}, expected 10"
  let framingLimits : StreamLimits :=
    { maxResponseBytes := some 8, maxPendingEventBytes := 1000 }
  let (state1, events1) :=
    Llm.DeepSeek.Sse.foldChunk framingLimits Llm.DeepSeek.Sse.empty [] okStream
      (fun acc (event : Llm.DeepSeek.Sse.SseEvent) => event.data :: acc)
  ensure events1.isEmpty
    s!"framing: optional events dispatched after observation stop: {repr events1}"
  let snap1 := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state1)
  ensure (snap1.breach == none)
    s!"framing: breach {repr snap1.breach}, expected none"
  ensure (snap1.observedBytes == 8)
    s!"framing: observedBytes {snap1.observedBytes}, expected 8"
  let huge := bytesOfList (List.replicate 10000 (0x61 : UInt8))
  let (state2, events2) :=
    Llm.DeepSeek.Sse.foldChunk framingLimits (Llm.DeepSeek.Sse.finish state1) [] huge
      (fun acc (event : Llm.DeepSeek.Sse.SseEvent) => event.data :: acc)
  ensure events2.isEmpty
    s!"framing: events dispatched while observation stopped: {repr events2}"
  let snap2 := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state2)
  ensure (snap2.breach == some (.pendingEventBytes 1001 1000))
    s!"framing: huge-pending breach {repr snap2.breach}, expected pendingEventBytes 1001 1000"
  ensure (snap2.observedBytes == 8)
    s!"framing: huge-pending observedBytes {snap2.observedBytes}, expected 8"

  -- 5. A valid stream that exceeds only the observation budget still verifies completion
  -- through framing and retains partial usage facts.
  let usageEvent :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}\n\n"
  let usageBytes := usageEvent.toUTF8
  ensure (usageBytes.size == 115)
    s!"usage fixture size {usageBytes.size}, expected 115"
  let doneEvent := "data: [DONE]\n\n"
  ensure (doneEvent.toUTF8.size == 14)
    s!"done fixture size {doneEvent.toUTF8.size}, expected 14"
  let cappedLimits : StreamLimits :=
    { maxResponseBytes := some 115, maxPendingEventBytes := 1000 }
  let usageDoneSnap := observeWith cappedLimits (usageEvent ++ doneEvent)
  ensure (usageDoneSnap.breach == none)
    s!"done-after-cap: breach {repr usageDoneSnap.breach}, expected none"
  ensure usageDoneSnap.done
    "done-after-cap: done is false"
  ensure (usageDoneSnap.observedBytes == 115)
    s!"done-after-cap: observedBytes {usageDoneSnap.observedBytes}, expected 115"
  ensure (classifyCleanEnd usageDoneSnap == .success)
    s!"done-after-cap: classification {repr (classifyCleanEnd usageDoneSnap)}, expected success"
  ensure (usageDoneSnap.usage.availability == .partial)
    s!"done-after-cap: usage availability {repr usageDoneSnap.usage.availability}, expected partial"
  ensure (usageDoneSnap.usage.input == .known 11)
    s!"done-after-cap: input {repr usageDoneSnap.usage.input}, expected known 11"
  ensure (usageDoneSnap.usage.output == .known 7)
    s!"done-after-cap: output {repr usageDoneSnap.usage.output}, expected known 7"
  ensure (usageDoneSnap.usage.totalReported == .known 18)
    s!"done-after-cap: totalReported {repr usageDoneSnap.usage.totalReported}, expected known 18"
  ensure (usageDoneSnap.eventCount == 1)
    s!"done-after-cap: eventCount {usageDoneSnap.eventCount}, expected 1"
  ensure (usageDoneSnap.jsonEventCount == 1)
    s!"done-after-cap: jsonEventCount {usageDoneSnap.jsonEventCount}, expected 1"
  ensure (usageDoneSnap.usageEventCount == 1)
    s!"done-after-cap: usageEventCount {usageDoneSnap.usageEventCount}, expected 1"
  ensure (usageDoneSnap.invalidEventCount == 0)
    s!"done-after-cap: invalidEventCount {usageDoneSnap.invalidEventCount}, expected 0"
  ensure (!usageDoneSnap.sawErrorEvent)
    "done-after-cap: sawErrorEvent is true"

  -- 6. Clean EOF without a provider completion marker after the observation budget is
  -- truncated, and bytes after the stop are not parsed.
  let trailingNoMarker := "data: not-json\n\n"
  let truncatedSnap := observeWith cappedLimits (usageEvent ++ trailingNoMarker)
  ensure (truncatedSnap.breach == none)
    s!"truncated-after-cap: breach {repr truncatedSnap.breach}, expected none"
  ensure (!truncatedSnap.done)
    "truncated-after-cap: done is true"
  ensure (truncatedSnap.observedBytes == 115)
    s!"truncated-after-cap: observedBytes {truncatedSnap.observedBytes}, expected 115"
  ensure (classifyCleanEnd truncatedSnap == .truncated)
    s!"truncated-after-cap: classification {repr (classifyCleanEnd truncatedSnap)}, expected truncated"
  ensure (truncatedSnap.usage.availability == .partial)
    s!"truncated-after-cap: usage availability {repr truncatedSnap.usage.availability}, expected partial"
  ensure (truncatedSnap.usage.input == .known 11 && truncatedSnap.usage.output == .known 7 &&
      truncatedSnap.usage.totalReported == .known 18)
    s!"truncated-after-cap: usage {repr truncatedSnap.usage} does not match 11/7/18"
  ensure (!truncatedSnap.sawErrorEvent)
    "truncated-after-cap: sawErrorEvent is true (bytes after observation stop were parsed)"
  ensure (truncatedSnap.invalidEventCount == 0)
    s!"truncated-after-cap: invalidEventCount {truncatedSnap.invalidEventCount} (bytes after observation stop were parsed)"

  -- 7. Earlier usage facts are retained across observation stop and a later hard
  -- pending-event breach.
  let trailingBadPendingText := "data: " ++ String.ofList (List.replicate 15 'x')
  let trailingBadPending := trailingBadPendingText.toUTF8
  ensure (trailingBadPending.size == 21)
    s!"pending-after-cap: trailing size {trailingBadPending.size}, expected 21"
  let pendingAfterCapLimits : StreamLimits :=
    { maxResponseBytes := some 115, maxPendingEventBytes := 20 }
  let usageState := observeChunk cappedLimits observeStart usageBytes
  ensure ((observeEnd usageState).breach == none)
    "pending-after-cap: earlier usage event did not fold cleanly"
  let pCombinedUsage :=
    observeChunkProgress pendingAfterCapLimits usageState trailingBadPending
  ensure (pCombinedUsage.breach == some (.pendingEventBytes 21 20))
    s!"pending-after-cap: breach {repr pCombinedUsage.breach}, expected pendingEventBytes 21 20"
  ensure (pCombinedUsage.acceptedBytes == 20)
    s!"pending-after-cap: acceptedBytes {pCombinedUsage.acceptedBytes}, expected 20"
  let combinedUsageSnap := observeEnd pCombinedUsage.state
  ensure (combinedUsageSnap.observedBytes == 115)
    s!"pending-after-cap: observedBytes {combinedUsageSnap.observedBytes}, expected 115"
  ensure (combinedUsageSnap.breach == some (.pendingEventBytes 21 20))
    s!"pending-after-cap: snapshot breach {repr combinedUsageSnap.breach}, expected pendingEventBytes 21 20"
  ensure (combinedUsageSnap.usage.availability == .partial)
    s!"pending-after-cap: availability {repr combinedUsageSnap.usage.availability}, expected partial"
  ensure (combinedUsageSnap.usage.input == .known 11)
    s!"pending-after-cap: input {repr combinedUsageSnap.usage.input}, expected known 11"
  ensure (combinedUsageSnap.usage.output == .known 7)
    s!"pending-after-cap: output {repr combinedUsageSnap.usage.output}, expected known 7"
  ensure (combinedUsageSnap.usage.totalReported == .known 18)
    s!"pending-after-cap: totalReported {repr combinedUsageSnap.usage.totalReported}, expected known 18"
  ensure (classifyCleanEnd combinedUsageSnap == .limitBreach (.pendingEventBytes 21 20))
    s!"pending-after-cap: classification {repr (classifyCleanEnd combinedUsageSnap)}, expected limitBreach pendingEventBytes 21 20"

  IO.println "C14a: PASS"
