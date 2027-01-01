import Llm

open Llm
open Llm.Limits
open Llm.DeepSeek
open Llm.DeepSeek.Sse

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def foldAll (limits : StreamLimits) (chunks : List ByteArray) :
    List String × SseState :=
  let rec go (cs : List ByteArray) (state : SseState) (acc : List String) :
      List String × SseState :=
    match cs with
    | [] => (acc.reverse, state)
    | chunk :: rest =>
        let (state', acc') := Llm.DeepSeek.Sse.foldChunk limits state acc chunk
          (fun acc event => event.data :: acc)
        go rest state' acc'
  go chunks Llm.DeepSeek.Sse.empty []

def finishedSnap (state : SseState) : SseSnapshot :=
  Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state)

def main : IO Unit := do
  let okStream := "data: ok\n\n".toUTF8
  ensure (okStream.size == 10) s!"okStream size: {okStream.size}"
  let huge := bytesOfList (List.replicate 10000 (0x61 : UInt8))
  let limitsResp (limit : Nat) : StreamLimits :=
    { maxResponseBytes := some limit, maxPendingEventBytes := 1000 }

  let (events10, state10) := foldAll (limitsResp 10) [okStream]
  let snap10 := finishedSnap state10
  ensure (events10 == ["ok"]) s!"limit 10 events: {repr events10}"
  ensure (snap10.breach == none) s!"limit 10 breach: {repr snap10.breach}"
  ensure (snap10.observedBytes == 10) s!"limit 10 observed: {snap10.observedBytes}"
  ensure (snap10.framedBytes == 10) s!"limit 10 framed: {snap10.framedBytes}"
  ensure (!snap10.observationTruncated) "limit 10 observation truncated"
  ensure (snap10.eventCount == 1) s!"limit 10 eventCount: {snap10.eventCount}"

  let (events9, state9) := foldAll (limitsResp 9) [okStream]
  let snap9 := finishedSnap state9
  ensure events9.isEmpty s!"limit 9 events: {repr events9}"
  ensure (snap9.breach == none) s!"limit 9 breach: {repr snap9.breach}"
  ensure (snap9.observedBytes == 9) s!"limit 9 observed: {snap9.observedBytes}"
  ensure (snap9.framedBytes == 10) s!"limit 9 framed: {snap9.framedBytes}"
  ensure snap9.observationTruncated "limit 9 observation not truncated"
  ensure (snap9.eventCount == 0) s!"limit 9 eventCount: {snap9.eventCount}"

  let (events8, state8) := foldAll (limitsResp 8) [okStream]
  let snap8 := finishedSnap state8
  ensure events8.isEmpty s!"limit 8 events: {repr events8}"
  ensure (snap8.breach == none) s!"limit 8 breach: {repr snap8.breach}"
  ensure (snap8.observedBytes == 8) s!"limit 8 observed: {snap8.observedBytes}"
  ensure (snap8.framedBytes == 10) s!"limit 8 framed: {snap8.framedBytes}"
  ensure snap8.observationTruncated "limit 8 observation not truncated"
  ensure (snap8.eventCount == 0) s!"limit 8 eventCount: {snap8.eventCount}"

  let (hugeEvents, hugeState) := foldAll (limitsResp 100) [huge]
  let hugeSnap := finishedSnap hugeState
  ensure hugeEvents.isEmpty s!"huge events: {repr hugeEvents}"
  ensure (hugeSnap.breach == some (.pendingEventBytes 1001 1000))
    s!"huge breach: {repr hugeSnap.breach}"
  ensure (hugeSnap.observedBytes == 100) s!"huge observed: {hugeSnap.observedBytes}"
  ensure (hugeSnap.framedBytes == 1000) s!"huge framed: {hugeSnap.framedBytes}"
  ensure hugeSnap.observationTruncated "huge observation not truncated"
  ensure (hugeSnap.eventCount == 0) s!"huge eventCount: {hugeSnap.eventCount}"

  let (_, stateBeforeSecond) := foldAll (limitsResp 5) [okStream]
  let snapBefore := Llm.DeepSeek.Sse.snapshot stateBeforeSecond
  let (_, stateAfterSecond) := foldAll (limitsResp 5) [okStream, huge]
  let snapAfter := Llm.DeepSeek.Sse.snapshot stateAfterSecond
  ensure (snapBefore.breach == none) s!"pre-chunk breach: {repr snapBefore.breach}"
  ensure (snapBefore.observedBytes == 5)
    s!"pre-chunk observed: {snapBefore.observedBytes}"
  ensure (snapBefore.framedBytes == 10) s!"pre-chunk framed: {snapBefore.framedBytes}"
  ensure snapBefore.observationTruncated "pre-chunk observation not truncated"
  ensure (snapAfter.breach == some (.pendingEventBytes 1001 1000))
    s!"hard breach after observation stop: {repr snapAfter.breach}"
  ensure (snapAfter.observedBytes == 5) s!"limit 5 observed: {snapAfter.observedBytes}"
  ensure (snapAfter.framedBytes == 1010) s!"limit 5 framed: {snapAfter.framedBytes}"
  ensure snapAfter.observationTruncated "post-chunk observation not truncated"
  let (stateAfterThird, _) :=
    Llm.DeepSeek.Sse.foldChunk (limitsResp 5) stateAfterSecond [] "data: after\n\n".toUTF8
      (fun acc event => event :: acc)
  ensure (Llm.DeepSeek.Sse.snapshot stateAfterThird == snapAfter)
    "post-breach snapshot changed across third chunk"
  let finishedAfterSecond := Llm.DeepSeek.Sse.finish stateAfterSecond
  let snapAfterThird := finishedSnap stateAfterThird
  ensure (snapAfterThird == Llm.DeepSeek.Sse.snapshot finishedAfterSecond)
    s!"limit 5 finished snapshot: {repr snapAfterThird.breach}"
  ensure (snapAfterThird.breach == some (.pendingEventBytes 1001 1000))
    s!"limit 5 breach: {repr snapAfterThird.breach}"

  IO.println "C6a: PASS"
