import Llm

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
  let base := twoSplits stream ++
    [byteChunks stream,
     fixedChunks 2 stream,
     fixedChunks 3 stream,
     fixedChunks 5 stream,
     fixedChunks 7 stream]
  base

def sseRun (limits : StreamLimits) (chunks : List ByteArray) : List SseEvent × Llm.DeepSeek.Sse.SseState :=
  let rec go (chunks : List ByteArray) (state : Llm.DeepSeek.Sse.SseState)
      (acc : List SseEvent) : List SseEvent × Llm.DeepSeek.Sse.SseState :=
    match chunks with
    | [] => (acc.reverse, state)
    | chunk :: rest =>
        let (state', acc') := Llm.DeepSeek.Sse.foldChunk limits state acc chunk
          (fun acc event => event :: acc)
        go rest state' acc'
  go chunks Llm.DeepSeek.Sse.empty []

def sseDatas (events : List SseEvent) : List String :=
  events.map (fun event => event.data)

def sseFinishedSnapshot (limits : StreamLimits) (chunks : List ByteArray) :
    Llm.DeepSeek.Sse.SseSnapshot :=
  let (_, state) := sseRun limits chunks
  Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state)

def checkSseFixture (name : String) (limits : StreamLimits) (stream : ByteArray)
    (expected : List String) : IO Unit := do
  for chunks in partitionsOf stream do
    let (events, _) := sseRun limits chunks
    ensure (sseDatas events == expected)
      s!"{name}: events {repr (sseDatas events)}, expected {repr expected}"
  let baseSnapshot := sseFinishedSnapshot limits [stream]
  for chunks in partitionsOf stream do
    let snap := sseFinishedSnapshot limits chunks
    ensure (snap == baseSnapshot) s!"{name}: snapshot differs across chunk partitions"
  ensure (baseSnapshot.breach.isNone) s!"{name}: unexpected breach {repr baseSnapshot.breach}"
  ensure (!baseSnapshot.observationTruncated) s!"{name}: unexpected observation truncation"
  ensure (baseSnapshot.framedBytes == baseSnapshot.observedBytes)
    s!"{name}: framed bytes {baseSnapshot.framedBytes} differ from observed {baseSnapshot.observedBytes}"

def checkSseBreach (name : String) (limits : StreamLimits) (chunks : List ByteArray)
    (expectedBreach : LimitBreach) (expectedObserved : Nat) : IO Unit := do
  let (_, state) := sseRun limits chunks
  let snap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish state)
  ensure (snap.breach == some expectedBreach)
    s!"{name}: breach {repr snap.breach}, expected {repr (some expectedBreach)}"
  ensure (snap.observedBytes == expectedObserved)
    s!"{name}: observedBytes {snap.observedBytes}, expected {expectedObserved}"
  ensure (snap.framedBytes == expectedObserved)
    s!"{name}: framedBytes {snap.framedBytes}, expected {expectedObserved}"
  ensure (!snap.observationTruncated) s!"{name}: unexpected observation truncation"

def observeRun (limits : StreamLimits) (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (chunks : List ByteArray) (state : ObserveState) : ObserveSnapshot :=
    match chunks with
    | [] => observeEnd state
    | chunk :: rest => go rest (observeChunk limits state chunk)
  go chunks observeStart

def checkObserveFixture (name : String) (limits : StreamLimits) (stream : ByteArray)
    (check : ObserveSnapshot → IO Unit) : IO Unit := do
  let base := observeRun limits [stream]
  check base
  for chunks in partitionsOf stream do
    let snap := observeRun limits chunks
    ensure (snap == base) s!"{name}: observe snapshot differs across chunk partitions"

def usageOf (snap : ObserveSnapshot) : UsageReport := snap.usage

/-- A complete synthetic DeepSeek stream: model, finish reason, trailing usage, `[DONE]`. -/
def cleanStream : String :=
  "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"}}]}\n\n" ++
  "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
  "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"prompt_cache_miss_tokens\":6,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
  "data: [DONE]\n\n"

def main : IO Unit := do
  -- Usage facts: missing vs known zero, derived total never replaces reported total.
  let emptyReport : UsageReport := UsageReport.empty
  ensure (emptyReport.availability == .unknown) "empty report availability"
  ensure (emptyReport.input == .missing) "empty report input"
  ensure (emptyReport.derivedTotal == .missing) "empty derived total"
  let zeroReport : UsageReport := {
    availability := .complete
    input := .known 0
    output := .known 0
    totalReported := .known 0
    reasoning := .known 0
  }
  ensure (zeroReport.input != .missing) "known zero is not missing"
  ensure (zeroReport.derivedTotal == .known 0) "known zero derived total"
  let reportedOnly : UsageReport := {
    availability := .complete
    input := .known 3
    output := .known 4
    totalReported := .known 100
  }
  ensure (reportedOnly.derivedTotal == .known 7) "derived total input plus output"
  ensure (reportedOnly.totalReported == .known 100) "derived total never replaces reported"
  let partialTotal : UsageReport := { availability := .partial, input := .known 3 }
  ensure (partialTotal.derivedTotal == .missing) "incomplete derived total missing"

  -- SSE scanner fixtures: LF, CR, CRLF, comments, multi-data, UTF-8, empty records.
  checkSseFixture "lf multi-data" StreamLimits.default
    "data: alpha\ndata: beta\nevent: ignored\nid: 7\nretry: 10\n\n".toUTF8 ["alpha\nbeta"]
  checkSseFixture "cr multi-data" StreamLimits.default
    "data: alpha\rdata: beta\r:\r\r".toUTF8 ["alpha\nbeta"]
  checkSseFixture "crlf multi-data" StreamLimits.default
    "data: alpha\r\ndata: beta\r\n\r\n".toUTF8 ["alpha\nbeta"]
  checkSseFixture "comments and empty records" StreamLimits.default
    ": keepalive\n\n: another\n\ndata:\n\ndata: \n\n\n\n".toUTF8 []
  checkSseFixture "multi-byte utf8" StreamLimits.default
    "data: h\u00e9llo \u2713\n\n".toUTF8 ["h\u00e9llo \u2713"]
  checkSseFixture "data value spaces and colons" StreamLimits.default
    "data: a:b:c\ndata:  two\n\n".toUTF8 ["a:b:c\n two"]
  checkSseFixture "data without colon is empty value" StreamLimits.default
    "data\n\n".toUTF8 []
  let invalidLineBytes : List UInt8 :=
    [0x64, 0x61, 0x74, 0x61, 0x3a, 0x20, 0xff, 0xfe, 0x0a, 0x0a]
    ++ "data: ok\n\n".toUTF8.toList
  checkSseFixture "invalid utf8 line is malformed without crash" StreamLimits.default
    (bytesOfList invalidLineBytes) ["ok"]
  checkSseFixture "empty stream" StreamLimits.default "".toUTF8 []

  -- Observation-only response limits: the limit itself is admitted, a byte over sets
  -- observation truncation and stops optional dispatch, while framing and the hard
  -- pending-event bound stay active.
  let okStream := "data: ok\n\n".toUTF8
  ensure (okStream.size == 10) "fixture byte count"
  let limitsResp (limit : Nat) : StreamLimits :=
    { maxResponseBytes := some limit, maxPendingEventBytes := 1000 }
  let okAtLimit := sseRun (limitsResp 10) [okStream]
  let okAtLimitSnap :=
    Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish okAtLimit.2)
  ensure (sseDatas okAtLimit.1 == ["ok"]) "response limit admits limit bytes"
  ensure (okAtLimitSnap.breach == none) "limit itself admitted"
  ensure (okAtLimitSnap.observedBytes == 10) "limit observed bytes"
  ensure (okAtLimitSnap.framedBytes == 10) "limit framed bytes"
  ensure (!okAtLimitSnap.observationTruncated) "limit itself truncated observation"
  let atNine := sseRun (limitsResp 9) [okStream]
  let atNineSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish atNine.2)
  ensure atNine.1.isEmpty "response observation truncation stops optional event dispatch"
  ensure (atNineSnap.breach == none) "response limit records no hard breach"
  ensure (atNineSnap.observedBytes == 9) "response limit observed admits limit bytes"
  ensure (atNineSnap.framedBytes == okStream.size) "response limit framing continues"
  ensure atNineSnap.observationTruncated "response limit observationTruncated is false"
  let atEight := sseRun (limitsResp 8) [okStream]
  let atEightSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish atEight.2)
  ensure atEight.1.isEmpty "response observation truncation stops optional dispatch at limit-1"
  ensure (atEightSnap.breach == none) "response limit limit-1 records no hard breach"
  ensure (atEightSnap.observedBytes == 8) "response limit limit-1 observed bytes"
  ensure (atEightSnap.framedBytes == okStream.size) "response limit limit-1 framing continues"
  ensure atEightSnap.observationTruncated "response limit limit-1 observationTruncated is false"
  let huge := bytesOfList (List.replicate 10000 (0x61 : UInt8))
  let hugeRun := sseRun (limitsResp 100) [huge]
  let hugeSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish hugeRun.2)
  ensure hugeRun.1.isEmpty "huge events empty"
  ensure (hugeSnap.breach == some (.pendingEventBytes 1001 1000))
    s!"huge chunk hard breach after observation stop: {repr hugeSnap.breach}"
  ensure (hugeSnap.observedBytes == 100)
    s!"huge observedBytes {hugeSnap.observedBytes}, expected 100"
  ensure (hugeSnap.framedBytes == 1000)
    s!"huge framedBytes {hugeSnap.framedBytes}, expected 1000"
  ensure hugeSnap.observationTruncated "huge observationTruncated is false"
  -- Further bytes after a hard breach are ignored; framing had continued until the breach.
  let (_, breachedState) := sseRun (limitsResp 5) [okStream, huge]
  let breachedSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish breachedState)
  ensure (breachedSnap.breach == some (.pendingEventBytes 1001 1000))
    s!"breach retained: {repr breachedSnap.breach}"
  ensure (breachedSnap.observedBytes == 5)
    s!"breach observedBytes {breachedSnap.observedBytes}, expected 5"
  ensure (breachedSnap.framedBytes == 1010)
    s!"breach framedBytes {breachedSnap.framedBytes}, expected 1010"
  ensure breachedSnap.observationTruncated "breach observationTruncated is false"

  -- Pending-event limits at limit-1, limit, limit+1.
  let pendingStream := "data: abc\n\n".toUTF8
  let limitsPending (limit : Nat) : StreamLimits :=
    { maxResponseBytes := none, maxPendingEventBytes := limit }
  let pendingAtLimit := sseRun (limitsPending 9) [pendingStream]
  ensure (sseDatas pendingAtLimit.1 == ["abc"]) "pending limit admits limit bytes"
  ensure ((Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish pendingAtLimit.2)).breach == none)
    "pending limit itself admitted"
  checkSseBreach "pending limit limit+1" (limitsPending 8) [pendingStream]
    (.pendingEventBytes 9 8) 8
  checkSseBreach "pending limit limit-1" (limitsPending 7) [pendingStream]
    (.pendingEventBytes 8 7) 7
  -- Long unterminated line.
  let longLine := bytesOfList ("data: ".toUTF8.toList ++ List.replicate 50 (0x61 : UInt8))
  let longLimit := 56
  let longOk := sseRun (limitsPending longLimit) [longLine]
  ensure (longOk.1.isEmpty) "unterminated line dispatches nothing"
  ensure ((Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish longOk.2)).breach == none)
    "long line at pending limit admitted"
  ensure ((Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish longOk.2)).pendingEventAtEnd)
    "unterminated line pending at end"
  checkSseBreach "long unterminated line limit+1" (limitsPending (longLimit - 1)) [longLine]
    (.pendingEventBytes longLimit (longLimit - 1)) (longLimit - 1)
  -- Many tiny lines: each event reset by a blank line stays under a small bound.
  let manyEvents := bytesOfList (List.flatten
    (List.replicate 200 "data: x\n\n".toUTF8.toList))
  let manyOk := sseRun (limitsPending 7) [manyEvents]
  ensure (manyOk.1.length == 200) "many reset events admitted under small pending bound"
  ensure ((Llm.DeepSeek.Sse.snapshot manyOk.2).breach == none) "many reset events no breach"
  -- Pending bytes accumulate across data lines until the blank line.
  let unseparated := bytesOfList (List.flatten
    (List.replicate 20 "data: x\n".toUTF8.toList))
  let (_, unseparatedState) := sseRun (limitsPending 100) [unseparated]
  let unseparatedSnap := Llm.DeepSeek.Sse.snapshot unseparatedState
  match unseparatedSnap.breach with
  | some (.pendingEventBytes observed limit) =>
      ensure (observed == 101 && limit == 100)
        s!"accumulated pending breach counts: observed {observed}, limit {limit}"
  | other => throw <| IO.userError s!"accumulated pending breach missing: {repr other}"
  -- Huge single chunk pending bound.
  checkSseBreach "pending huge single chunk" (limitsPending 25) [huge]
    (.pendingEventBytes 26 25) 25

  -- Finish drops an unterminated event and is idempotent.
  let (unterminatedEvents, unterminatedState) := sseRun StreamLimits.default ["data: pending".toUTF8]
  ensure unterminatedEvents.isEmpty "unterminated event not dispatched"
  let finishedOnce := Llm.DeepSeek.Sse.finish unterminatedState
  let finishedTwice := Llm.DeepSeek.Sse.finish finishedOnce
  let endSnap := Llm.DeepSeek.Sse.snapshot finishedOnce
  ensure endSnap.pendingEventAtEnd "finish marks pending line at end"
  ensure (Llm.DeepSeek.Sse.snapshot finishedTwice == endSnap) "finish idempotent"
  let (lineOnlyEvents, lineOnlyState) := sseRun StreamLimits.default ["data: x\n".toUTF8]
  ensure lineOnlyEvents.isEmpty "line without blank line not dispatched"
  ensure ((Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish lineOnlyState)).pendingEventAtEnd)
    "finish marks pending event data at end"
  let (completeEvents, completeState) := sseRun StreamLimits.default ["data: x\n\n".toUTF8]
  ensure (sseDatas completeEvents == ["x"]) "blank line dispatches"
  ensure (!(Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish completeState)).pendingEventAtEnd)
    "completed event not pending at end"
  -- After finish, the dropped pending line does not combine with later data.
  let afterFinish := Llm.DeepSeek.Sse.foldChunk StreamLimits.default
    (Llm.DeepSeek.Sse.finish lineOnlyState) [] "data: y\n\n".toUTF8
    (fun acc event => event :: acc)
  ensure (sseDatas afterFinish.2 == ["y"]) "dropped pending line does not leak into next event"

  -- DeepSeek observer: complete clean stream.
  let cleanStreamBytes := cleanStream.toUTF8
  let checkClean (snap : ObserveSnapshot) : IO Unit := do
    ensure snap.done "clean: done"
    ensure (snap.observedModel == some "deepseek-chat") "clean: model"
    ensure (snap.finishReason == some "stop") "clean: finish reason"
    ensure snap.trailingUsage "clean: trailing usage"
    ensure (snap.eventCount == 4) s!"clean: event count {snap.eventCount}"
    ensure (snap.jsonEventCount == 3) s!"clean: json event count {snap.jsonEventCount}"
    ensure (snap.invalidEventCount == 0) "clean: invalid events"
    ensure (snap.usageEventCount == 1) "clean: usage events"
    ensure (snap.observedBytes == cleanStreamBytes.size) "clean: observed bytes"
    ensure (snap.breach == none) "clean: no breach"
    ensure (!snap.sawErrorEvent) "clean: no error event"
    ensure (snap.errorEventType == none && snap.errorEventCode == none) "clean: no error fields"
    ensure (!snap.pendingEventAtEnd) "clean: no pending at end"
    ensure (!snap.observationTruncated) "clean: observation truncated"
    let usage := usageOf snap
    ensure (usage.availability == .complete) "clean: usage complete"
    ensure (usage.input == .known 10) "clean: input"
    ensure (usage.output == .known 5) "clean: output"
    ensure (usage.totalReported == .known 15) "clean: reported total"
    ensure (usage.cacheRead == .known 4) "clean: cache read"
    ensure (usage.cacheWrite == .missing) "clean: cache write missing"
    ensure (usage.reasoning == .known 2) "clean: reasoning"
    ensure (usage.nativeExtras == [("prompt_cache_miss_tokens", 6)]) "clean: native extras"
    ensure (usage.derivedTotal == .known 15) "clean: derived total"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .success) "clean: classify success"
  checkObserveFixture "clean stream" StreamLimits.default cleanStreamBytes checkClean

  -- Missing vs zero usage and wrong-typed usage fields.
  let zeroStream :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0,\"completion_tokens_details\":{\"reasoning_tokens\":0}}}\n\ndata: [DONE]\n\n"
  checkObserveFixture "known zero usage" StreamLimits.default zeroStream.toUTF8 fun snap => do
    ensure (snap.usage.availability == .complete) "zero: complete"
    ensure (snap.usage.input == .known 0) "zero: input known zero"
    ensure (snap.usage.output == .known 0) "zero: output known zero"
    ensure (snap.usage.totalReported == .known 0) "zero: total known zero"
    ensure (snap.usage.reasoning == .known 0) "zero: reasoning known zero"
    ensure (snap.usage.cacheRead == .missing) "zero: absent cache read missing"
    ensure (snap.usage.derivedTotal == .known 0) "zero: derived known zero"
    ensure snap.trailingUsage "zero: trailing usage"
  let wrongTyped :=
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":\"10\",\"completion_tokens\":true,\"total_tokens\":null,\"prompt_cache_hit_tokens\":-1,\"prompt_cache_miss_tokens\":1.5,\"completion_tokens_details\":{\"reasoning_tokens\":\"2\"}}}\n\ndata: [DONE]\n\n"
  checkObserveFixture "wrong typed usage" StreamLimits.default wrongTyped.toUTF8 fun snap => do
    ensure (snap.usage.availability == .complete) "wrong typed: complete"
    ensure (snap.usage.input == .missing) "wrong typed: input missing"
    ensure (snap.usage.output == .missing) "wrong typed: output missing"
    ensure (snap.usage.totalReported == .missing) "wrong typed: total missing"
    ensure (snap.usage.cacheRead == .missing) "wrong typed: cache read missing"
    ensure (snap.usage.reasoning == .missing) "wrong typed: reasoning missing"
    ensure (snap.usage.nativeExtras == []) "wrong typed: no extras"
    ensure (snap.usage.derivedTotal == .missing) "wrong typed: derived missing"
    ensure (!snap.trailingUsage) "wrong typed: non-empty choices not trailing"
    ensure (snap.usageEventCount == 1) "wrong typed: usage event counted"

  -- Repeated cumulative usage replaces; nested cache/reasoning never summed.
  let repeatStream :=
    "data: {\"choices\":[{\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"prompt_cache_miss_tokens\":6,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"total_tokens\":27}}\n\n" ++
    "data: [DONE]\n\n"
  checkObserveFixture "repeated cumulative usage" StreamLimits.default repeatStream.toUTF8 fun snap => do
    ensure (snap.usageEventCount == 2) "repeat: usage events"
    ensure (snap.usage.input == .known 20) "repeat: replaced input"
    ensure (snap.usage.output == .missing) "repeat: replaced output missing"
    ensure (snap.usage.totalReported == .known 27) "repeat: replaced total"
    ensure (snap.usage.cacheRead == .missing) "repeat: replaced cache read missing"
    ensure (snap.usage.reasoning == .missing) "repeat: replaced reasoning missing"
    ensure (snap.usage.nativeExtras == []) "repeat: replaced extras"
    ensure (snap.usage.derivedTotal == .missing) "repeat: derived missing after replacement"
    ensure (snap.usage.availability == .complete) "repeat: complete"
    ensure snap.trailingUsage "repeat: trailing usage from empty choices"
    ensure (snap.finishReason == some "length") "repeat: finish reason retained"

  -- Trailing usage is unset when usage arrives on a chunk with non-empty choices.
  let nonTrailing :=
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n"
  checkObserveFixture "non-trailing usage" StreamLimits.default nonTrailing.toUTF8 fun snap => do
    ensure (!snap.trailingUsage) "non-trailing: false"
    ensure (snap.usage.availability == .complete) "non-trailing: complete"

  -- Malformed events increment invalid count without crash or breach, retaining facts.
  let malformedStream :=
    "data: not json\n\n" ++
    "data: {\"a\":1,\"a\":2}\n\n" ++
    "data: [1,2]\n\n" ++
    "data: {\"model\":\"kept\"}\n\n" ++
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n"
  checkObserveFixture "malformed events" StreamLimits.default malformedStream.toUTF8 fun snap => do
    ensure (snap.invalidEventCount == 3) s!"malformed: invalid {snap.invalidEventCount}"
    ensure (snap.jsonEventCount == 2) s!"malformed: json {snap.jsonEventCount}"
    ensure (snap.eventCount == 6) s!"malformed: events {snap.eventCount}"
    ensure (snap.observedModel == some "kept") "malformed: model retained"
    ensure (snap.finishReason == some "stop") "malformed: finish reason retained"
    ensure snap.done "malformed: done"
    ensure (snap.breach == none) "malformed: no breach"
    ensure (snap.usage.availability == .unknown) "malformed: usage unknown"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .malformedStream) "malformed: classify"

  -- In-band error object records bounded type/code, never the message.
  let errorStream :=
    "data: {\"model\":\"m\"}\n\n" ++
    "data: {\"error\":{\"message\":\"provider payload text should not be copied\",\"type\":\"server_error\",\"code\":\"overloaded\"}}\n\n" ++
    "data: [DONE]\n\n"
  checkObserveFixture "error event" StreamLimits.default errorStream.toUTF8 fun snap => do
    ensure snap.sawErrorEvent "error: saw error"
    ensure (snap.errorEventType == some "server_error") "error: type"
    ensure (snap.errorEventCode == some "overloaded") "error: code"
    ensure (snap.observedModel == some "m") "error: model retained"
    ensure snap.done "error: done"
    ensure (snap.invalidEventCount == 0) "error: not invalid"
    ensure (snap.usage.availability == .unknown) "error: usage unknown"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .providerError none (some "overloaded"))
      "error: classify provider error"
  let longType := String.ofList (List.replicate 300 'x')
  let longErrorStream :=
    "data: {\"error\":{\"type\":\"" ++ longType ++ "\",\"code\":\"c\"}}\n\ndata: [DONE]\n\n"
  checkObserveFixture "long error type" StreamLimits.default longErrorStream.toUTF8 fun snap => do
    match snap.errorEventType with
    | some value =>
        ensure (value.length <= 256) s!"long error type length {value.length}"
        ensure (value.length == 256) "long error type bounded at 256"
    | none => throw <| IO.userError "long error type missing"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .providerError none (some "c"))
      "long error: classify code"

  -- [DONE] sets done and stops consuming further events and bytes.
  let doneEvent := "data: [DONE]\n\n"
  ensure (doneEvent.toUTF8.size == 14) "done fixture byte count"
  let doneLimits : StreamLimits :=
    { maxResponseBytes := some 100, maxPendingEventBytes := 1000 }
  let doneFirst := observeChunk doneLimits observeStart doneEvent.toUTF8
  let doneSecond := observeChunk doneLimits doneFirst
    (bytesOfList (List.replicate 1000 (0x62 : UInt8)))
  let doneSnap := observeEnd doneSecond
  ensure doneSnap.done "done: done"
  ensure (doneSnap.observedBytes == 14) s!"done: bytes after done ignored: {doneSnap.observedBytes}"
  ensure (doneSnap.breach == none) "done: no breach after done"
  ensure (doneSnap.eventCount == 1) "done: only done event counted"
  ensure (doneSnap.jsonEventCount == 0) "done: done is not json"
  ensure (doneSnap.invalidEventCount == 0) "done: garbage after done not parsed"
  ensure (!doneSnap.pendingEventAtEnd) "done: no pending at end"
  ensure (!doneSnap.observationTruncated) "done: observation truncated"
  let doneWithGarbage := observeEnd (observeChunk doneLimits observeStart
    (doneEvent ++ "data: not json\n\n" ++ String.ofList (List.replicate 500 'z')).toUTF8)
  ensure (doneWithGarbage.done && doneWithGarbage.invalidEventCount == 0)
    "done: subsequent events in same chunk ignored"
  ensure (doneWithGarbage.observedBytes == 14) "done: same-chunk bytes after done ignored"
  ensure (doneWithGarbage.breach == none) "done: same-chunk no breach"

  -- Truncation retains observed facts; unterminated event dropped at end.
  let truncatedUsage :=
    "data: {\"model\":\"m\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\n"
  checkObserveFixture "truncated usage" StreamLimits.default truncatedUsage.toUTF8 fun snap => do
    ensure (!snap.done) "truncated: not done"
    ensure (snap.observedModel == some "m") "truncated: model retained"
    ensure (snap.finishReason == some "stop") "truncated: finish reason retained"
    ensure (snap.usage.availability == .partial) "truncated: usage partial"
    ensure (snap.usage.input == .known 7) "truncated: input retained"
    ensure (snap.usage.output == .known 3) "truncated: output retained"
    ensure (snap.usageEventCount == 1) "truncated: usage event retained"
    ensure (!snap.pendingEventAtEnd) "truncated: no pending event"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .truncated) "truncated: classify"
  let truncatedPending :=
    "data: {\"model\":\"m\"}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9}}\n"
  checkObserveFixture "truncated pending event" StreamLimits.default truncatedPending.toUTF8
    fun snap => do
    ensure (!snap.done) "truncated pending: not done"
    ensure snap.pendingEventAtEnd "truncated pending: pending at end"
    ensure (snap.observedModel == some "m") "truncated pending: model retained"
    ensure (snap.jsonEventCount == 1) "truncated pending: dropped event not parsed"
    ensure (snap.eventCount == 1) "truncated pending: dropped event not dispatched"
    ensure (snap.usage.availability == .unknown) "truncated pending: usage unknown"
    ensure (snap.observedBytes == truncatedPending.toUTF8.size)
      "truncated pending: bytes counted"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .truncated)
      "truncated pending: classify truncated"

  -- Breach retains partial facts and classifies as limit breach.
  let firstModelRecord := "data: {\"model\":\"m\"}\n\n"
  let breachPendingStream := firstModelRecord ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":40}}\n\n"
  let smallPending : StreamLimits :=
    { maxResponseBytes := none, maxPendingEventBytes := 20 }
  let breachPendingSnap := observeRun smallPending [breachPendingStream.toUTF8]
  ensure (breachPendingSnap.observedModel == some "m") "breach pending: model retained"
  ensure (breachPendingSnap.jsonEventCount == 1) "breach pending: json retained"
  ensure (breachPendingSnap.usage.availability == .unknown) "breach pending: usage unknown"
  ensure (breachPendingSnap.breach == some (.pendingEventBytes 21 20))
    s!"breach pending: breach {repr breachPendingSnap.breach}"
  ensure (breachPendingSnap.observedBytes == firstModelRecord.toUTF8.size + 20)
    s!"breach pending: observed {breachPendingSnap.observedBytes}"
  ensure (Llm.DeepSeek.classifyCleanEnd breachPendingSnap ==
    .limitBreach (.pendingEventBytes 21 20)) "breach pending: classify"
  let usageEvent :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\n"
  let afterUsage := "data: {\"error\":{\"code\":\"x\"}}\n\n"
  let usageBytes := usageEvent.toUTF8.size
  let observationLimits : StreamLimits :=
    { maxResponseBytes := some (usageBytes + 1), maxPendingEventBytes := 1000 }
  let observationSnap := observeRun observationLimits [(usageEvent ++ afterUsage).toUTF8]
  ensure (observationSnap.usage.availability == .partial)
    "observation bound: usage partial"
  ensure (observationSnap.usage.input == .known 7) "observation bound: input retained"
  ensure (observationSnap.usage.output == .known 3) "observation bound: output retained"
  ensure (observationSnap.breach == none)
    s!"observation bound: breach {repr observationSnap.breach}, expected none"
  ensure observationSnap.observationTruncated "observation bound: truncation flag is false"
  ensure (observationSnap.observedBytes == usageBytes + 1)
    s!"observation bound: observed {observationSnap.observedBytes}, expected {usageBytes + 1}"
  ensure (observationSnap.usageEventCount == 1)
    s!"observation bound: usage events {observationSnap.usageEventCount}"
  ensure (!observationSnap.sawErrorEvent)
    "observation bound: event after truncation was parsed"
  ensure (Llm.DeepSeek.classifyCleanEnd observationSnap == .truncated)
    s!"observation bound: classify {repr (Llm.DeepSeek.classifyCleanEnd observationSnap)}"
  -- Breach classification wins over malformed and error facts.
  let breachAndError := observeRun smallPending
    [(firstModelRecord ++ "data: not json\n\ndata: {\"error\":{}}\n\n" ++
      "data: " ++ String.ofList (List.replicate 100 'q')).toUTF8]
  ensure (Llm.DeepSeek.classifyCleanEnd breachAndError ==
    .limitBreach (.pendingEventBytes 21 20)) "breach wins over other facts"

  -- Error with type only falls back to the recorded type as the provider code.
  let typeOnlyError :=
    "data: {\"error\":{\"type\":\"bad_type\"}}\n\ndata: [DONE]\n\n"
  checkObserveFixture "error type only" StreamLimits.default typeOnlyError.toUTF8 fun snap => do
    ensure snap.sawErrorEvent "type only: saw error"
    ensure (snap.errorEventCode == none) "type only: no code"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .providerError none (some "bad_type"))
      "type only: classify uses type fallback"
  -- Provider error wins over malformed events.
  let errorAndMalformed :=
    "data: not json\n\n" ++
    "data: {\"error\":{\"code\":\"e\"}}\n\ndata: [DONE]\n\n"
  checkObserveFixture "error and malformed" StreamLimits.default errorAndMalformed.toUTF8
    fun snap => do
    ensure (snap.invalidEventCount == 1) "error malformed: invalid counted"
    ensure (snap.sawErrorEvent) "error malformed: saw error"
    ensure (Llm.DeepSeek.classifyCleanEnd snap == .providerError none (some "e"))
      "error malformed: provider error wins"

  IO.println "sse_check: PASS"
