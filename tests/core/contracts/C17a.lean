import Llm

open Llm.Limits
open Llm.Usage
open Llm.Snapshot
open Llm.Lifecycle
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
  -- 0. Count and substring-detector affirmative controls.
  ensure (Count.missing != Count.known 0)
    "count control: known zero and missing must be distinct"
  ensure (containsSubstr "probe \"usage\" end" "\"usage\"")
    "usage detector control: known containing probe did not match"
  ensure (containsSubstr "probe \"gpt-syn-chat\" end" "\"gpt-syn-chat\"")
    "model detector control: known containing probe did not match"
  ensure (containsSubstr "probe \"finish_reason\":\"tool_calls\" end" "\"finish_reason\":\"tool_calls\"")
    "finish detector control: known containing probe did not match"
  ensure (containsSubstr "probe [DONE] end" "[DONE]")
    "[DONE] detector control: known containing probe did not match"

  let root ← findRepoRoot (← IO.currentDir) 16
  let textToolBytes ← readFixtureBytes root "stream_text_tool_deltas.sse"
  let textToolText ← readFixtureText root "stream_text_tool_deltas.sse"
  let missingBytes ← readFixtureBytes root "stream_missing_usage.sse"
  let missingText ← readFixtureText root "stream_missing_usage.sse"
  let zerosBytes ← readFixtureBytes root "stream_usage_zeros.sse"
  let zerosText ← readFixtureText root "stream_usage_zeros.sse"
  let finalUsageBytes ← readFixtureBytes root "stream_final_usage.sse"
  let finalUsageText ← readFixtureText root "stream_final_usage.sse"

  -- 1. Fixture corpus affirmative controls.
  ensure (containsSubstr textToolText "\"usage\"")
    "stream_text_tool_deltas.sse: missing usage control token"
  ensure (containsSubstr textToolText "\"gpt-syn-chat\"")
    "stream_text_tool_deltas.sse: missing model control token"
  ensure (containsSubstr textToolText "\"finish_reason\":\"tool_calls\"")
    "stream_text_tool_deltas.sse: missing finish_reason control token"
  ensure (containsSubstr textToolText "[DONE]")
    "stream_text_tool_deltas.sse: missing [DONE] control token"
  ensure (containsSubstr missingText "\"choices\"")
    "stream_missing_usage.sse: missing positive fixture token control"
  ensure (!containsSubstr missingText "\"usage\"")
    "stream_missing_usage.sse: unexpectedly contains usage object"
  ensure (containsSubstr zerosText "\"usage\"")
    "stream_usage_zeros.sse: missing usage object"
  ensure (containsSubstr zerosText "\"total_tokens\":0")
    "stream_usage_zeros.sse: missing zero token control"
  ensure (containsSubstr finalUsageText "\"model\":\"gpt-syn-chat\""
      && containsSubstr finalUsageText "\"finish_reason\":\"stop\""
      && containsSubstr finalUsageText
        "\"usage\":{\"prompt_tokens\":8,\"completion_tokens\":4,\"total_tokens\":12}"
      && containsSubstr finalUsageText "\"usage\""
      && containsSubstr finalUsageText "[DONE]")
    "stream_final_usage.sse: missing model/usage/finish/[DONE] control token"

  -- 2. Split invariance, text/tool-call accumulation, model and finish extraction.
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
  let (finalUsageSnap, finalUsageContent) := observeRun StreamLimits.default [finalUsageBytes]
  checkPartitionInvariance "stream_final_usage.sse" finalUsageBytes
    finalUsageSnap finalUsageContent
  ensure (finalUsageContent.text == "syn-oc-ok" && finalUsageContent.toolCalls == [])
    s!"final usage fixture: content {repr finalUsageContent}"
  ensure (finalUsageSnap.observedModel == some "gpt-syn-chat"
      && finalUsageSnap.finishReason == some "stop")
    s!"final usage fixture: model/finish {repr finalUsageSnap}"
  ensure (finalUsageSnap.done && finalUsageSnap.trailingUsage)
    "final usage fixture: done/trailingUsage not set"
  ensure (finalUsageSnap.eventCount == 4 && finalUsageSnap.jsonEventCount == 3
      && finalUsageSnap.usageEventCount == 1 && finalUsageSnap.invalidEventCount == 0)
    s!"final usage fixture: counts {repr finalUsageSnap}"
  ensure (finalUsageSnap.observedBytes == finalUsageBytes.size)
    s!"final usage fixture: observedBytes {finalUsageSnap.observedBytes}, expected {finalUsageBytes.size}"
  ensure (finalUsageSnap.breach == none && !finalUsageSnap.pendingEventAtEnd
      && !finalUsageSnap.observationTruncated && !finalUsageSnap.sawErrorEvent)
    s!"final usage fixture: unexpected limit/truncation/error facts {repr finalUsageSnap}"
  ensure (finalUsageSnap.usage.availability == .complete
      && finalUsageSnap.usage.input == .known 8
      && finalUsageSnap.usage.output == .known 4
      && finalUsageSnap.usage.totalReported == .known 12
      && finalUsageSnap.usage.cacheRead == .missing
      && finalUsageSnap.usage.cacheWrite == .missing
      && finalUsageSnap.usage.reasoning == .missing
      && finalUsageSnap.usage.nativeExtras == []
      && finalUsageSnap.usage.derivedTotal == .known 12)
    s!"final usage fixture: usage {repr finalUsageSnap.usage}"
  ensure (classifyCleanEnd finalUsageSnap == .success)
    s!"final usage fixture: outcome {repr (classifyCleanEnd finalUsageSnap)}"
  ensure (textToolSnap.usage.availability == .complete
      && textToolSnap.usage.input == .known 11
      && textToolSnap.usage.output == .known 7
      && textToolSnap.usage.totalReported == .known 18
      && textToolSnap.usage.cacheRead == .missing
      && textToolSnap.usage.cacheWrite == .missing
      && textToolSnap.usage.reasoning == .missing
      && textToolSnap.usage.nativeExtras == []
      && textToolSnap.usage.derivedTotal == .known 18
      && textToolSnap.usage.derivedTotal
        == (match textToolSnap.usage.input, textToolSnap.usage.output with
            | .known i, .known o => .known (i + o)
            | _, _ => .missing))
    s!"text tool fixture: usage {repr textToolSnap.usage}"

  -- 2b. Multi-choice fragments concatenate in choices array order within an event and in
  --     stream order across events, even when declared indices are reversed.
  let multiChoiceOrderStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":1,\"delta\":{\"content\":\"B\"}},{\"index\":0,\"delta\":{\"content\":\"A\"}}]}\n\n" ++
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":1,\"delta\":{\"content\":\"2\"}},{\"index\":0,\"delta\":{\"content\":\"1\"}}]}\n\n" ++
    "data: [DONE]\n\n"
  let (multiChoiceSnap, multiChoiceContent) ←
    observeInline "multi-choice array order" multiChoiceOrderStream
  ensure (multiChoiceContent.text == "BA21" && multiChoiceContent.toolCalls == [])
    s!"multi-choice array order: text {repr multiChoiceContent.text}, toolCalls {repr multiChoiceContent.toolCalls}"
  ensure (multiChoiceSnap.done
      && multiChoiceSnap.observedModel == some "gpt-syn-chat"
      && classifyCleanEnd multiChoiceSnap == .success)
    s!"multi-choice array order: snapshot {repr multiChoiceSnap}"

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
      && missingSnap.usage.totalReported == .missing
      && missingSnap.usage.cacheRead == .missing
      && missingSnap.usage.cacheWrite == .missing
      && missingSnap.usage.reasoning == .missing
      && missingSnap.usage.nativeExtras == []
      && missingSnap.usage.derivedTotal == .missing)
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
      && zerosSnap.usage.cacheWrite == .missing
      && zerosSnap.usage.reasoning == .missing
      && zerosSnap.usage.nativeExtras == []
      && zerosSnap.usage.input != .missing
      && zerosSnap.usage.output != .missing
      && zerosSnap.usage.derivedTotal == .known 0)
    s!"zero usage fixture: usage {repr zerosSnap.usage}"
  ensure (classifyCleanEnd zerosSnap == .success) "zero usage fixture: outcome mismatch"

  -- 4. Streaming usage maps only prompt/completion/total; details stay absent.
  let detailsStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14,\"prompt_tokens_details\":{\"cached_tokens\":6},\"completion_tokens_details\":{\"reasoning_tokens\":2},\"prompt_cache_hit_tokens\":6,\"extra_tokens\":9}}\n\n" ++
    "data: [DONE]\n\n"
  ensure (containsSubstr detailsStream "\"cached_tokens\""
      && containsSubstr detailsStream "\"reasoning_tokens\""
      && containsSubstr detailsStream "\"prompt_cache_hit_tokens\""
      && containsSubstr detailsStream "\"extra_tokens\"")
    "usage details control: raw stream lacks cache/reasoning/extra marker spellings"
  ensure (containsSubstr ("probe \"cached_tokens\" end") "\"cached_tokens\""
      && containsSubstr ("probe \"reasoning_tokens\" end") "\"reasoning_tokens\""
      && containsSubstr ("probe \"prompt_cache_hit_tokens\" end") "\"prompt_cache_hit_tokens\""
      && containsSubstr ("probe \"extra_tokens\" end") "\"extra_tokens\"")
    "usage details marker detector control: known containing probe did not match"
  let (detailsSnap, detailsContent) := observeRun StreamLimits.default [detailsStream.toUTF8]
  ensure (detailsContent.text == "" && detailsContent.toolCalls == [])
    s!"usage details ignored: content {repr detailsContent}"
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
  let (partialFieldsSnap, _) := observeRun StreamLimits.default [partialFieldsStream.toUTF8]
  ensure (partialFieldsSnap.usage.input == .known 6
      && partialFieldsSnap.usage.output == .missing
      && partialFieldsSnap.usage.totalReported == .missing
      && partialFieldsSnap.usage.cacheRead == .missing
      && partialFieldsSnap.usage.reasoning == .missing
      && partialFieldsSnap.usage.nativeExtras == []
      && partialFieldsSnap.usage.availability == .complete)
    s!"usage partial fields: usage {repr partialFieldsSnap.usage}"

  -- 5. Repeated usage replaces rather than sums; trailingUsage binds usage-only chunks.
  let repeatedUsageStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":1,\"total_tokens\":10}}\n\n" ++
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}}\n\n" ++
    "data: [DONE]\n\n"
  let (repeatedSnap, _) := observeRun StreamLimits.default [repeatedUsageStream.toUTF8]
  ensure (repeatedSnap.usageEventCount == 2 && repeatedSnap.trailingUsage
      && repeatedSnap.usage.availability == .complete
      && repeatedSnap.usage.input == .known 10
      && repeatedSnap.usage.output == .known 4
      && repeatedSnap.usage.totalReported == .known 14
      && repeatedSnap.usage.cacheRead == .missing
      && repeatedSnap.usage.reasoning == .missing
      && repeatedSnap.usage.nativeExtras == []
      && classifyCleanEnd repeatedSnap == .success)
    s!"repeated usage: snapshot {repr repeatedSnap}"
  let absentChoicesUsageStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8}}\n\n" ++
    "data: [DONE]\n\n"
  let (absentChoicesUsageSnap, absentChoicesUsageContent) ←
    observeInline "usage-only absent choices" absentChoicesUsageStream
  ensure (absentChoicesUsageContent.text == "" && absentChoicesUsageContent.toolCalls == [])
    s!"usage-only absent choices: content {repr absentChoicesUsageContent}"
  ensure (absentChoicesUsageSnap.trailingUsage
      && absentChoicesUsageSnap.usageEventCount == 1
      && absentChoicesUsageSnap.usage.availability == .complete
      && absentChoicesUsageSnap.usage.input == .known 5
      && absentChoicesUsageSnap.usage.output == .known 3
      && absentChoicesUsageSnap.usage.totalReported == .known 8
      && absentChoicesUsageSnap.usage.cacheRead == .missing
      && absentChoicesUsageSnap.usage.reasoning == .missing
      && absentChoicesUsageSnap.usage.nativeExtras == []
      && classifyCleanEnd absentChoicesUsageSnap == .success)
    s!"usage-only absent choices: snapshot {repr absentChoicesUsageSnap}"
  let midUsageStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"mid\"}}],\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":1,\"total_tokens\":3}}\n\n" ++
    "data: [DONE]\n\n"
  let (midUsageSnap, midUsageContent) :=
    observeRun StreamLimits.default [midUsageStream.toUTF8]
  ensure (midUsageContent.text == "mid"
      && midUsageSnap.usageEventCount == 1 && !midUsageSnap.trailingUsage
      && midUsageSnap.usage.availability == .complete
      && midUsageSnap.usage.input == .known 2
      && midUsageSnap.usage.output == .known 1
      && midUsageSnap.usage.totalReported == .known 3
      && midUsageSnap.usage.cacheRead == .missing
      && midUsageSnap.usage.reasoning == .missing
      && midUsageSnap.usage.nativeExtras == [])
    s!"usage on non-empty choices: snapshot {repr midUsageSnap}"

  -- 6. [DONE] success versus clean EOF truncated, and bytes after [DONE] unconsumed.
  let (doneSnap, _) ← observeInline "done control" "data: [DONE]\n\n"
  ensure (doneSnap.done && classifyCleanEnd doneSnap == .success
      && doneSnap.eventCount == 1 && doneSnap.jsonEventCount == 0
      && doneSnap.invalidEventCount == 0 && doneSnap.usageEventCount == 0
      && !doneSnap.trailingUsage && doneSnap.usage.availability == .unknown
      && doneSnap.observedBytes == "data: [DONE]\n\n".toUTF8.size)
    s!"[DONE] control: snapshot {repr doneSnap}"
  let cleanEofStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"eof\"}}]}\n\n"
  let (cleanEofSnap, cleanEofContent) ← observeInline "clean EOF" cleanEofStream
  ensure (!cleanEofSnap.done)
    "clean EOF: done should remain false without [DONE]"
  ensure (classifyCleanEnd cleanEofSnap == .truncated)
    s!"clean EOF: outcome {repr (classifyCleanEnd cleanEofSnap)}"
  ensure (cleanEofContent.text == "eof" && cleanEofSnap.eventCount == 1
      && cleanEofSnap.jsonEventCount == 1
      && cleanEofSnap.observedModel == some "gpt-syn-chat"
      && cleanEofSnap.usage.availability == .unknown)
    s!"clean EOF: content/facts {repr cleanEofContent} {repr cleanEofSnap}"
  let afterDoneStream :=
    "data: [DONE]\n\ndata: {\"model\":\"gpt-syn-after\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"}}]}\n\n"
  ensure (containsSubstr afterDoneStream "gpt-syn-after")
    "after [DONE] control: raw stream lacks late model spelling"
  let (afterDoneSnap, afterDoneContent) ← observeInline "after [DONE]" afterDoneStream
  ensure (afterDoneSnap.done && afterDoneSnap.eventCount == 1
      && afterDoneSnap.jsonEventCount == 0 && afterDoneSnap.observedModel == none)
    s!"after [DONE]: snapshot {repr afterDoneSnap}"
  ensure (afterDoneContent.text == "")
    s!"after [DONE]: content {repr afterDoneContent}"
  ensure (afterDoneSnap.observedBytes == "data: [DONE]\n\n".toUTF8.size)
    s!"after [DONE]: observedBytes {afterDoneSnap.observedBytes}, expected 14"
  ensure (classifyCleanEnd afterDoneSnap == .success)
    "after [DONE]: not success"

  -- 7. Inline CR/LF/CRLF and multi-byte UTF-8 split invariance.
  let crlfStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"crlf ✓\"}}]}\r\n\r\n" ++
    "data: [DONE]\r\n\r\n"
  let (crlfSnap, crlfContent) ← observeInline "inline CRLF" crlfStream
  ensure (crlfContent.text == "crlf ✓" && crlfSnap.done
      && crlfSnap.observedModel == some "gpt-syn-chat"
      -- `[DONE]` dispatches on the terminating CR of the final CRLF, leaving its LF continuation
      -- unconsumed, so the byte total is the input size less that one trailing byte.
      && crlfSnap.observedBytes == crlfStream.toUTF8.size - 1
      && classifyCleanEnd crlfSnap == .success)
    s!"inline CRLF: {repr crlfContent} {repr crlfSnap}"
  let crStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cr\"}}]}\r\r" ++
    "data: [DONE]\r\r"
  let (crSnap, crContent) ← observeInline "inline CR" crStream
  ensure (crContent.text == "cr" && crSnap.done
      && crSnap.observedModel == some "gpt-syn-chat"
      && crSnap.observedBytes == crStream.toUTF8.size
      && classifyCleanEnd crSnap == .success)
    s!"inline CR: {repr crContent} {repr crSnap}"
  let lfStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lf\"}}]}\n\n" ++
    "data: [DONE]\n\n"
  let (lfSnap, lfContent) ← observeInline "inline LF" lfStream
  ensure (lfContent.text == "lf" && lfSnap.done
      && lfSnap.observedBytes == lfStream.toUTF8.size
      && classifyCleanEnd lfSnap == .success)
    s!"inline LF: {repr lfContent} {repr lfSnap}"
  let utf8Stream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"héllo ✓ 😀\"}}]}\n\n" ++
    "data: [DONE]\n\n"
  let (utf8Snap, utf8Content) ← observeInline "inline UTF-8" utf8Stream
  ensure (utf8Content.text == "héllo ✓ 😀" && utf8Snap.done
      && utf8Snap.observedBytes == utf8Stream.toUTF8.size)
    s!"inline UTF-8: {repr utf8Content}"
  ensure (classifyCleanEnd utf8Snap == .success) "inline UTF-8: outcome mismatch"

  -- 8. Latest string model and finish_reason extraction.
  let latestFactsStream :=
    "data: {\"model\":\"gpt-syn-first\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n" ++
    "data: {\"model\":42,\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":null}]}\n\n" ++
    "data: {\"model\":\"gpt-syn-latest\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n"
  let (latestSnap, _) ← observeInline "latest model and finish" latestFactsStream
  ensure (latestSnap.observedModel == some "gpt-syn-latest"
      && latestSnap.finishReason == some "stop"
      && latestSnap.done && latestSnap.eventCount == 4
      && latestSnap.jsonEventCount == 3
      && classifyCleanEnd latestSnap == .success)
    s!"latest model/finish: snapshot {repr latestSnap}"

  -- 9. Tool-call merging, ordering, first non-empty id/name wins, non-string content ignored.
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
  let (multiSnap, multiContent) := observeRun StreamLimits.default [multiToolStream.toUTF8]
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
  let (_, callOrderContent) := observeRun StreamLimits.default [callOrderStream.toUTF8]
  let expectedOrder : List AccumulatedToolCall := [
    { choiceIndex := 0, callIndex := 0, id := "call-syn-one", name := "fn_one",
      arguments := "1" },
    { choiceIndex := 0, callIndex := 1, id := "call-syn-two", name := "fn_two",
      arguments := "2" }
  ]
  ensure (callOrderContent.toolCalls == expectedOrder)
    s!"tool call ordering: {repr callOrderContent.toolCalls}"

  -- 10. DeepSeek observer control on the same fixtures keeps its prior values.
  let dsFinalSnap := observeDeepSeek [finalUsageBytes]
  ensure (dsFinalSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsFinalSnap == .success
      && dsFinalSnap.eventCount == 4 && dsFinalSnap.jsonEventCount == 3
      && dsFinalSnap.invalidEventCount == 0 && dsFinalSnap.usageEventCount == 1
      && dsFinalSnap.trailingUsage && dsFinalSnap.breach == none
      && dsFinalSnap.usage.availability == .complete
      && dsFinalSnap.usage.input == .known 8
      && dsFinalSnap.usage.output == .known 4
      && dsFinalSnap.usage.totalReported == .known 12)
    s!"DeepSeek observer control on final usage fixture: {repr dsFinalSnap}"
  let dsTextToolSnap := observeDeepSeek [textToolBytes]
  ensure (dsTextToolSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsTextToolSnap == .success
      && dsTextToolSnap.eventCount == 7 && dsTextToolSnap.jsonEventCount == 6
      && dsTextToolSnap.usageEventCount == 1 && dsTextToolSnap.trailingUsage
      && dsTextToolSnap.usage.availability == .complete
      && dsTextToolSnap.usage.input == .known 11
      && dsTextToolSnap.usage.output == .known 7
      && dsTextToolSnap.usage.totalReported == .known 18)
    s!"DeepSeek observer control on text/tool fixture: {repr dsTextToolSnap}"
  let dsMissingSnap := observeDeepSeek [missingBytes]
  ensure (dsMissingSnap.done && dsMissingSnap.usage.availability == .unknown
      && dsMissingSnap.usageEventCount == 0)
    s!"DeepSeek observer control on missing fixture: {repr dsMissingSnap}"
  let dsZerosSnap := observeDeepSeek [zerosBytes]
  ensure (dsZerosSnap.done
      && dsZerosSnap.usage.availability == .complete
      && dsZerosSnap.usage.input == .known 0
      && dsZerosSnap.usage.output == .known 0
      && dsZerosSnap.usage.totalReported == .known 0)
    s!"DeepSeek observer control on zero fixture: {repr dsZerosSnap}"

  IO.println "C17a: PASS"
