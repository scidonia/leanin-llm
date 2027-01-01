import Llm

open Llm.Limits
open Llm.Usage
open Llm.Snapshot
open Llm.OpenAI

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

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

partial def findRepoRoot (start : System.FilePath) (fuel : Nat) : IO System.FilePath := do
  if ← System.FilePath.isDir
      (start / "tests" / "fixtures" / "providers" / "openai_chat") then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

def readFixtureBytes (root : System.FilePath) (name : String) : IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / "openai_chat" / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"openai_chat/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"openai_chat/{name}: fixture is not valid UTF-8"

def readFixtureText (root : System.FilePath) (name : String) : IO String := do
  let bytes ← readFixtureBytes root name
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"openai_chat/{name}: fixture is not valid UTF-8"

def observeRun (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot × StreamContent :=
  let rec go (state : ObserveState) (rest : List ByteArray) :
      ObserveSnapshot × StreamContent :=
    match rest with
    | [] => (observeEnd state, observeContent state)
    | chunk :: more => go (observeChunk limits state chunk) more
  go observeStart chunks

def checkPartitionInvariance (name : String) (bytes : ByteArray)
    (baseSnap : ObserveSnapshot) (baseContent : StreamContent) : IO Unit := do
  for chunks in partitionsOf bytes do
    let (snap, content) := observeRun StreamLimits.default chunks
    ensure (snap == baseSnap)
      s!"{name}: observer snapshot differs across chunk partitions: {repr snap}"
    ensure (content == baseContent)
      s!"{name}: content differs across chunk partitions: {repr content}"

def observeInline (name : String) (text : String) : IO (ObserveSnapshot × StreamContent) := do
  let bytes := text.toUTF8
  let base := observeRun StreamLimits.default [bytes]
  checkPartitionInvariance name bytes base.1 base.2
  pure base

def observeDeepSeek (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (state : Llm.DeepSeek.ObserveState) (rest : List ByteArray) : ObserveSnapshot :=
    match rest with
    | [] => Llm.DeepSeek.observeEnd state
    | chunk :: more => go (Llm.DeepSeek.observeChunk StreamLimits.default state chunk) more
  go Llm.DeepSeek.observeStart chunks

def expectedTextToolCall : AccumulatedToolCall := {
  choiceIndex := 0
  callIndex := 0
  id := "call-syn-tool-1"
  name := "syn_tool"
  arguments := "{\"arg\":\"part\"}"
}

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16
  let textToolBytes ← readFixtureBytes root "stream_text_tool_deltas.sse"
  let textToolText ← readFixtureText root "stream_text_tool_deltas.sse"
  let missingBytes ← readFixtureBytes root "stream_missing_usage.sse"
  let missingText ← readFixtureText root "stream_missing_usage.sse"
  let zerosBytes ← readFixtureBytes root "stream_usage_zeros.sse"
  let zerosText ← readFixtureText root "stream_usage_zeros.sse"

  -- 1. Fixture corpus affirmative controls.
  ensure (containsSubstr textToolText "\"usage\"")
    "stream_text_tool_deltas.sse: missing usage control token"
  ensure (containsSubstr textToolText "\"gpt-syn-chat\"")
    "stream_text_tool_deltas.sse: missing model control token"
  ensure (containsSubstr textToolText "\"finish_reason\":\"tool_calls\"")
    "stream_text_tool_deltas.sse: missing finish_reason control token"
  ensure (containsSubstr textToolText "[DONE]")
    "stream_text_tool_deltas.sse: missing [DONE] control token"
  ensure (!containsSubstr missingText "\"usage\"")
    "stream_missing_usage.sse: unexpectedly contains usage object"
  ensure (containsSubstr zerosText "\"usage\"")
    "stream_usage_zeros.sse: missing usage object"

  -- 2. Split invariance and accumulation on stream_text_tool_deltas.sse.
  let (textToolSnap, textToolContent) := observeRun StreamLimits.default [textToolBytes]
  checkPartitionInvariance "stream_text_tool_deltas.sse" textToolBytes
    textToolSnap textToolContent
  ensure (textToolContent.text == "syn text ✓")
    s!"text tool fixture: text {repr textToolContent.text}, expected syn text ✓"
  ensure (textToolContent.toolCalls == [expectedTextToolCall])
    s!"text tool fixture: tool calls {repr textToolContent.toolCalls}"
  ensure (textToolSnap.observedModel == some "gpt-syn-chat")
    s!"text tool fixture: model {repr textToolSnap.observedModel}"
  ensure (textToolSnap.finishReason == some "tool_calls")
    s!"text tool fixture: finish reason {repr textToolSnap.finishReason}"
  ensure (textToolSnap.done && textToolSnap.trailingUsage)
    "text tool fixture: done/trailingUsage not set"
  ensure (textToolSnap.eventCount == 7 && textToolSnap.jsonEventCount == 6
      && textToolSnap.invalidEventCount == 0 && textToolSnap.usageEventCount == 1)
    s!"text tool fixture: counts {repr textToolSnap}"
  ensure (textToolSnap.observedBytes == textToolBytes.size)
    s!"text tool fixture: observedBytes {textToolSnap.observedBytes}, expected {textToolBytes.size}"
  ensure (textToolSnap.breach == none && !textToolSnap.pendingEventAtEnd
      && !textToolSnap.observationTruncated)
    s!"text tool fixture: unexpected limit/truncation facts {repr textToolSnap}"
  ensure (classifyCleanEnd textToolSnap == .success)
    s!"text tool fixture: outcome {repr (classifyCleanEnd textToolSnap)}"
  ensure (textToolSnap.usage.availability == .complete
      && textToolSnap.usage.input == .known 11
      && textToolSnap.usage.output == .known 7
      && textToolSnap.usage.totalReported == .known 18
      && textToolSnap.usage.cacheRead == .missing
      && textToolSnap.usage.cacheWrite == .missing
      && textToolSnap.usage.reasoning == .missing
      && textToolSnap.usage.nativeExtras == []
      && textToolSnap.usage.derivedTotal == .known 18)
    s!"text tool fixture: usage {repr textToolSnap.usage}"

  -- 3. Missing usage versus explicit zero usage.
  let (missingSnap, missingContent) := observeRun StreamLimits.default [missingBytes]
  checkPartitionInvariance "stream_missing_usage.sse" missingBytes missingSnap missingContent
  ensure (missingContent.text == "no counts" && missingContent.toolCalls == [])
    s!"missing usage fixture: content {repr missingContent}"
  ensure (missingSnap.observedModel == some "gpt-syn-chat"
      && missingSnap.finishReason == some "stop" && missingSnap.done)
    s!"missing usage fixture: facts {repr missingSnap}"
  ensure (missingSnap.usageEventCount == 0 && !missingSnap.trailingUsage)
    "missing usage fixture: unexpected usage event"
  ensure (missingSnap.usage.availability == .unknown
      && missingSnap.usage.input == .missing
      && missingSnap.usage.output == .missing
      && missingSnap.usage.totalReported == .missing)
    s!"missing usage fixture: usage {repr missingSnap.usage}"
  ensure (classifyCleanEnd missingSnap == .success)
    "missing usage fixture: clean [DONE] not success"

  let (zerosSnap, zerosContent) := observeRun StreamLimits.default [zerosBytes]
  checkPartitionInvariance "stream_usage_zeros.sse" zerosBytes zerosSnap zerosContent
  ensure (zerosContent.text == "zero counts" && zerosContent.toolCalls == [])
    s!"zero usage fixture: content {repr zerosContent}"
  ensure (zerosSnap.observedModel == some "gpt-syn-chat"
      && zerosSnap.finishReason == some "stop" && zerosSnap.done
      && zerosSnap.trailingUsage && zerosSnap.usageEventCount == 1)
    s!"zero usage fixture: facts {repr zerosSnap}"
  ensure (zerosSnap.usage.availability == .complete
      && zerosSnap.usage.input == .known 0
      && zerosSnap.usage.output == .known 0
      && zerosSnap.usage.totalReported == .known 0
      && zerosSnap.usage.cacheRead == .missing
      && zerosSnap.usage.reasoning == .missing
      && zerosSnap.usage.nativeExtras == []
      && zerosSnap.usage.input != .missing
      && zerosSnap.usage.output != .missing)
    s!"zero usage fixture: usage {repr zerosSnap.usage}"
  ensure (classifyCleanEnd zerosSnap == .success) "zero usage fixture: outcome mismatch"

  -- 4. Streaming usage maps only prompt/completion/total; details stay absent.
  let detailsStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14,\"prompt_tokens_details\":{\"cached_tokens\":6},\"completion_tokens_details\":{\"reasoning_tokens\":2},\"extra_tokens\":9}}\n\n" ++
    "data: [DONE]\n\n"
  let (detailsSnap, _) ← observeInline "usage details ignored" detailsStream
  ensure (detailsSnap.usage.availability == .complete
      && detailsSnap.usage.input == .known 10
      && detailsSnap.usage.output == .known 4
      && detailsSnap.usage.totalReported == .known 14
      && detailsSnap.usage.cacheRead == .missing
      && detailsSnap.usage.cacheWrite == .missing
      && detailsSnap.usage.reasoning == .missing
      && detailsSnap.usage.nativeExtras == []
      && detailsSnap.trailingUsage)
    s!"usage details ignored: usage {repr detailsSnap.usage}"
  let partialFieldsStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":6}}\n\n" ++
    "data: [DONE]\n\n"
  let (partialFieldsSnap, _) ← observeInline "usage partial fields" partialFieldsStream
  ensure (partialFieldsSnap.usage.input == .known 6
      && partialFieldsSnap.usage.output == .missing
      && partialFieldsSnap.usage.totalReported == .missing
      && partialFieldsSnap.usage.availability == .complete)
    s!"usage partial fields: usage {repr partialFieldsSnap.usage}"

  -- 5. [DONE] versus clean EOF, and bytes after [DONE] are not consumed.
  let (doneSnap, _) ← observeInline "[DONE] control" "data: [DONE]\n\n"
  ensure (doneSnap.done && classifyCleanEnd doneSnap == .success
      && doneSnap.eventCount == 1 && doneSnap.jsonEventCount == 0
      && doneSnap.usage.availability == .unknown)
    s!"[DONE] control: snapshot {repr doneSnap}"
  let cleanEofStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"eof\"}}]}\n\n"
  let (cleanEofSnap, cleanEofContent) ← observeInline "clean EOF" cleanEofStream
  ensure (!cleanEofSnap.done)
    "clean EOF: done should remain false without [DONE]"
  ensure (classifyCleanEnd cleanEofSnap == .truncated)
    s!"clean EOF: outcome {repr (classifyCleanEnd cleanEofSnap)}"
  ensure (classifyCleanEnd cleanEofSnap != .success)
    "clean EOF: classified success without [DONE]"
  ensure (cleanEofContent.text == "eof" && cleanEofSnap.eventCount == 1)
    s!"clean EOF: content/facts {repr cleanEofContent} {repr cleanEofSnap}"
  let afterDoneStream :=
    "data: [DONE]\n\ndata: {\"model\":\"gpt-syn-after\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"}}]}\n\n"
  let afterDoneBytes := afterDoneStream.toUTF8
  let (afterDoneSnap, afterDoneContent) :=
    observeRun StreamLimits.default [afterDoneBytes]
  ensure (afterDoneSnap.done && afterDoneSnap.eventCount == 1
      && afterDoneSnap.jsonEventCount == 0 && afterDoneSnap.observedModel == none)
    s!"after [DONE]: snapshot {repr afterDoneSnap}"
  ensure (afterDoneContent.text == "")
    s!"after [DONE]: content {repr afterDoneContent}"
  ensure (afterDoneSnap.observedBytes == "data: [DONE]\n\n".toUTF8.size)
    s!"after [DONE]: observedBytes {afterDoneSnap.observedBytes}, expected 14"

  -- 6. Inline CR/LF/CRLF and multi-byte UTF-8 split invariance.
  let crlfStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"crlf ✓\"}}]}\r\n\r\n" ++
    "data: [DONE]\r\n\r\n"
  let (crlfSnap, crlfContent) ← observeInline "inline CRLF" crlfStream
  ensure (crlfContent.text == "crlf ✓" && crlfSnap.done
      && classifyCleanEnd crlfSnap == .success)
    s!"inline CRLF: {repr crlfContent} {repr crlfSnap}"
  let crStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cr\"}}]}\r\r" ++
    "data: [DONE]\r\r"
  let (crSnap, crContent) ← observeInline "inline CR" crStream
  ensure (crContent.text == "cr" && crSnap.done
      && classifyCleanEnd crSnap == .success)
    s!"inline CR: {repr crContent} {repr crSnap}"
  let utf8Stream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"héllo ✓ 😀\"}}]}\n\n" ++
    "data: [DONE]\n\n"
  let (utf8Snap, utf8Content) ← observeInline "inline UTF-8" utf8Stream
  ensure (utf8Content.text == "héllo ✓ 😀" && utf8Snap.done)
    s!"inline UTF-8: {repr utf8Content}"
  ensure (classifyCleanEnd utf8Snap == .success) "inline UTF-8: outcome mismatch"

  -- 7. Tool-call merging, ordering, first non-empty id/name wins, non-string content ignored.
  let multiToolStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[" ++
    "{\"index\":1,\"delta\":{\"content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"call-syn-b\",\"function\":{\"name\":\"fn_b\",\"arguments\":\"B1\"}}]}}," ++
    "{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"\",\"function\":{\"name\":\"fn_a\",\"arguments\":\"A1\"}}]}}" ++
    "]}\n\n" ++
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[" ++
    "{\"index\":0,\"delta\":{\"content\":42,\"tool_calls\":[{\"index\":0,\"id\":\"call-syn-a\",\"function\":{\"name\":\"ignored_a\",\"arguments\":\"A2\"}}]}}," ++
    "{\"index\":1,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"ignored_b\",\"function\":{\"name\":\"ignored_b_name\",\"arguments\":\"B2\"}}]}}" ++
    "]}\n\n" ++
    "data: [DONE]\n\n"
  let (multiSnap, multiContent) ← observeInline "multi tool merge" multiToolStream
  ensure (multiContent.text == "")
    s!"multi tool merge: text {repr multiContent.text}"
  let expectedCalls : List AccumulatedToolCall := [
    { choiceIndex := 0, callIndex := 0, id := "call-syn-a", name := "fn_a",
      arguments := "A1A2" },
    { choiceIndex := 1, callIndex := 0, id := "call-syn-b", name := "fn_b",
      arguments := "B1B2" }
  ]
  ensure (multiContent.toolCalls == expectedCalls)
    s!"multi tool merge: toolCalls {repr multiContent.toolCalls}"
  ensure (multiSnap.observedModel == some "gpt-syn-chat" && multiSnap.done
      && classifyCleanEnd multiSnap == .success)
    "multi tool merge: snapshot facts mismatch"
  let callOrderStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[" ++
    "{\"index\":1,\"id\":\"call-syn-two\",\"function\":{\"name\":\"fn_two\",\"arguments\":\"2\"}}," ++
    "{\"index\":0,\"id\":\"call-syn-one\",\"function\":{\"name\":\"fn_one\",\"arguments\":\"1\"}}" ++
    "]}}]}\n\n" ++
    "data: [DONE]\n\n"
  let (_, callOrderContent) ← observeInline "tool call ordering" callOrderStream
  let expectedOrder : List AccumulatedToolCall := [
    { choiceIndex := 0, callIndex := 0, id := "call-syn-one", name := "fn_one",
      arguments := "1" },
    { choiceIndex := 0, callIndex := 1, id := "call-syn-two", name := "fn_two",
      arguments := "2" }
  ]
  ensure (callOrderContent.toolCalls == expectedOrder)
    s!"tool call ordering: {repr callOrderContent.toolCalls}"

  -- 8. Malformed and truncated events preserve facts; classifyCleanEnd precedence.
  let malformedStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"kept\"}}]}\n\n" ++
    "data: not-json\n\n" ++
    "data: [1,2]\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n"
  let (malformedSnap, malformedContent) ← observeInline "malformed events" malformedStream
  ensure (malformedContent.text == "kept"
      && malformedSnap.observedModel == some "gpt-syn-chat"
      && malformedSnap.finishReason == some "stop"
      && malformedSnap.done)
    s!"malformed events: facts {repr malformedContent} {repr malformedSnap}"
  ensure (malformedSnap.eventCount == 5 && malformedSnap.jsonEventCount == 2
      && malformedSnap.invalidEventCount == 2 && malformedSnap.breach == none)
    s!"malformed events: counts {repr malformedSnap}"
  ensure (classifyCleanEnd malformedSnap == .malformedStream)
    s!"malformed events: outcome {repr (classifyCleanEnd malformedSnap)}"

  let danglingStream := "data: {\"model\":\"gpt-syn-chat\"}"
  let (danglingSnap, _) ← observeInline "dangling event" danglingStream
  ensure (!danglingSnap.done && danglingSnap.pendingEventAtEnd
      && danglingSnap.eventCount == 0 && danglingSnap.observedModel == none)
    s!"dangling event: snapshot {repr danglingSnap}"
  ensure (classifyCleanEnd danglingSnap == .truncated)
    "dangling event: not truncated"

  let partialStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"kept\"}}]}\n\n" ++
    "data: {\"model\":\"late\"}"
  let (partialSnap, partialContent) ← observeInline "partial event at end" partialStream
  ensure (!partialSnap.done && partialSnap.pendingEventAtEnd
      && partialSnap.eventCount == 1 && partialSnap.jsonEventCount == 1
      && partialSnap.observedModel == some "gpt-syn-chat"
      && partialContent.text == "kept")
    s!"partial event at end: {repr partialSnap} {repr partialContent}"
  ensure (classifyCleanEnd partialSnap == .truncated)
    "partial event at end: not truncated"

  let errorStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"error\":{\"message\":\"synthetic secret payload\",\"type\":\"syn_error_type\",\"code\":\"syn_error_code\"}}\n\n" ++
    "data: [DONE]\n\n"
  let (errorSnap, _) ← observeInline "provider error" errorStream
  ensure (errorSnap.sawErrorEvent
      && errorSnap.errorEventType == some "syn_error_type"
      && errorSnap.errorEventCode == some "syn_error_code"
      && errorSnap.done)
    s!"provider error: snapshot {repr errorSnap}"
  ensure (classifyCleanEnd errorSnap == .providerError none (some "syn_error_code"))
    s!"provider error: outcome {repr (classifyCleanEnd errorSnap)}"
  ensure (!containsSubstr (reprStr errorSnap) "synthetic secret payload")
    "provider error: snapshot rendering exposed provider message"
  let typeOnlyStream :=
    "data: {\"error\":{\"message\":\"hidden msg\",\"type\":\"syn_type_only\"}}\n\n"
  let (typeOnlySnap, _) ← observeInline "provider error type only" typeOnlyStream
  ensure (typeOnlySnap.errorEventCode == none
      && typeOnlySnap.errorEventType == some "syn_type_only"
      && classifyCleanEnd typeOnlySnap == .providerError none (some "syn_type_only"))
    s!"provider error type only: {repr typeOnlySnap}"
  let errorMalformedStream :=
    "data: {\"error\":{\"code\":\"syn_error_wins\"}}\n\n" ++
    "data: not-json\n\n" ++
    "data: [DONE]\n\n"
  let (errorMalformedSnap, _) ← observeInline "provider error beats malformed" errorMalformedStream
  ensure (errorMalformedSnap.invalidEventCount == 1 && errorMalformedSnap.done)
    s!"provider error beats malformed: snapshot {repr errorMalformedSnap}"
  ensure (classifyCleanEnd errorMalformedSnap == .providerError none (some "syn_error_wins"))
    s!"provider error beats malformed: outcome {repr (classifyCleanEnd errorMalformedSnap)}"

  -- 9. Hard pending-event limits and accepted native prefix.
  let smallLimits : StreamLimits := { StreamLimits.default with maxPendingEventBytes := 12 }
  let validEvent := "data: {}\n\n"
  let validBytes := validEvent.toUTF8
  let p1 := observeChunkProgress smallLimits observeStart validBytes
  ensure (p1.acceptedBytes == validBytes.size && p1.breach == none)
    s!"pending limit valid event: progress {p1.acceptedBytes} {repr p1.breach}"
  let breachChunkText := "data: 1234567890\n\n"
  let breachChunk := breachChunkText.toUTF8
  let savedChunk := breachChunk
  let p2 := observeChunkProgress smallLimits p1.state breachChunk
  ensure (p2.acceptedBytes == 12)
    s!"pending breach: acceptedBytes {p2.acceptedBytes}, expected 12"
  ensure (p2.breach == some (LimitBreach.pendingEventBytes 13 12))
    s!"pending breach: breach {repr p2.breach}"
  ensure (breachChunk == savedChunk)
    "pending breach: native input ByteArray was mutated"
  ensure (bytesOfList (breachChunk.toList.take p2.acceptedBytes) == "data: 123456".toUTF8)
    "pending breach: accepted prefix differs from native chunk prefix"
  let breachSnap := observeEnd p2.state
  ensure (breachSnap.breach == some (LimitBreach.pendingEventBytes 13 12)
      && breachSnap.observedBytes == validBytes.size + 12
      && breachSnap.eventCount == 1 && breachSnap.jsonEventCount == 1
      && breachSnap.observedModel == none && !breachSnap.done)
    s!"pending breach: snapshot {repr breachSnap}"
  ensure (classifyCleanEnd breachSnap == .limitBreach (LimitBreach.pendingEventBytes 13 12))
    "pending breach: outcome mismatch"
  ensure (observeEnd p2.state == observeEnd (observeChunk smallLimits p1.state breachChunk))
    "pending breach: progress state differs from observeChunk state"
  let p3 := observeChunkProgress smallLimits p2.state "data: more\n\n".toUTF8
  ensure (p3.acceptedBytes == 0
      && p3.breach == some (LimitBreach.pendingEventBytes 13 12)
      && observeEnd p3.state == breachSnap)
    s!"pending breach follow-up: accepted {p3.acceptedBytes}, breach {repr p3.breach}"

  -- 10. Usage facts survive a hard breach; pending breach beats in-band error.
  let usageBeforeBreachEvent :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2,\"total_tokens\":5}}\n\n"
  let usageBeforeBreachBytes := usageBeforeBreachEvent.toUTF8
  let usageBreachLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := 100 }
  let u1 := observeChunkProgress usageBreachLimits observeStart usageBeforeBreachBytes
  ensure (u1.acceptedBytes == usageBeforeBreachBytes.size && u1.breach == none
      && usageBeforeBreachBytes.size - 2 <= 100)
    s!"usage before breach: first event progress {u1.acceptedBytes}"
  let hugeChunk := ("data: " ++ String.ofList (List.replicate 120 'x')).toUTF8
  let u2 := observeChunkProgress usageBreachLimits u1.state hugeChunk
  ensure (u2.acceptedBytes == 100
      && u2.breach == some (LimitBreach.pendingEventBytes 101 100))
    s!"usage before breach: progress {u2.acceptedBytes} {repr u2.breach}"
  let usageBreachSnap := observeEnd u2.state
  ensure (usageBreachSnap.usage.availability == .partial
      && usageBreachSnap.usage.input == .known 3
      && usageBreachSnap.usage.output == .known 2
      && usageBreachSnap.usage.totalReported == .known 5
      && usageBreachSnap.usageEventCount == 1
      && usageBreachSnap.observedBytes == usageBeforeBreachBytes.size + 100
      && !usageBreachSnap.done)
    s!"usage before breach: snapshot {repr usageBreachSnap}"
  ensure (classifyCleanEnd usageBreachSnap
      == .limitBreach (LimitBreach.pendingEventBytes 101 100))
    "usage before breach: outcome mismatch"

  let errorBeforeBreach := "data: {\"error\":{\"code\":\"syn_b\"}}\n\n".toUTF8
  let errorBreachLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := 64 }
  let e1 := observeChunkProgress errorBreachLimits observeStart errorBeforeBreach
  ensure (e1.breach == none && errorBeforeBreach.size - 2 <= 64)
    s!"error before breach: first event progress {e1.acceptedBytes} {repr e1.breach}"
  let e2 := observeChunkProgress errorBreachLimits e1.state hugeChunk
  let errorBreachSnap := observeEnd e2.state
  ensure (errorBreachSnap.sawErrorEvent && errorBreachSnap.errorEventCode == some "syn_b"
      && errorBreachSnap.breach == some (LimitBreach.pendingEventBytes 65 64))
    s!"error before breach: snapshot {repr errorBreachSnap}"
  ensure (classifyCleanEnd errorBreachSnap
      == .limitBreach (LimitBreach.pendingEventBytes 65 64))
    s!"error before breach: breach precedence outcome {repr (classifyCleanEnd errorBreachSnap)}"

  -- 11. Observation-only response truncation: facts stop, framing and [DONE] continue.
  let baseEvent := "data: {}\n\n"
  let baseBytes := baseEvent.toUTF8
  let truncLimits : StreamLimits := { StreamLimits.default with maxResponseBytes := some 100 }
  let t1 := observeChunkProgress truncLimits observeStart baseBytes
  let t2 := observeChunkProgress truncLimits t1.state usageBeforeBreachBytes
  ensure (t2.acceptedBytes == usageBeforeBreachBytes.size && t2.breach == none)
    "truncation setup: first events not fully accepted"
  ensure (baseBytes.size + usageBeforeBreachBytes.size == 99)
    s!"truncation setup: prefix size {baseBytes.size + usageBeforeBreachBytes.size}"
  let lateEvent :=
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"}}]}\n\n"
  let latePlusDone := lateEvent ++ "data: [DONE]\n\n"
  let t3 := observeChunkProgress truncLimits t2.state latePlusDone.toUTF8
  let truncSnap := observeEnd t3.state
  ensure (t3.acceptedBytes == latePlusDone.toUTF8.size && t3.breach == none)
    s!"truncation: progress {t3.acceptedBytes} {repr t3.breach}"
  ensure (truncSnap.observationTruncated && truncSnap.breach == none
      && truncSnap.observedBytes == 100
      && truncSnap.done && truncSnap.eventCount == 2
      && truncSnap.jsonEventCount == 2 && truncSnap.usageEventCount == 1)
    s!"truncation: snapshot {repr truncSnap}"
  let truncContent := observeContent t3.state
  ensure (truncContent.text == "")
    s!"truncation: late content accumulated {repr truncContent.text}"
  ensure (truncSnap.usage.availability == .partial
      && truncSnap.usage.input == .known 3
      && truncSnap.usage.output == .known 2
      && truncSnap.usage.totalReported == .known 5)
    s!"truncation: usage {repr truncSnap.usage}"
  ensure (classifyCleanEnd truncSnap == .success)
    s!"truncation after [DONE]: outcome {repr (classifyCleanEnd truncSnap)}"
  let lateOnly := observeChunkProgress truncLimits t2.state lateEvent.toUTF8
  let lateOnlySnap := observeEnd lateOnly.state
  ensure (lateOnlySnap.observationTruncated && !lateOnlySnap.done
      && lateOnlySnap.usage.availability == .partial
      && classifyCleanEnd lateOnlySnap == .truncated)
    s!"truncation without [DONE]: snapshot {repr lateOnlySnap}"

  -- 12. DeepSeek observer remains unchanged on the fixture streams.
  let dsFinalBytes ← readFixtureBytes root "stream_final_usage.sse"
  let dsFinalSnap := observeDeepSeek [dsFinalBytes]
  ensure (dsFinalSnap.done && Llm.DeepSeek.classifyCleanEnd dsFinalSnap == .success
      && dsFinalSnap.eventCount == 4 && dsFinalSnap.jsonEventCount == 3
      && dsFinalSnap.usageEventCount == 1 && dsFinalSnap.trailingUsage
      && dsFinalSnap.usage.availability == .complete
      && dsFinalSnap.usage.input == .known 8
      && dsFinalSnap.usage.output == .known 4
      && dsFinalSnap.usage.totalReported == .known 12)
    s!"DeepSeek observer control: {repr dsFinalSnap}"
  let dsTextToolSnap := observeDeepSeek [textToolBytes]
  ensure (dsTextToolSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsTextToolSnap == .success
      && dsTextToolSnap.eventCount == 7 && dsTextToolSnap.jsonEventCount == 6
      && dsTextToolSnap.usageEventCount == 1
      && dsTextToolSnap.usage.availability == .complete
      && dsTextToolSnap.usage.input == .known 11
      && dsTextToolSnap.usage.output == .known 7
      && dsTextToolSnap.usage.totalReported == .known 18)
    s!"DeepSeek observer on new fixture: {repr dsTextToolSnap}"
  let dsMissingSnap := observeDeepSeek [missingBytes]
  ensure (dsMissingSnap.done && dsMissingSnap.usage.availability == .unknown
      && dsMissingSnap.usageEventCount == 0)
    s!"DeepSeek observer missing usage: {repr dsMissingSnap}"
  let dsZerosSnap := observeDeepSeek [zerosBytes]
  ensure (dsZerosSnap.done
      && dsZerosSnap.usage.availability == .complete
      && dsZerosSnap.usage.input == .known 0
      && dsZerosSnap.usage.output == .known 0
      && dsZerosSnap.usage.totalReported == .known 0)
    s!"DeepSeek observer zero usage: {repr dsZerosSnap}"

  -- 13. P2 OpenAI finite classification remains unchanged, including cache/reasoning fields.
  let finiteBody :=
    "{\"id\":\"chatcmpl-syn-finite\",\"model\":\"gpt-syn-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"syn finite\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8,\"prompt_tokens_details\":{\"cached_tokens\":2},\"completion_tokens_details\":{\"reasoning_tokens\":1}}}"
  let finiteResult := classifyFinite 200 finiteBody.toUTF8
  ensure (finiteResult.outcome == .success
      && finiteResult.snapshot.observedModel == some "gpt-syn-chat"
      && finiteResult.snapshot.finishReason == some "stop"
      && finiteResult.snapshot.usage.availability == .complete
      && finiteResult.snapshot.usage.input == .known 5
      && finiteResult.snapshot.usage.output == .known 3
      && finiteResult.snapshot.usage.totalReported == .known 8
      && finiteResult.snapshot.usage.cacheRead == .known 2
      && finiteResult.snapshot.usage.reasoning == .known 1
      && finiteResult.snapshot.usage.nativeExtras == [])
    s!"P2 finite control: {repr finiteResult}"
  let finiteError := classifyFinite 200
    "{\"error\":{\"message\":\"synthetic hidden\",\"type\":\"syn_type\",\"code\":\"syn_code\"}}".toUTF8
  ensure (finiteError.outcome == .providerError none (some "syn_code")
      && !containsSubstr (reprStr finiteError.snapshot) "synthetic hidden")
    s!"P2 finite error control: {repr finiteError}"

  IO.println "openai_stream_check: PASS"
