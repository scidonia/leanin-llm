import Llm

open Llm.Limits
open Llm.Lifecycle
open Llm.Usage
open Llm.DeepSeek

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def synthetic (text : String) : ByteArray :=
  text.toUTF8

def nonLineBreakCount (bytes : ByteArray) : Nat :=
  bytes.toList.foldl
    (fun n (b : UInt8) =>
      if b == (13 : UInt8) || b == (10 : UInt8) then n else n + 1)
    0

def joinedBytes (chunks : List ByteArray) : List UInt8 :=
  chunks.foldl (fun acc c => acc ++ c.toList) []

def partitionAt (bytes : ByteArray) (cuts : List Nat) : List ByteArray :=
  let xs := bytes.toList
  let rec go (prev : Nat) : List Nat → List ByteArray
    | [] => [bytesOfList (xs.drop prev)]
    | c :: cs => bytesOfList ((xs.drop prev).take (c - prev)) :: go c cs
  go 0 cuts

def byteChunks (bytes : ByteArray) : List ByteArray :=
  bytes.toList.map (fun b => bytesOfList [b])

structure ProgressRun where
  state : ObserveState
  accepted : Nat
  breach : Option LimitBreach

def runProgress (limits : StreamLimits) (chunks : List ByteArray) : ProgressRun :=
  let rec go (state : ObserveState) (accepted : Nat)
      (breach : Option LimitBreach) : List ByteArray → ProgressRun
    | [] => { state := state, accepted := accepted, breach := breach }
    | chunk :: rest =>
        let p := observeChunkProgress limits state chunk
        let breach' := if p.breach.isSome then p.breach else breach
        go p.state (accepted + p.acceptedBytes) breach' rest
  go observeStart 0 none chunks

def observeChunks (limits : StreamLimits) (chunks : List ByteArray) : ObserveState :=
  chunks.foldl (fun state chunk => observeChunk limits state chunk) observeStart

def expectLimitBreach (name : String) (breach expected : Option LimitBreach) : IO Unit := do
  ensure (breach == expected)
    s!"{name}: breach {repr breach}, expected {repr expected}"

def main : IO Unit := do
  ensure (Count.known 0 != Count.missing)
    "control: known zero and missing must be distinct count values"

  let pendingLimit := 8
  let pendingLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := pendingLimit }
  let pendingBreach : Option LimitBreach :=
    some (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit)

  -- 1. No-breach progress reports the chunk length and matches observeChunk.
  let cleanPayload :=
    "{\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10," ++
    "\"completion_tokens\":5,\"total_tokens\":15}}"
  let cleanEventText := "data: " ++ cleanPayload ++ "\n\n"
  let doneEventText := "data: [DONE]\n\n"
  let cleanChunk := synthetic cleanEventText
  let doneChunk := synthetic doneEventText
  let defaultLimits := StreamLimits.default
  let p1 := observeChunkProgress defaultLimits observeStart cleanChunk
  ensure (p1.breach == none)
    s!"no-breach: first chunk breach {repr p1.breach}, expected none"
  ensure (p1.acceptedBytes == cleanChunk.size)
    s!"no-breach: first chunk acceptedBytes {p1.acceptedBytes}, expected {cleanChunk.size}"
  ensure (observeEnd p1.state == observeEnd (observeChunk defaultLimits observeStart cleanChunk))
    "no-breach: first chunk state differs from observeChunk result"
  let p2 := observeChunkProgress defaultLimits p1.state doneChunk
  ensure (p2.breach == none)
    s!"no-breach: done chunk breach {repr p2.breach}, expected none"
  ensure (p2.acceptedBytes == doneChunk.size)
    s!"no-breach: done chunk acceptedBytes {p2.acceptedBytes}, expected {doneChunk.size}"
  ensure (observeEnd p2.state ==
      observeEnd (observeChunk defaultLimits (observeChunk defaultLimits observeStart cleanChunk)
        doneChunk))
    "no-breach: second chunk state differs from observeChunk result"
  let cleanSnap := observeEnd p2.state
  ensure (cleanSnap.breach == none)
    s!"no-breach: final snapshot breach {repr cleanSnap.breach}, expected none"
  ensure (cleanSnap.done == true)
    "no-breach: final snapshot done is false"
  ensure (cleanSnap.usage.availability == .complete)
    s!"no-breach: availability {repr cleanSnap.usage.availability}, expected .complete"
  ensure (cleanSnap.usage.input == .known 10 && cleanSnap.usage.output == .known 5 &&
      cleanSnap.usage.totalReported == .known 15)
    s!"no-breach: usage {repr cleanSnap.usage} does not match the clean event"
  ensure (classifyCleanEnd cleanSnap == .success)
    s!"no-breach: classification {repr (classifyCleanEnd cleanSnap)}, expected .success"
  ensure (cleanSnap == observeEnd (observeChunks defaultLimits [cleanChunk, doneChunk]))
    "no-breach: progress fold differs from observeChunk fold"
  let partialChunk := synthetic "data: {\"model\":\"deepseek-chat\"}"
  let pPartial := observeChunkProgress defaultLimits observeStart partialChunk
  ensure (pPartial.breach == none)
    s!"no-breach-partial: breach {repr pPartial.breach}, expected none"
  ensure (pPartial.acceptedBytes == partialChunk.size)
    s!"no-breach-partial: acceptedBytes {pPartial.acceptedBytes}, expected {partialChunk.size}"
  ensure (observeEnd pPartial.state ==
      observeEnd (observeChunk defaultLimits observeStart partialChunk))
    "no-breach-partial: state differs from observeChunk result"
  ensure (classifyCleanEnd (observeEnd pPartial.state) == .truncated)
    s!"no-breach-partial: classification {repr (classifyCleanEnd (observeEnd pPartial.state))}"

  -- 2. Exactly the pending-event limit is admitted.
  let exactEventText := "data: {}\n\n"
  let exactEvent := synthetic exactEventText
  ensure (nonLineBreakCount exactEvent == pendingLimit)
    s!"exact-limit: fixture non-line-break count {nonLineBreakCount exactEvent}, expected {pendingLimit}"
  let pExact := observeChunkProgress pendingLimits observeStart exactEvent
  ensure (pExact.breach == none)
    s!"exact-limit: breach {repr pExact.breach}, expected none"
  ensure (pExact.acceptedBytes == exactEvent.size)
    s!"exact-limit: acceptedBytes {pExact.acceptedBytes}, expected {exactEvent.size}"
  ensure (observeEnd pExact.state ==
      observeEnd (observeChunk pendingLimits observeStart exactEvent))
    "exact-limit: state differs from observeChunk result"
  let exactSnap := observeEnd pExact.state
  ensure (exactSnap.breach == none)
    s!"exact-limit: snapshot breach {repr exactSnap.breach}, expected none"
  ensure (exactSnap.done == false)
    "exact-limit: snapshot done is true"
  ensure (classifyCleanEnd exactSnap == .truncated)
    s!"exact-limit: classification {repr (classifyCleanEnd exactSnap)}, expected .truncated"
  ensure (classifyCleanEnd exactSnap != .limitBreach (LimitBreach.pendingEventBytes 9 8))
    "exact-limit: classification is limitBreach"

  -- 3. One more non-line-break byte breaches at limit+1 and excludes the offending byte.
  let overEventText := "data: {}x\n\n"
  let overEvent := synthetic overEventText
  ensure (nonLineBreakCount overEvent == pendingLimit + 1)
    s!"over-limit: fixture non-line-break count {nonLineBreakCount overEvent}, expected {pendingLimit + 1}"
  let overPrefix := bytesOfList (overEvent.toList.take pendingLimit)
  ensure (overPrefix.size == pendingLimit)
    s!"over-limit: prefix size {overPrefix.size}, expected {pendingLimit}"
  let pOver := observeChunkProgress pendingLimits observeStart overEvent
  ensure (pOver.acceptedBytes == overPrefix.size)
    s!"over-limit: acceptedBytes {pOver.acceptedBytes}, expected {overPrefix.size}"
  expectLimitBreach "over-limit" pOver.breach pendingBreach
  let overSnap := observeEnd pOver.state
  expectLimitBreach "over-limit" overSnap.breach pendingBreach
  ensure (overSnap.observedBytes == overPrefix.size)
    s!"over-limit: observedBytes {overSnap.observedBytes}, expected {overPrefix.size}"
  ensure (overSnap.observedBytes == pOver.acceptedBytes)
    s!"over-limit: observedBytes {overSnap.observedBytes} differs from acceptedBytes {pOver.acceptedBytes}"
  ensure (overSnap.observedBytes < overEvent.size)
    "over-limit: observedBytes did not exclude the offending byte"
  ensure (overSnap.usage == UsageReport.empty)
    s!"over-limit: usage {repr overSnap.usage}, expected empty"
  ensure (overSnap.usage.availability == .unknown)
    s!"over-limit: availability {repr overSnap.usage.availability}, expected .unknown"
  let overClass := classifyCleanEnd overSnap
  ensure (overClass == .limitBreach (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    s!"over-limit: classification {repr overClass}, expected limitBreach at limit+1"

  -- 4. Breach inside one chunk with a leading prefix, trailing bytes, earlier facts and splits.
  let boundPrefixText := "data: \nab\n"
  let boundPrefix := synthetic boundPrefixText
  ensure (nonLineBreakCount boundPrefix == pendingLimit)
    s!"prefix-crossing: prefix non-line-break count {nonLineBreakCount boundPrefix}, expected {pendingLimit}"
  let offendingText := "x"
  let trailingText := "TRAIL\n\ndata: [DONE]\n\n"
  let trailingBytes := synthetic trailingText
  ensure (trailingBytes.size > 0)
    "prefix-crossing: trailing bytes control is empty"
  let fullCrossingText := boundPrefixText ++ offendingText ++ trailingText
  let fullCrossing := synthetic fullCrossingText
  ensure (fullCrossing.toList == boundPrefix.toList ++ (synthetic offendingText).toList ++
      trailingBytes.toList)
    "prefix-crossing: full stream is not prefix followed by offending and trailing bytes"
  ensure (fullCrossing.size > boundPrefix.size)
    "prefix-crossing: full stream is not longer than the prefix"
  let pWhole := observeChunkProgress pendingLimits observeStart fullCrossing
  ensure (pWhole.acceptedBytes == boundPrefix.size)
    s!"prefix-crossing: acceptedBytes {pWhole.acceptedBytes}, expected {boundPrefix.size}"
  expectLimitBreach "prefix-crossing" pWhole.breach pendingBreach
  let singleSnap := observeEnd pWhole.state
  expectLimitBreach "prefix-crossing" singleSnap.breach pendingBreach
  ensure (singleSnap.observedBytes == boundPrefix.size)
    s!"prefix-crossing: observedBytes {singleSnap.observedBytes}, expected {boundPrefix.size}"
  ensure (singleSnap.observedBytes == pWhole.acceptedBytes)
    s!"prefix-crossing: observedBytes {singleSnap.observedBytes} differs from acceptedBytes {pWhole.acceptedBytes}"
  ensure (singleSnap.done == false)
    "prefix-crossing: snapshot done is true despite breach before [DONE]"
  ensure (singleSnap.trailingUsage == false)
    "prefix-crossing: trailingUsage is true"

  let earlierPayload :=
    "{\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}"
  let earlierText := "data: " ++ earlierPayload ++ "\n\n"
  let earlierChunk := synthetic earlierText
  let earlierState := observeChunk defaultLimits observeStart earlierChunk
  let earlierSnap := observeEnd earlierState
  ensure (earlierSnap.observedModel == some "deepseek-chat")
    s!"earlier-facts: model {repr earlierSnap.observedModel}"
  ensure (earlierSnap.finishReason == some "stop")
    s!"earlier-facts: finishReason {repr earlierSnap.finishReason}"
  ensure (earlierSnap.eventCount == 1 && earlierSnap.jsonEventCount == 1)
    s!"earlier-facts: event counts {earlierSnap.eventCount}/{earlierSnap.jsonEventCount}"
  let pCross := observeChunkProgress pendingLimits earlierState fullCrossing
  ensure (pCross.acceptedBytes == boundPrefix.size)
    s!"earlier-facts: acceptedBytes {pCross.acceptedBytes}, expected {boundPrefix.size}"
  expectLimitBreach "earlier-facts" pCross.breach pendingBreach
  let crossSnap := observeEnd pCross.state
  expectLimitBreach "earlier-facts" crossSnap.breach pendingBreach
  ensure (crossSnap.observedBytes == earlierChunk.size + boundPrefix.size)
    s!"earlier-facts: observedBytes {crossSnap.observedBytes}, expected {earlierChunk.size + boundPrefix.size}"
  ensure (crossSnap.observedModel == earlierSnap.observedModel)
    s!"earlier-facts: retained model {repr crossSnap.observedModel}"
  ensure (crossSnap.finishReason == earlierSnap.finishReason)
    s!"earlier-facts: retained finishReason {repr crossSnap.finishReason}"
  ensure (crossSnap.eventCount == earlierSnap.eventCount &&
      crossSnap.jsonEventCount == earlierSnap.jsonEventCount)
    s!"earlier-facts: retained event counts {crossSnap.eventCount}/{crossSnap.jsonEventCount}"

  let partitions : List (String × List ByteArray) := [
    ("whole", [fullCrossing]),
    ("split-across", partitionAt fullCrossing [6]),
    ("split-at-nonline-limit", partitionAt fullCrossing [9]),
    ("split-before-offending", partitionAt fullCrossing [boundPrefix.size]),
    ("split-after-offending", partitionAt fullCrossing [boundPrefix.size + 1]),
    ("byte-by-byte", byteChunks fullCrossing)
  ]
  for (name, chunks) in partitions do
    ensure (joinedBytes chunks == fullCrossing.toList)
      s!"split-{name}: partition bytes differ from the full stream"
    let run := runProgress pendingLimits chunks
    ensure (run.accepted == boundPrefix.size)
      s!"split-{name}: total acceptedBytes {run.accepted}, expected {boundPrefix.size}"
    expectLimitBreach s!"split-{name}" run.breach pendingBreach
    ensure (observeEnd run.state == singleSnap)
      s!"split-{name}: snapshot differs from the single-chunk snapshot"

  -- 5. Breach across chunks: exact-limit chunk admitted, next offending byte accepted zero.
  let exactHangText := "data: {}"
  let exactHang := synthetic exactHangText
  ensure (nonLineBreakCount exactHang == pendingLimit)
    s!"cross-chunk: first chunk non-line-break count {nonLineBreakCount exactHang}, expected {pendingLimit}"
  let pFirst := observeChunkProgress pendingLimits observeStart exactHang
  ensure (pFirst.breach == none)
    s!"cross-chunk: first chunk breach {repr pFirst.breach}, expected none"
  ensure (pFirst.acceptedBytes == exactHang.size)
    s!"cross-chunk: first chunk acceptedBytes {pFirst.acceptedBytes}, expected {exactHang.size}"
  let offendingChunk := synthetic "x\n\n"
  ensure ((offendingChunk.toList.take 1) == (synthetic offendingText).toList)
    "cross-chunk: second chunk does not start with the offending byte"
  let pSecond := observeChunkProgress pendingLimits pFirst.state offendingChunk
  ensure (pSecond.acceptedBytes == 0)
    s!"cross-chunk: offending-first acceptedBytes {pSecond.acceptedBytes}, expected 0"
  expectLimitBreach "cross-chunk" pSecond.breach pendingBreach
  let crossChunkSnap := observeEnd pSecond.state
  expectLimitBreach "cross-chunk" crossChunkSnap.breach pendingBreach
  ensure (crossChunkSnap.observedBytes == exactHang.size)
    s!"cross-chunk: observedBytes {crossChunkSnap.observedBytes}, expected {exactHang.size}"
  ensure (crossChunkSnap.observedBytes == pFirst.acceptedBytes + pSecond.acceptedBytes)
    "cross-chunk: observedBytes differs from the accepted-byte sum"
  ensure (classifyCleanEnd crossChunkSnap == .limitBreach
      (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    s!"cross-chunk: classification {repr (classifyCleanEnd crossChunkSnap)}"
  let pThird := observeChunkProgress pendingLimits pSecond.state (synthetic doneEventText)
  ensure (pThird.acceptedBytes == 0)
    s!"cross-chunk: post-breach acceptedBytes {pThird.acceptedBytes}, expected 0"
  expectLimitBreach "cross-chunk" pThird.breach pendingBreach
  ensure (observeEnd pThird.state == crossChunkSnap)
    "cross-chunk: post-breach snapshot changed"
  ensure ((observeEnd pThird.state).done == false)
    "cross-chunk: post-breach [DONE] was consumed"

  -- 6. Earlier usage facts are retained across a crossing chunk, with breach precedence.
  let positiveUsageEvent :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10," ++
    "\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":3," ++
    "\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n"
  let positiveState :=
    observeChunk defaultLimits observeStart (synthetic positiveUsageEvent)
  let positiveBefore := observeEnd positiveState
  ensure (positiveBefore.usage.availability == .partial)
    s!"usage-positive: availability before {repr positiveBefore.usage.availability}, expected .partial"
  let expectedPositiveUsage : UsageReport := {
    availability := .partial
    input := .known 10
    output := .known 5
    totalReported := .known 15
    cacheRead := .known 3
    cacheWrite := .missing
    reasoning := .known 2
    nativeExtras := []
  }
  ensure (positiveBefore.usage == expectedPositiveUsage)
    s!"usage-positive: usage before {repr positiveBefore.usage}, expected {repr expectedPositiveUsage}"
  let pUsageCross :=
    observeChunkProgress pendingLimits positiveState (synthetic overEventText)
  ensure (pUsageCross.acceptedBytes == pendingLimit)
    s!"usage-positive: acceptedBytes {pUsageCross.acceptedBytes}, expected {pendingLimit}"
  expectLimitBreach "usage-positive" pUsageCross.breach pendingBreach
  let positiveSnap := observeEnd pUsageCross.state
  expectLimitBreach "usage-positive" positiveSnap.breach pendingBreach
  ensure (positiveSnap.usage == positiveBefore.usage)
    s!"usage-positive: usage {repr positiveSnap.usage} differs from retained {repr positiveBefore.usage}"
  ensure (positiveSnap.usage.availability == .partial)
    s!"usage-positive: availability {repr positiveSnap.usage.availability}, expected .partial"
  ensure (positiveSnap.usageEventCount == 1)
    s!"usage-positive: usageEventCount {positiveSnap.usageEventCount}, expected 1"
  ensure (classifyCleanEnd positiveSnap == .limitBreach
      (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    s!"usage-positive: classification {repr (classifyCleanEnd positiveSnap)}"

  let zeroUsageEvent :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":0," ++
    "\"completion_tokens\":0,\"total_tokens\":0,\"prompt_cache_hit_tokens\":0," ++
    "\"completion_tokens_details\":{\"reasoning_tokens\":0}}}\n\n"
  let zeroState := observeChunk defaultLimits observeStart (synthetic zeroUsageEvent)
  let zeroBefore := observeEnd zeroState
  let expectedZeroUsage : UsageReport := {
    availability := .partial
    input := .known 0
    output := .known 0
    totalReported := .known 0
    cacheRead := .known 0
    cacheWrite := .missing
    reasoning := .known 0
    nativeExtras := []
  }
  ensure (zeroBefore.usage == expectedZeroUsage)
    s!"usage-zero: usage before {repr zeroBefore.usage}, expected {repr expectedZeroUsage}"
  ensure (Count.known 0 != Count.missing)
    "usage-zero: known zero and missing are not distinct"
  let pZeroCross :=
    observeChunkProgress pendingLimits zeroState (synthetic overEventText)
  expectLimitBreach "usage-zero" pZeroCross.breach pendingBreach
  let zeroSnap := observeEnd pZeroCross.state
  expectLimitBreach "usage-zero" zeroSnap.breach pendingBreach
  ensure (zeroSnap.usage == zeroBefore.usage)
    s!"usage-zero: usage {repr zeroSnap.usage} differs from retained {repr zeroBefore.usage}"
  ensure (zeroSnap.usage.availability == .partial)
    s!"usage-zero: availability {repr zeroSnap.usage.availability}, expected .partial"
  ensure (zeroSnap.usage.cacheRead == .known 0 && zeroSnap.usage.cacheWrite == .missing)
    s!"usage-zero: cache counts {repr zeroSnap.usage.cacheRead}/{repr zeroSnap.usage.cacheWrite}"
  ensure (classifyCleanEnd zeroSnap == .limitBreach
      (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    s!"usage-zero: classification {repr (classifyCleanEnd zeroSnap)}"

  -- 7. Observation-only response bound truncates observation while framing continues.
  let validEventText := "data: {}\n\n"
  let validEvent := synthetic validEventText
  let responseLimit := validEvent.size
  ensure (responseLimit == 10)
    s!"response-cap: derived response limit {responseLimit}, expected 10"
  let responseLimits : StreamLimits :=
    { StreamLimits.default with
        maxResponseBytes := some responseLimit
        maxPendingEventBytes := 1024 }
  let responseChunkText := validEventText ++ "after-bound-ignored\n\n"
  let responseChunk := synthetic responseChunkText
  let pResponse := observeChunkProgress responseLimits observeStart responseChunk
  ensure (pResponse.breach == none)
    s!"response-cap: breach {repr pResponse.breach}, expected none"
  ensure (pResponse.acceptedBytes == responseChunk.size)
    s!"response-cap: acceptedBytes {pResponse.acceptedBytes}, expected {responseChunk.size}"
  let responseSnap := observeEnd pResponse.state
  ensure (responseSnap.breach == none)
    s!"response-cap: snapshot breach {repr responseSnap.breach}, expected none"
  ensure responseSnap.observationTruncated
    "response-cap: observationTruncated is false"
  ensure (responseSnap.observedBytes == responseLimit)
    s!"response-cap: observedBytes {responseSnap.observedBytes}, expected {responseLimit}"
  ensure (responseSnap.eventCount == 1 && responseSnap.jsonEventCount == 1)
    s!"response-cap: event counts {responseSnap.eventCount}/{responseSnap.jsonEventCount}, expected 1/1"
  ensure (responseSnap.done == false)
    "response-cap: snapshot done is true"
  ensure (classifyCleanEnd responseSnap == .truncated)
    s!"response-cap: classification {repr (classifyCleanEnd responseSnap)}, expected truncated"
  let pResponseDone :=
    observeChunkProgress responseLimits pResponse.state (synthetic doneEventText)
  ensure (pResponseDone.breach == none)
    s!"response-cap: done-after-cap breach {repr pResponseDone.breach}, expected none"
  ensure (pResponseDone.acceptedBytes == doneEventText.toUTF8.size)
    s!"response-cap: done-after-cap acceptedBytes {pResponseDone.acceptedBytes}, expected {doneEventText.toUTF8.size}"
  let responseDoneSnap := observeEnd pResponseDone.state
  ensure (responseDoneSnap.done == true && responseDoneSnap.breach == none)
    s!"response-cap: done-after-cap snapshot {responseDoneSnap.done}/{repr responseDoneSnap.breach}"
  ensure responseDoneSnap.observationTruncated
    "response-cap: done-after-cap observationTruncated is false"
  ensure (responseDoneSnap.eventCount == 1)
    s!"response-cap: done-after-cap eventCount {responseDoneSnap.eventCount}, expected 1"
  ensure (responseDoneSnap.observedBytes == responseLimit)
    s!"response-cap: done-after-cap observedBytes {responseDoneSnap.observedBytes}, expected {responseLimit}"
  ensure (classifyCleanEnd responseDoneSnap == .success)
    s!"response-cap: done-after-cap classification {repr (classifyCleanEnd responseDoneSnap)}, expected success"
  let (sseAfter, sseEvents) :=
    Llm.DeepSeek.Sse.foldChunk responseLimits Llm.DeepSeek.Sse.empty []
      responseChunk (fun acc (event : Llm.DeepSeek.Sse.SseEvent) => event.data :: acc)
  let sseSnap := Llm.DeepSeek.Sse.snapshot sseAfter
  ensure (sseEvents == ["{}"])
    s!"response-cap: scanner events {repr sseEvents}, expected one event"
  ensure (sseSnap.eventCount == 1)
    s!"response-cap: scanner eventCount {sseSnap.eventCount}, expected 1"
  ensure (sseSnap.observedBytes == responseLimit)
    s!"response-cap: scanner observedBytes {sseSnap.observedBytes}, expected {responseLimit}"
  ensure (sseSnap.framedBytes == responseChunk.size)
    s!"response-cap: scanner framedBytes {sseSnap.framedBytes}, expected {responseChunk.size}"
  ensure (sseSnap.breach == none)
    s!"response-cap: scanner breach {repr sseSnap.breach}, expected none"
  ensure sseSnap.observationTruncated
    "response-cap: scanner observationTruncated is false"
  let combinedText := "data: 1234567"
  let combinedChunk := synthetic combinedText
  ensure (combinedChunk.size == 13)
    s!"observation-then-pending: fixture size {combinedChunk.size}, expected 13"
  let combinedLimits : StreamLimits :=
    { StreamLimits.default with maxResponseBytes := some 8, maxPendingEventBytes := 12 }
  let pCombined := observeChunkProgress combinedLimits observeStart combinedChunk
  expectLimitBreach "observation-then-pending" pCombined.breach
    (some (LimitBreach.pendingEventBytes 13 12))
  ensure (pCombined.acceptedBytes == 12)
    s!"observation-then-pending: acceptedBytes {pCombined.acceptedBytes}, expected 12"
  let combinedSnap := observeEnd pCombined.state
  ensure (combinedSnap.observedBytes == 8)
    s!"observation-then-pending: observedBytes {combinedSnap.observedBytes}, expected 8"
  ensure combinedSnap.observationTruncated
    "observation-then-pending: observationTruncated is false"
  ensure (combinedSnap.breach == some (.pendingEventBytes 13 12))
    s!"observation-then-pending: breach {repr combinedSnap.breach}"
  ensure (classifyCleanEnd combinedSnap == .limitBreach (.pendingEventBytes 13 12))
    s!"observation-then-pending: classification {repr (classifyCleanEnd combinedSnap)}"
  let (sseCombined, _) :=
    Llm.DeepSeek.Sse.foldChunk combinedLimits Llm.DeepSeek.Sse.empty ()
      combinedChunk (fun acc (_ : Llm.DeepSeek.Sse.SseEvent) => acc)
  let combinedSseSnap := Llm.DeepSeek.Sse.snapshot sseCombined
  ensure (combinedSseSnap.observedBytes == 8)
    s!"observation-then-pending: scanner observedBytes {combinedSseSnap.observedBytes}, expected 8"
  ensure (combinedSseSnap.framedBytes == 12)
    s!"observation-then-pending: scanner framedBytes {combinedSseSnap.framedBytes}, expected 12"
  ensure (combinedSseSnap.breach == some (.pendingEventBytes 13 12))
    s!"observation-then-pending: scanner breach {repr combinedSseSnap.breach}"
  ensure combinedSseSnap.observationTruncated
    "observation-then-pending: scanner observationTruncated is false"

  -- 8. Streaming and finite classification remain separate.
  let sseDoneBytes := synthetic doneEventText
  let streamDoneSnap :=
    observeEnd (observeChunk defaultLimits observeStart sseDoneBytes)
  ensure (streamDoneSnap.done == true && streamDoneSnap.breach == none)
    s!"separation: streaming done snapshot {streamDoneSnap.done}/{repr streamDoneSnap.breach}"
  ensure (classifyCleanEnd streamDoneSnap == .success)
    s!"separation: streaming classification {repr (classifyCleanEnd streamDoneSnap)}, expected .success"
  let finiteOnSse := classifyFinite 200 sseDoneBytes
  ensure (finiteOnSse.outcome == .malformedStream)
    s!"separation: finite classification of SSE bytes {repr finiteOnSse.outcome}, expected .malformedStream"

  let finiteBodyText := "{\"choices\":[{\"message\":{}}]}"
  let finiteBody := synthetic finiteBodyText
  let finiteOnBody := classifyFinite 200 finiteBody
  ensure (finiteOnBody.outcome == .success)
    s!"separation: finite classification of JSON body {repr finiteOnBody.outcome}, expected .success"
  let streamOnFiniteBody :=
    observeEnd (observeChunk defaultLimits observeStart finiteBody)
  ensure (streamOnFiniteBody.done == false && streamOnFiniteBody.breach == none)
    s!"separation: streaming snapshot of finite body {streamOnFiniteBody.done}/{repr streamOnFiniteBody.breach}"
  ensure (classifyCleanEnd streamOnFiniteBody == .truncated)
    s!"separation: streaming classification of finite body {repr (classifyCleanEnd streamOnFiniteBody)}, expected .truncated"

  let errorEventText :=
    "data: {\"model\":\"deepseek-chat\",\"error\":{\"type\":\"server_error\"," ++
    "\"code\":\"synthetic_stream_error\"}}\n\n"
  let invalidEventText := "data: {not-json}\n\n"
  let preState :=
    observeChunk defaultLimits
      (observeChunk defaultLimits observeStart (synthetic errorEventText))
      (synthetic invalidEventText)
  let preSnap := observeEnd preState
  ensure (preSnap.breach == none)
    s!"separation: pre-breach breach {repr preSnap.breach}, expected none"
  ensure (preSnap.sawErrorEvent == true)
    "separation: pre-breach sawErrorEvent is false"
  ensure (preSnap.invalidEventCount == 1)
    s!"separation: pre-breach invalidEventCount {preSnap.invalidEventCount}, expected 1"
  ensure (classifyCleanEnd preSnap == .providerError none (some "synthetic_stream_error"))
    s!"separation: pre-breach classification {repr (classifyCleanEnd preSnap)}, expected providerError"
  let pSepBreach :=
    observeChunkProgress pendingLimits preState (synthetic overEventText)
  ensure (pSepBreach.acceptedBytes == pendingLimit)
    s!"separation: breach acceptedBytes {pSepBreach.acceptedBytes}, expected {pendingLimit}"
  expectLimitBreach "separation" pSepBreach.breach pendingBreach
  let sepBreachSnap := observeEnd pSepBreach.state
  expectLimitBreach "separation" sepBreachSnap.breach pendingBreach
  ensure (sepBreachSnap.sawErrorEvent == true && sepBreachSnap.invalidEventCount == 1)
    "separation: breach snapshot lost earlier error/invalid facts"
  ensure (classifyCleanEnd sepBreachSnap == .limitBreach
      (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    s!"separation: breach classification {repr (classifyCleanEnd sepBreachSnap)}, expected limitBreach"

  IO.println "C11a: PASS"
