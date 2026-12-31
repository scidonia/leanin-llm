import Llm

open Llm
open Llm.Limits
open Llm.DeepSeek

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def main : IO Unit := do
  let doneEvent := "data: [DONE]\n\n".toUTF8
  ensure (doneEvent.size == 14) s!"doneEvent size: {doneEvent.size}"
  let doneLimits : StreamLimits :=
    { maxResponseBytes := some 100, maxPendingEventBytes := 1000 }
  let secondChunk := bytesOfList (List.replicate 1000 (0x62 : UInt8))

  let stateAfterFirst := Llm.DeepSeek.observeChunk doneLimits
    Llm.DeepSeek.observeStart doneEvent
  let stateAfterSecond := Llm.DeepSeek.observeChunk doneLimits stateAfterFirst secondChunk
  let twoSnap := Llm.DeepSeek.observeEnd stateAfterSecond
  ensure twoSnap.done s!"two-chunk done: {twoSnap.done}"
  ensure (twoSnap.observedBytes == 14)
    s!"two-chunk observedBytes: {twoSnap.observedBytes}"
  ensure (twoSnap.breach == none) s!"two-chunk breach: {repr twoSnap.breach}"
  ensure (twoSnap.eventCount == 1) s!"two-chunk eventCount: {twoSnap.eventCount}"
  ensure (twoSnap.jsonEventCount == 0)
    s!"two-chunk jsonEventCount: {twoSnap.jsonEventCount}"
  ensure (twoSnap.invalidEventCount == 0)
    s!"two-chunk invalidEventCount: {twoSnap.invalidEventCount}"
  ensure (!twoSnap.pendingEventAtEnd) "two-chunk pendingEventAtEnd"

  let mixedBytes := bytesOfList (doneEvent.toList ++
    "data: not json\n\n".toUTF8.toList ++ List.replicate 500 (0x7a : UInt8))
  let mixedSnap := Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk doneLimits Llm.DeepSeek.observeStart mixedBytes)
  ensure mixedSnap.done s!"mixed done: {mixedSnap.done}"
  ensure (mixedSnap.observedBytes == 14)
    s!"mixed observedBytes: {mixedSnap.observedBytes}"
  ensure (mixedSnap.breach == none) s!"mixed breach: {repr mixedSnap.breach}"
  ensure (mixedSnap.eventCount == 1) s!"mixed eventCount: {mixedSnap.eventCount}"
  ensure (mixedSnap.jsonEventCount == 0)
    s!"mixed jsonEventCount: {mixedSnap.jsonEventCount}"
  ensure (mixedSnap.invalidEventCount == 0)
    s!"mixed invalidEventCount: {mixedSnap.invalidEventCount}"

  let controlStream :=
    "data: {\"model\":\"m\"}\n\ndata: \"[DONE]\"\n\n"
  let controlSnap := Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk doneLimits Llm.DeepSeek.observeStart controlStream.toUTF8)
  ensure (!controlSnap.done) s!"control done: {controlSnap.done}"
  ensure (controlSnap.jsonEventCount == 1)
    s!"control jsonEventCount: {controlSnap.jsonEventCount}"
  ensure (controlSnap.invalidEventCount == 1)
    s!"control invalidEventCount: {controlSnap.invalidEventCount}"

  IO.println "C6f: PASS"
