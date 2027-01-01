import Llm

open Llm
open Llm.Limits
open Llm.Usage
open Llm.DeepSeek
open Llm.DeepSeek.Sse

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def fixedChunks (size : Nat) (stream : ByteArray) : List ByteArray :=
  let xs := stream.toList
  if size == 0 || xs.isEmpty then
    [stream]
  else
    let count := (xs.length + size - 1) / size
    (List.range count).map (fun k => bytesOfList ((xs.drop (k * size)).take size))

def twoSplits (stream : ByteArray) : List (List ByteArray) :=
  let xs := stream.toList
  (List.range (xs.length + 1)).map (fun i =>
    [bytesOfList (xs.take i), bytesOfList (xs.drop i)])

def byteChunks (stream : ByteArray) : List ByteArray :=
  stream.toList.map (fun b => bytesOfList [b])

def partitionsOf (stream : ByteArray) : List (List ByteArray) :=
  twoSplits stream ++
    [byteChunks stream,
     fixedChunks 2 stream,
     fixedChunks 3 stream,
     fixedChunks 5 stream,
     fixedChunks 7 stream]

def sseFold (limits : StreamLimits) (chunks : List ByteArray) :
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

def sseFinishedSnapshot (limits : StreamLimits) (chunks : List ByteArray) : SseSnapshot :=
  let (_, state) := sseFold limits chunks
  Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state)

def checkSseFixture (name : String) (stream : ByteArray) (expected : List String) : IO Unit := do
  let limits := StreamLimits.default
  let (baseEvents, baseState) := sseFold limits [stream]
  let baseSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish baseState)
  ensure (baseEvents == expected)
    s!"{name}: single-chunk events {repr baseEvents}, expected {repr expected}"
  ensure (baseSnap.breach == none)
    s!"{name}: single-chunk breach {repr baseSnap.breach}"
  ensure (!baseSnap.pendingEventAtEnd)
    s!"{name}: single-chunk pending at end"
  for chunks in partitionsOf stream do
    let (events, state) := sseFold limits chunks
    ensure (events == baseEvents)
      s!"{name}: partition events {repr events}, single-chunk {repr baseEvents}"
    let snap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state)
    ensure (snap == baseSnap)
      s!"{name}: partition snapshot {repr snap}, single-chunk {repr baseSnap}"
  for chunks in partitionsOf stream do
    let snap := sseFinishedSnapshot limits chunks
    ensure (snap.breach == none) s!"{name}: partition breach {repr snap.breach}"
    ensure (!snap.pendingEventAtEnd) s!"{name}: partition pending at end"

def observeRun (limits : StreamLimits) (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (cs : List ByteArray) (state : ObserveState) : ObserveSnapshot :=
    match cs with
    | [] => Llm.DeepSeek.observeEnd state
    | chunk :: rest =>
        go rest (Llm.DeepSeek.observeChunk limits state chunk)
  go chunks Llm.DeepSeek.observeStart

def cleanObserverStream : String :=
  "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"}}]}\n\n" ++
  "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
  "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"prompt_cache_miss_tokens\":6,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
  "data: [DONE]\n\n"

def main : IO Unit := do
  let invalidUtf8 : List UInt8 :=
    "data: ".toUTF8.toList ++ [0xff, 0xfe] ++
    "\n\n".toUTF8.toList ++ "data: ok\n\n".toUTF8.toList

  checkSseFixture "lf multi-data"
    "data: alpha\ndata: beta\nevent: ignored\nid: 7\nretry: 10\n\n".toUTF8 ["alpha\nbeta"]
  checkSseFixture "cr multi-data"
    "data: alpha\rdata: beta\r:\r\r".toUTF8 ["alpha\nbeta"]
  checkSseFixture "crlf multi-data"
    "data: alpha\r\ndata: beta\r\n\r\n".toUTF8 ["alpha\nbeta"]
  checkSseFixture "comments and empty records"
    ": keepalive\n\n: another\n\ndata:\n\ndata: \n\n\n\n".toUTF8 []
  checkSseFixture "multi-byte utf8"
    "data: h\u00e9llo \u2713\n\n".toUTF8 ["h\u00e9llo \u2713"]
  checkSseFixture "colon and leading-space data"
    "data: a:b:c\ndata:  two\n\n".toUTF8 ["a:b:c\n two"]
  checkSseFixture "field-only data"
    "data\n\n".toUTF8 []
  checkSseFixture "invalid utf8 line"
    (bytesOfList invalidUtf8) ["ok"]
  checkSseFixture "empty stream"
    "".toUTF8 []

  let observerStream := cleanObserverStream.toUTF8
  let limits := StreamLimits.default
  let baseObs := observeRun limits [observerStream]
  ensure baseObs.done "observer single-chunk done"
  ensure (baseObs.observedModel == some "deepseek-chat")
    s!"observer model: {repr baseObs.observedModel}"
  ensure (baseObs.finishReason == some "stop")
    s!"observer finish reason: {repr baseObs.finishReason}"
  ensure baseObs.trailingUsage "observer trailing usage"
  ensure (baseObs.usage.availability == .complete)
    s!"observer usage availability: {repr baseObs.usage.availability}"
  ensure (baseObs.usage.input == .known 10) s!"observer input: {repr baseObs.usage.input}"
  ensure (baseObs.usage.output == .known 5) s!"observer output: {repr baseObs.usage.output}"
  ensure (baseObs.usage.totalReported == .known 15)
    s!"observer total: {repr baseObs.usage.totalReported}"
  ensure (baseObs.usage.cacheRead == .known 4)
    s!"observer cache read: {repr baseObs.usage.cacheRead}"
  ensure (baseObs.usage.reasoning == .known 2)
    s!"observer reasoning: {repr baseObs.usage.reasoning}"
  ensure (baseObs.usage.nativeExtras == [("prompt_cache_miss_tokens", 6)])
    s!"observer native extras: {repr baseObs.usage.nativeExtras}"
  ensure (baseObs.usage.derivedTotal == .known 15)
    s!"observer derived total: {repr baseObs.usage.derivedTotal}"
  ensure (baseObs.observedBytes == observerStream.size)
    s!"observer observed bytes: {baseObs.observedBytes}, expected {observerStream.size}"
  ensure (baseObs.breach == none) s!"observer breach: {repr baseObs.breach}"
  for chunks in partitionsOf observerStream do
    let snap := observeRun limits chunks
    ensure (snap == baseObs)
      s!"observer snapshot differs across partition: {repr snap} vs {repr baseObs}"

  let (pendingEvents, pendingState) := sseFold limits ["data: pending".toUTF8]
  ensure pendingEvents.isEmpty s!"pending line events: {repr pendingEvents}"
  let pendingOnce := Llm.DeepSeek.Sse.finish pendingState
  let pendingTwice := Llm.DeepSeek.Sse.finish pendingOnce
  let pendingSnap := Llm.DeepSeek.Sse.snapshot pendingOnce
  ensure pendingSnap.pendingEventAtEnd "pending line finish pending flag"
  ensure (Llm.DeepSeek.Sse.snapshot pendingTwice == pendingSnap)
    "repeated finish snapshot equality"

  let (lineEvents, lineState) := sseFold limits ["data: x\n".toUTF8]
  ensure lineEvents.isEmpty s!"line-only events: {repr lineEvents}"
  let lineSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish lineState)
  ensure lineSnap.pendingEventAtEnd "line-only finish pending flag"

  let (completeEvents, completeState) := sseFold limits ["data: x\n\n".toUTF8]
  ensure (completeEvents == ["x"]) s!"complete event data: {repr completeEvents}"
  let completeSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish completeState)
  ensure (!completeSnap.pendingEventAtEnd) "complete event finish pending flag"

  let droppedFinished := Llm.DeepSeek.Sse.finish lineState
  let (_, afterFinishEvents) := Llm.DeepSeek.Sse.foldChunk limits droppedFinished []
    "data: y\n\n".toUTF8 (fun acc event => event.data :: acc)
  ensure (afterFinishEvents == ["y"])
    s!"dropped pending line combined with later data: {repr afterFinishEvents}"

  IO.println "C6c: PASS"
