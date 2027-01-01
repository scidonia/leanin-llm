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
  let limitsPending (limit : Nat) : StreamLimits :=
    { maxResponseBytes := none, maxPendingEventBytes := limit }

  let pendingStream := "data: abc\n\n".toUTF8
  let (events9, state9) := foldAll (limitsPending 9) [pendingStream]
  let snap9 := finishedSnap state9
  ensure (events9 == ["abc"]) s!"pending limit 9 events: {repr events9}"
  ensure (snap9.breach == none) s!"pending limit 9 breach: {repr snap9.breach}"
  ensure (snap9.observedBytes == pendingStream.size)
    s!"pending limit 9 observed: {snap9.observedBytes}, expected {pendingStream.size}"

  let (events8, state8) := foldAll (limitsPending 8) [pendingStream]
  let snap8 := finishedSnap state8
  ensure events8.isEmpty s!"pending limit 8 events: {repr events8}"
  ensure (snap8.breach == some (.pendingEventBytes 9 8))
    s!"pending limit 8 breach: {repr snap8.breach}"
  ensure (snap8.observedBytes == 8) s!"pending limit 8 observed: {snap8.observedBytes}"

  let (events7, state7) := foldAll (limitsPending 7) [pendingStream]
  let snap7 := finishedSnap state7
  ensure events7.isEmpty s!"pending limit 7 events: {repr events7}"
  ensure (snap7.breach == some (.pendingEventBytes 8 7))
    s!"pending limit 7 breach: {repr snap7.breach}"
  ensure (snap7.observedBytes == 7) s!"pending limit 7 observed: {snap7.observedBytes}"

  let longLine := ("data: " ++ String.ofList (List.replicate 50 'a')).toUTF8
  let (longEvents, longState) := foldAll (limitsPending 56) [longLine]
  let longSnap := finishedSnap longState
  ensure longEvents.isEmpty s!"long line limit 56 events: {repr longEvents}"
  ensure (longSnap.breach == none) s!"long line limit 56 breach: {repr longSnap.breach}"
  ensure (longSnap.observedBytes == 56) s!"long line limit 56 observed: {longSnap.observedBytes}"
  ensure longSnap.pendingEventAtEnd "long line limit 56 pending at end"

  let (longBreachEvents, longBreachState) := foldAll (limitsPending 55) [longLine]
  let longBreachSnap := finishedSnap longBreachState
  ensure longBreachEvents.isEmpty s!"long line limit 55 events: {repr longBreachEvents}"
  ensure (longBreachSnap.breach == some (.pendingEventBytes 56 55))
    s!"long line limit 55 breach: {repr longBreachSnap.breach}"
  ensure (longBreachSnap.observedBytes == 55)
    s!"long line limit 55 observed: {longBreachSnap.observedBytes}"

  let manyEvents := bytesOfList (List.flatten (List.replicate 200 "data: x\n\n".toUTF8.toList))
  let (manyDispatched, manyState) := foldAll (limitsPending 7) [manyEvents]
  let manySnap := finishedSnap manyState
  ensure (manyDispatched.length == 200)
    s!"many tiny events count: {manyDispatched.length}"
  ensure (manyDispatched.all (fun data => data == "x"))
    "many tiny events payload mismatch"
  ensure (manySnap.breach == none) s!"many tiny events breach: {repr manySnap.breach}"
  ensure (manySnap.observedBytes == manyEvents.size)
    s!"many tiny events observed: {manySnap.observedBytes}, expected {manyEvents.size}"

  let unseparated := bytesOfList (List.flatten (List.replicate 20 "data: x\n".toUTF8.toList))
  let (_, unseparatedState) := foldAll (limitsPending 100) [unseparated]
  let unseparatedSnap := finishedSnap unseparatedState
  ensure (unseparatedSnap.breach == some (.pendingEventBytes 101 100))
    s!"unseparated breach: {repr unseparatedSnap.breach}"

  let huge := bytesOfList (List.replicate 10000 (0x61 : UInt8))
  let (hugeEvents, hugeState) := foldAll (limitsPending 25) [huge]
  let hugeSnap := finishedSnap hugeState
  ensure hugeEvents.isEmpty s!"pending huge events: {repr hugeEvents}"
  ensure (hugeSnap.breach == some (.pendingEventBytes 26 25))
    s!"pending huge breach: {repr hugeSnap.breach}"
  ensure (hugeSnap.observedBytes == 25) s!"pending huge observed: {hugeSnap.observedBytes}"

  IO.println "C6b: PASS"
