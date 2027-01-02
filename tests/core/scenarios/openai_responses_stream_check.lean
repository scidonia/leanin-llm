import Llm

open Llm.Limits
open Llm.Usage
open Llm.Snapshot
open Llm.Lifecycle
open Llm.OpenAI.Responses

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
      (start / "tests" / "fixtures" / "providers" / "openai_responses") then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

def readFixtureBytes (root : System.FilePath) (group name : String) : IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / group / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def readFixtureText (root : System.FilePath) (group name : String) : IO String := do
  let bytes ← readFixtureBytes root group name
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def observeResponses (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot × ResponseStreamContent :=
  let rec go (state : ObserveState) (rest : List ByteArray) :
      ObserveSnapshot × ResponseStreamContent :=
    match rest with
    | [] => (observeEnd state, observeContent state)
    | chunk :: more => go (observeChunk limits state chunk) more
  go observeStart chunks

def observeResponsesProgress (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot × ResponseStreamContent :=
  let rec go (state : ObserveState) (rest : List ByteArray) :
      ObserveSnapshot × ResponseStreamContent :=
    match rest with
    | [] => (observeEnd state, observeContent state)
    | chunk :: more => go (observeChunkProgress limits state chunk).state more
  go observeStart chunks

def observeChat (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot × Llm.OpenAI.StreamContent :=
  let rec go (state : Llm.OpenAI.ObserveState) (rest : List ByteArray) :
      ObserveSnapshot × Llm.OpenAI.StreamContent :=
    match rest with
    | [] => (Llm.OpenAI.observeEnd state, Llm.OpenAI.observeContent state)
    | chunk :: more => go (Llm.OpenAI.observeChunk limits state chunk) more
  go Llm.OpenAI.observeStart chunks

def observeDeepSeek (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (state : Llm.DeepSeek.ObserveState) (rest : List ByteArray) : ObserveSnapshot :=
    match rest with
    | [] => Llm.DeepSeek.observeEnd state
    | chunk :: more => go (Llm.DeepSeek.observeChunk StreamLimits.default state chunk) more
  go Llm.DeepSeek.observeStart chunks

def checkPartitionInvariance (name : String) (bytes : ByteArray)
    (baseSnap : ObserveSnapshot) (baseContent : ResponseStreamContent) : IO Unit := do
  for chunks in partitionsOf bytes do
    let (snap, content) := observeResponses StreamLimits.default chunks
    ensure (snap == baseSnap)
      s!"{name}: observer snapshot differs across chunk partitions: {repr snap}"
    ensure (content == baseContent)
      s!"{name}: content differs across chunk partitions: {repr content}"

def observeInline (name : String) (text : String) :
    IO (ObserveSnapshot × ResponseStreamContent) := do
  let bytes := text.toUTF8
  let base := observeResponses StreamLimits.default [bytes]
  checkPartitionInvariance name bytes base.1 base.2
  pure base

def expectedTextToolCalls : List AccumulatedResponseToolCall := [
  { outputIndex := 0, itemId := "fc_syn_1", itemType := "function_call",
    callId := "call-syn-1", name := "syn_tool", arguments := "{\"arg\":\"part\"}" },
  { outputIndex := 1, itemId := "ct_syn_2", itemType := "custom_tool_call",
    callId := "call-syn-2", name := "syn_custom", arguments := "seedput" }
]

def main : IO Unit := do
  ensure (Count.missing != Count.known 0)
    "count control: known zero and missing must be distinct"
  ensure (containsSubstr "probe synthetic provider failure payload end"
      "synthetic provider failure payload"
      && containsSubstr "probe \"usage\" end" "\"usage\""
      && containsSubstr "probe [DONE] end" "[DONE]"
      && containsSubstr "probe not-json end" "not-json")
    "detector control: known containing probe did not match"

  let root ← findRepoRoot (← IO.currentDir) 16
  let ttBytes ← readFixtureBytes root "openai_responses" "stream_text_tool_deltas.sse"
  let ttText ← readFixtureText root "openai_responses" "stream_text_tool_deltas.sse"
  let muBytes ← readFixtureBytes root "openai_responses" "stream_missing_usage.sse"
  let muText ← readFixtureText root "openai_responses" "stream_missing_usage.sse"
  let uzBytes ← readFixtureBytes root "openai_responses" "stream_usage_zeros.sse"
  let uzText ← readFixtureText root "openai_responses" "stream_usage_zeros.sse"
  let feBytes ← readFixtureBytes root "openai_responses" "stream_failed_error.sse"
  let feText ← readFixtureText root "openai_responses" "stream_failed_error.sse"
  let incBytes ← readFixtureBytes root "openai_responses" "stream_incomplete.sse"
  let ntBytes ← readFixtureBytes root "openai_responses" "stream_no_terminal.sse"
  let ntText ← readFixtureText root "openai_responses" "stream_no_terminal.sse"
  let namedBytes ← readFixtureBytes root "openai_responses" "stream_named_events.sse"
  let chatFinalBytes ← readFixtureBytes root "openai_chat" "stream_final_usage.sse"
  let chatToolBytes ← readFixtureBytes root "openai_chat" "stream_text_tool_deltas.sse"

  ensure (containsSubstr ttText "gpt-syn-responses" && containsSubstr ttText "text ✓"
      && containsSubstr ttText "seed" && containsSubstr ttText "custom_tool_call"
      && containsSubstr ttText "\"usage\"" && containsSubstr ttText "\"cached_tokens\":4")
    "text/tool fixture: missing affirmative control token"
  ensure (containsSubstr muText "gpt-syn-responses" && !containsSubstr muText "\"usage\"")
    "missing usage fixture: missing model or unexpectedly contains usage"
  ensure (containsSubstr uzText "\"usage\"" && containsSubstr uzText "\"cached_tokens\":0"
      && containsSubstr uzText "\"reasoning_tokens\":0")
    "zero usage fixture: missing zero-usage token"
  ensure (containsSubstr feText "synthetic provider failure payload"
      && containsSubstr feText "synthetic_failure_code")
    "failed error fixture: missing error control token"
  ensure (containsSubstr ntText "no terminal")
    "no terminal fixture: missing text control token"

  -- Fixture observations and partition invariance.
  let (ttSnap, ttContent) := observeResponses StreamLimits.default [ttBytes]
  checkPartitionInvariance "stream_text_tool_deltas.sse" ttBytes ttSnap ttContent
  ensure (ttContent.text == "syn text ✓" && ttContent.toolCalls == expectedTextToolCalls)
    s!"text/tool fixture: content {repr ttContent}"
  ensure (ttSnap.done && ttSnap.trailingUsage
      && ttSnap.observedModel == some "gpt-syn-responses"
      && ttSnap.finishReason == some "completed"
      && ttSnap.eventCount == 11 && ttSnap.jsonEventCount == 11
      && ttSnap.invalidEventCount == 0 && ttSnap.usageEventCount == 1
      && ttSnap.observedBytes == ttBytes.size && ttSnap.breach == none
      && !ttSnap.observationTruncated && !ttSnap.pendingEventAtEnd
      && !ttSnap.sawErrorEvent
      && ttSnap.usage.availability == .complete
      && ttSnap.usage.input == .known 13
      && ttSnap.usage.output == .known 9
      && ttSnap.usage.totalReported == .known 22
      && ttSnap.usage.cacheRead == .known 4
      && ttSnap.usage.cacheWrite == .missing
      && ttSnap.usage.reasoning == .known 3
      && ttSnap.usage.nativeExtras == []
      && ttSnap.usage.derivedTotal == .known 22
      && classifyCleanEnd ttSnap == .success)
    s!"text/tool fixture: snapshot {repr ttSnap}"

  let (muSnap, muContent) := observeResponses StreamLimits.default [muBytes]
  checkPartitionInvariance "stream_missing_usage.sse" muBytes muSnap muContent
  ensure (muContent.text == "no counts" && muContent.toolCalls == [])
    s!"missing usage fixture: content {repr muContent}"
  ensure (muSnap.done && !muSnap.trailingUsage
      && muSnap.observedModel == some "gpt-syn-responses"
      && muSnap.finishReason == some "completed"
      && muSnap.eventCount == 3 && muSnap.jsonEventCount == 3
      && muSnap.invalidEventCount == 0 && muSnap.usageEventCount == 0
      && muSnap.observedBytes == muBytes.size && muSnap.breach == none
      && !muSnap.observationTruncated && !muSnap.pendingEventAtEnd
      && muSnap.usage.availability == .unknown
      && muSnap.usage.input == .missing && muSnap.usage.output == .missing
      && muSnap.usage.totalReported == .missing
      && muSnap.usage.cacheRead == .missing && muSnap.usage.cacheWrite == .missing
      && muSnap.usage.reasoning == .missing && muSnap.usage.nativeExtras == []
      && muSnap.usage.derivedTotal == .missing
      && classifyCleanEnd muSnap == .success)
    s!"missing usage fixture: snapshot {repr muSnap}"

  let (uzSnap, uzContent) := observeResponses StreamLimits.default [uzBytes]
  checkPartitionInvariance "stream_usage_zeros.sse" uzBytes uzSnap uzContent
  ensure (uzContent.text == "zero counts" && uzContent.toolCalls == []
      && uzSnap.done && uzSnap.trailingUsage
      && uzSnap.eventCount == 3 && uzSnap.jsonEventCount == 3
      && uzSnap.invalidEventCount == 0 && uzSnap.usageEventCount == 1
      && uzSnap.observedBytes == uzBytes.size && uzSnap.breach == none
      && uzSnap.usage.availability == .complete
      && uzSnap.usage.input == .known 0 && uzSnap.usage.output == .known 0
      && uzSnap.usage.totalReported == .known 0
      && uzSnap.usage.cacheRead == .known 0 && uzSnap.usage.cacheWrite == .missing
      && uzSnap.usage.reasoning == .known 0 && uzSnap.usage.nativeExtras == []
      && uzSnap.usage.input != .missing && uzSnap.usage.output != .missing
      && uzSnap.usage.derivedTotal == .known 0
      && classifyCleanEnd uzSnap == .success)
    s!"zero usage fixture: snapshot {repr uzSnap} {repr uzContent}"

  let (feSnap, feContent) := observeResponses StreamLimits.default [feBytes]
  checkPartitionInvariance "stream_failed_error.sse" feBytes feSnap feContent
  ensure (feContent.text == "partial before failure" && feContent.toolCalls == []
      && !feSnap.done && feSnap.sawErrorEvent
      && feSnap.observedModel == some "gpt-syn-responses"
      && feSnap.finishReason == some "failed"
      && feSnap.errorEventType == some "server_error"
      && feSnap.errorEventCode == some "synthetic_failure_code"
      && feSnap.eventCount == 4 && feSnap.jsonEventCount == 4
      && feSnap.invalidEventCount == 0 && feSnap.usageEventCount == 0
      && feSnap.observedBytes == feBytes.size && feSnap.breach == none
      && feSnap.usage.availability == .unknown
      && !containsSubstr (reprStr feSnap) "synthetic provider failure payload"
      && classifyCleanEnd feSnap == .providerError none (some "synthetic_failure_code")
      && classifyCleanEnd feSnap != .success)
    s!"failed error fixture: snapshot {repr feSnap}"

  let (incSnap, incContent) := observeResponses StreamLimits.default [incBytes]
  checkPartitionInvariance "stream_incomplete.sse" incBytes incSnap incContent
  ensure (incContent.text == "incomplete text"
      && !incSnap.done && !incSnap.sawErrorEvent && incSnap.trailingUsage
      && incSnap.observedModel == some "gpt-syn-responses"
      && incSnap.finishReason == some "incomplete"
      && incSnap.eventCount == 3 && incSnap.jsonEventCount == 3
      && incSnap.invalidEventCount == 0 && incSnap.usageEventCount == 1
      && incSnap.observedBytes == incBytes.size && incSnap.breach == none
      && incSnap.usage.availability == .partial
      && incSnap.usage.input == .known 5 && incSnap.usage.output == .known 2
      && incSnap.usage.totalReported == .known 7
      && incSnap.usage.derivedTotal == .known 7
      && classifyCleanEnd incSnap == .truncated
      && classifyCleanEnd incSnap != .success)
    s!"incomplete fixture: snapshot {repr incSnap}"

  let (ntSnap, ntContent) := observeResponses StreamLimits.default [ntBytes]
  checkPartitionInvariance "stream_no_terminal.sse" ntBytes ntSnap ntContent
  ensure (ntContent.text == "no terminal" && !ntSnap.done
      && !ntSnap.pendingEventAtEnd && ntSnap.invalidEventCount == 0
      && ntSnap.eventCount == 3 && ntSnap.jsonEventCount == 3
      && ntSnap.observedBytes == ntBytes.size && ntSnap.breach == none
      && ntSnap.observedModel == some "gpt-syn-responses"
      && ntSnap.finishReason == some "in_progress"
      && ntSnap.usage.availability == .unknown
      && classifyCleanEnd ntSnap == .truncated
      && classifyCleanEnd ntSnap != .success)
    s!"no terminal fixture: snapshot {repr ntSnap} {repr ntContent}"

  let (namedSnap, namedContent) := observeResponses StreamLimits.default [namedBytes]
  checkPartitionInvariance "stream_named_events.sse" namedBytes namedSnap namedContent
  ensure (namedContent.text == "syn-or-ok" && namedContent.toolCalls == []
      && namedSnap.eventCount == 4 && namedSnap.jsonEventCount == 4
      && namedSnap.invalidEventCount == 0 && namedSnap.usageEventCount == 3
      && namedSnap.done && namedSnap.trailingUsage
      && namedSnap.observedModel == some "gpt-syn-responses"
      && namedSnap.finishReason == some "completed"
      && namedSnap.observedBytes == namedBytes.size && namedSnap.breach == none
      && namedSnap.usage.availability == .complete
      && namedSnap.usage.input == .known 12 && namedSnap.usage.output == .known 8
      && namedSnap.usage.totalReported == .missing
      && namedSnap.usage.derivedTotal == .known 20
      && namedSnap.usage.cacheRead == .missing
      && namedSnap.usage.cacheWrite == .missing
      && namedSnap.usage.reasoning == .missing
      && namedSnap.usage.nativeExtras == []
      && classifyCleanEnd namedSnap == .success)
    s!"named events fixture: snapshot {repr namedSnap}"

  -- Named-event authority and bytes after terminal.
  let authorityData :=
    "{\"type\":\"response.completed\",\"model\":\"gpt-syn-authority\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2}}"
  let (authDoneSnap, _) ← observeInline "authority completed"
    ("event: response.completed\ndata: " ++ authorityData ++ "\n\n")
  let (authCreatedSnap, _) ← observeInline "authority created"
    ("event: response.created\ndata: " ++ authorityData ++ "\n\n")
  ensure (authDoneSnap.done && authDoneSnap.usage.availability == .complete
      && classifyCleanEnd authDoneSnap == .success
      && !authCreatedSnap.done
      && authCreatedSnap.usage.availability == .partial
      && classifyCleanEnd authCreatedSnap == .truncated
      && authDoneSnap.observedModel == some "gpt-syn-authority"
      && authCreatedSnap.observedModel == some "gpt-syn-authority"
      && authDoneSnap.eventCount == 1 && authCreatedSnap.eventCount == 1)
    s!"authority pair: {repr authDoneSnap} {repr authCreatedSnap}"

  let terminalPrefix :=
    "event: response.completed\ndata: {\"response\":{\"model\":\"gpt-syn-terminal\",\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1,\"total_tokens\":3}}}\n\n"
  let lateEvent :=
    "event: response.output_text.delta\ndata: {\"response\":{\"model\":\"gpt-syn-late\"},\"delta\":\"late\",\"usage\":{\"input_tokens\":99,\"output_tokens\":99,\"total_tokens\":198}}\n\n"
  let afterTerminalBytes := (terminalPrefix ++ lateEvent).toUTF8
  let savedAfterTerminal := afterTerminalBytes
  let (afterSnap, afterContent) :=
    observeResponses StreamLimits.default [afterTerminalBytes]
  ensure (afterTerminalBytes == savedAfterTerminal)
    "bytes after terminal: native input ByteArray was mutated"
  checkPartitionInvariance "bytes after terminal" afterTerminalBytes afterSnap afterContent
  let (prefixSnap, _) := observeResponses StreamLimits.default [terminalPrefix.toUTF8]
  ensure (afterSnap == prefixSnap
      && afterContent == ({ text := "", toolCalls := [] } : ResponseStreamContent)
      && afterSnap.observedBytes == terminalPrefix.toUTF8.size
      && !containsSubstr (reprStr afterSnap) "gpt-syn-late"
      && classifyCleanEnd afterSnap == .success)
    s!"bytes after terminal: {repr afterSnap} {repr afterContent}"

  -- Line-ending and multi-byte UTF-8 split invariance.
  let crlfStream :=
    "event: response.output_text.delta\r\ndata: {\"delta\":\"crlf\"}\r\n\r\nevent: response.completed\r\ndata: {\"response\":{\"status\":\"completed\"}}\r\n\r\n"
  let (crlfSnap, crlfContent) ← observeInline "inline CRLF" crlfStream
  ensure (crlfContent.text == "crlf" && crlfSnap.done
      && crlfSnap.observedBytes == crlfStream.toUTF8.size - 1
      && classifyCleanEnd crlfSnap == .success)
    s!"inline CRLF: {repr crlfContent} {repr crlfSnap}"
  let utf8Stream :=
    "event: response.output_text.delta\ndata: {\"delta\":\"héllo ✓ 😀\"}\n\nevent: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (utf8Snap, utf8Content) ← observeInline "inline UTF-8" utf8Stream
  ensure (utf8Content.text == "héllo ✓ 😀" && utf8Snap.done
      && utf8Snap.observedBytes == utf8Stream.toUTF8.size
      && classifyCleanEnd utf8Snap == .success)
    s!"inline UTF-8: {repr utf8Content} {repr utf8Snap}"

  -- Malformed, dangling and [DONE] handling.
  let malformedStream :=
    "event: response.output_text.delta\ndata: {\"response\":{\"model\":\"gpt-syn-responses\"},\"delta\":\"kept\"}\n\n" ++
    "event: response.output_text.delta\ndata: not-json\n\n" ++
    "event: response.output_text.delta\ndata: []\n\n" ++
    "event: response.output_text.delta\ndata: {\"model\":\"gpt-syn-first\",\"model\":\"gpt-syn-second\"}\n\n" ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (malformedSnap, malformedContent) ← observeInline "malformed stream" malformedStream
  ensure (malformedContent.text == "kept" && malformedSnap.eventCount == 5
      && malformedSnap.jsonEventCount == 2 && malformedSnap.invalidEventCount == 3
      && malformedSnap.done
      && malformedSnap.observedModel == some "gpt-syn-responses"
      && !containsSubstr (reprStr malformedSnap) "gpt-syn-first"
      && !containsSubstr (reprStr malformedSnap) "not-json"
      && classifyCleanEnd malformedSnap == .malformedStream
      && classifyCleanEnd malformedSnap != .success)
    s!"malformed stream: {repr malformedSnap} {repr malformedContent}"

  let danglingStream := "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}"
  let (danglingSnap, _) ← observeInline "dangling stream" danglingStream
  ensure (danglingSnap.pendingEventAtEnd && danglingSnap.eventCount == 0
      && !danglingSnap.done && danglingSnap.observedBytes == danglingStream.toUTF8.size
      && danglingSnap.breach == none
      && classifyCleanEnd danglingSnap == .truncated)
    s!"dangling stream: {repr danglingSnap}"

  let doneBytes := "data: [DONE]\n\n".toUTF8
  let (doneSnap, doneContent) ← observeInline "plain [DONE]" "data: [DONE]\n\n"
  ensure (doneSnap.eventCount == 1 && doneSnap.jsonEventCount == 0
      && doneSnap.invalidEventCount == 1 && !doneSnap.done
      && doneContent.text == "" && doneSnap.usage.availability == .unknown
      && doneSnap.observedBytes == doneBytes.size
      && classifyCleanEnd doneSnap == .malformedStream)
    s!"responses [DONE]: {repr doneSnap}"
  let dsDone := observeDeepSeek [doneBytes]
  ensure (dsDone.done && Llm.DeepSeek.classifyCleanEnd dsDone == .success
      && dsDone.eventCount == 1 && dsDone.jsonEventCount == 0
      && dsDone.invalidEventCount == 0)
    s!"DeepSeek [DONE]: {repr dsDone}"

  -- Hard pending-event limit and native-byte preservation.
  let pendingLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := 32 }
  let validBytes := "event: response.created\ndata: {}\n\n".toUTF8
  let savedValid := validBytes
  let p1 := observeChunkProgress pendingLimits observeStart validBytes
  let breachChunkText := "data: " ++ String.ofList (List.replicate 40 '7') ++ "\n\n"
  let breachBytes := breachChunkText.toUTF8
  let savedBreach := breachBytes
  let p2 := observeChunkProgress pendingLimits p1.state breachBytes
  ensure (validBytes == savedValid && breachBytes == savedBreach
      && p1.acceptedBytes == validBytes.size && p1.breach == none
      && p2.acceptedBytes == 32
      && p2.breach == some (LimitBreach.pendingEventBytes 33 32)
      && bytesOfList (breachBytes.toList.take 32)
        == ("data: " ++ String.ofList (List.replicate 26 '7')).toUTF8)
    "pending limit progress/prefix mismatch"
  let p2Snap := observeEnd p2.state
  ensure (p2Snap.breach == some (LimitBreach.pendingEventBytes 33 32)
      && p2Snap.observedBytes == validBytes.size + 32
      && p2Snap.eventCount == 1 && p2Snap.jsonEventCount == 1
      && !p2Snap.done && p2Snap.pendingEventAtEnd
      && classifyCleanEnd p2Snap
        == .limitBreach (LimitBreach.pendingEventBytes 33 32))
    s!"pending limit snapshot: {repr p2Snap}"
  ensure (p2Snap == observeEnd (observeChunk pendingLimits p1.state breachBytes)
      && observeContent p2.state
        == observeContent (observeChunk pendingLimits p1.state breachBytes))
    "pending progress differs from observeChunk"
  let follow := observeChunkProgress pendingLimits p2.state
    "event: response.completed\ndata: {}\n\n".toUTF8
  ensure (follow.acceptedBytes == 0 && observeEnd follow.state == p2Snap)
    "pending breach follow-up accepted bytes"

  -- Observation-only response budget and native-byte preservation.
  let baseEvent1 :=
    "event: response.created\ndata: {\"response\":{\"model\":\"gpt-syn-responses\",\"status\":\"in_progress\"}}\n\n"
  let baseEvent2 :=
    "event: response.output_text.delta\ndata: {\"delta\":\"visible\",\"response\":{\"usage\":{\"input_tokens\":3,\"output_tokens\":2,\"total_tokens\":5}}}\n\n"
  let base1Bytes := baseEvent1.toUTF8
  let base2Bytes := baseEvent2.toUTF8
  let truncLimit := base1Bytes.size + base2Bytes.size
  let truncLimits : StreamLimits :=
    { StreamLimits.default with maxResponseBytes := some truncLimit }
  let t1 := observeChunkProgress truncLimits observeStart base1Bytes
  let t2 := observeChunkProgress truncLimits t1.state base2Bytes
  let baseSnap := observeEnd t2.state
  ensure (t1.acceptedBytes == base1Bytes.size && t2.acceptedBytes == base2Bytes.size
      && !baseSnap.observationTruncated && baseSnap.observedBytes == truncLimit
      && baseSnap.eventCount == 2 && baseSnap.usage.availability == .partial
      && baseSnap.usage.input == .known 3)
    s!"response budget base: {repr baseSnap}"
  let lateContent :=
    "event: response.output_text.delta\ndata: {\"delta\":\"late\",\"response\":{\"model\":\"gpt-syn-late\",\"usage\":{\"input_tokens\":99,\"output_tokens\":99,\"total_tokens\":198}}}\n\n"
  let lateMalformed := "event: response.output_text.delta\ndata: not-json\n\n"
  let lateCompleted := "event: response.completed\ndata: not-json-completed\n\n"
  let lateBytes := (lateContent ++ lateMalformed ++ lateCompleted).toUTF8
  let savedLate := lateBytes
  let lateProgress := observeChunkProgress truncLimits t2.state lateBytes
  ensure (lateBytes == savedLate
      && lateProgress.acceptedBytes == lateBytes.size
      && lateProgress.breach == none)
    "response budget late chunk progress/native bytes"
  let truncSnap := observeEnd lateProgress.state
  ensure (truncSnap.observationTruncated && truncSnap.breach == none
      && truncSnap.observedBytes == truncLimit
      && truncSnap.done && truncSnap.eventCount == 2
      && truncSnap.jsonEventCount == 2 && truncSnap.invalidEventCount == 0
      && truncSnap.observedModel == some "gpt-syn-responses"
      && truncSnap.finishReason == some "in_progress"
      && truncSnap.usage.availability == .partial
      && truncSnap.usage.input == .known 3
      && truncSnap.usage.output == .known 2
      && truncSnap.usage.totalReported == .known 5
      && observeContent lateProgress.state
        == ({ text := "visible", toolCalls := [] } : ResponseStreamContent)
      && classifyCleanEnd truncSnap == .success)
    s!"response budget truncation: {repr truncSnap}"
  let lateNoTerminal := (lateContent ++ lateMalformed).toUTF8
  let truncEofProgress := observeChunkProgress truncLimits t2.state lateNoTerminal
  let truncEofSnap := observeEnd truncEofProgress.state
  ensure (truncEofSnap.observationTruncated && !truncEofSnap.done
      && !truncEofSnap.sawErrorEvent
      && classifyCleanEnd truncEofSnap == .truncated)
    s!"response budget no-terminal: {repr truncEofSnap}"

  -- Outcome ranking precedence and discrimination.
  let errorMalformedCompleted :=
    "event: response.output_text.delta\ndata: {\"error\":{\"code\":\"syn_error_wins\"}}\n\n" ++
    "event: response.output_text.delta\ndata: not-json\n\n" ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (errorSnap, _) ← observeInline "error beats malformed"
    errorMalformedCompleted
  ensure (classifyCleanEnd errorSnap == .providerError none (some "syn_error_wins"))
    s!"error ranking: {repr (classifyCleanEnd errorSnap)}"
  let (truncatedSnap, _) ← observeInline "empty stream" ""
  ensure (truncatedSnap.eventCount == 0 && truncatedSnap.observedBytes == 0
      && classifyCleanEnd truncatedSnap == .truncated)
    s!"empty stream: {repr truncatedSnap}"
  ensure (classifyCleanEnd errorSnap != classifyCleanEnd malformedSnap
      && classifyCleanEnd malformedSnap != classifyCleanEnd truncatedSnap
      && classifyCleanEnd truncSnap != classifyCleanEnd truncEofSnap
      && classifyCleanEnd p2Snap
        != .providerError none (some "syn_error_before_breach"))
    "outcome ranking discrimination control"

  -- Unchanged DeepSeek, OpenAI Chat and Responses finite controls.
  let dsNamed := observeDeepSeek [namedBytes]
  ensure (!dsNamed.done && Llm.DeepSeek.classifyCleanEnd dsNamed == .truncated
      && dsNamed.eventCount == 4 && dsNamed.jsonEventCount == 4
      && dsNamed.invalidEventCount == 0 && dsNamed.usageEventCount == 3
      && dsNamed.usage.availability == .partial && dsNamed.breach == none
      && !dsNamed.pendingEventAtEnd)
    s!"DeepSeek named events control: {repr dsNamed}"
  let dsChat := observeDeepSeek [chatFinalBytes]
  ensure (dsChat.done && Llm.DeepSeek.classifyCleanEnd dsChat == .success
      && dsChat.eventCount == 4 && dsChat.jsonEventCount == 3
      && dsChat.usage.availability == .complete
      && dsChat.usage.input == .known 8 && dsChat.usage.output == .known 4
      && dsChat.usage.totalReported == .known 12)
    s!"DeepSeek chat final control: {repr dsChat}"
  let (chatFinalSnap, chatFinalContent) :=
    observeChat StreamLimits.default [chatFinalBytes]
  ensure (chatFinalContent.text == "syn-oc-ok" && chatFinalContent.toolCalls == []
      && chatFinalSnap.done && chatFinalSnap.trailingUsage
      && chatFinalSnap.observedModel == some "gpt-syn-chat"
      && chatFinalSnap.finishReason == some "stop"
      && chatFinalSnap.eventCount == 4 && chatFinalSnap.jsonEventCount == 3
      && chatFinalSnap.usageEventCount == 1
      && chatFinalSnap.usage.availability == .complete
      && chatFinalSnap.usage.input == .known 8
      && chatFinalSnap.usage.output == .known 4
      && chatFinalSnap.usage.totalReported == .known 12
      && chatFinalSnap.usage.derivedTotal == .known 12
      && Llm.OpenAI.classifyCleanEnd chatFinalSnap == .success)
    s!"OpenAI Chat final control: {repr chatFinalSnap}"
  let (chatToolSnap, chatToolContent) :=
    observeChat StreamLimits.default [chatToolBytes]
  ensure (chatToolContent.text == "syn text ✓"
      && chatToolContent.toolCalls == [
        { choiceIndex := 0, callIndex := 0, id := "call-syn-tool-1",
          name := "syn_tool", arguments := "{\"arg\":\"part\"}" }
      ]
      && chatToolSnap.done && chatToolSnap.trailingUsage
      && chatToolSnap.observedModel == some "gpt-syn-chat"
      && chatToolSnap.finishReason == some "tool_calls"
      && chatToolSnap.eventCount == 7 && chatToolSnap.jsonEventCount == 6
      && chatToolSnap.usageEventCount == 1
      && chatToolSnap.usage.availability == .complete
      && chatToolSnap.usage.input == .known 11
      && chatToolSnap.usage.output == .known 7
      && chatToolSnap.usage.totalReported == .known 18
      && Llm.OpenAI.classifyCleanEnd chatToolSnap == .success)
    s!"OpenAI Chat text/tool control: {repr chatToolSnap}"

  let finiteBody :=
    "{\"model\":\"gpt-syn-responses\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[]}],\"usage\":{\"input_tokens\":5,\"output_tokens\":3,\"total_tokens\":8,\"input_tokens_details\":{\"cached_tokens\":2},\"output_tokens_details\":{\"reasoning_tokens\":1}}}"
  match parseFiniteSnapshot finiteBody.toUTF8 with
  | .error error =>
      throw <| IO.userError
        s!"finite parse failed: {error.code.wireName} param {repr error.param}"
  | .ok snap =>
      ensure (snap.done && snap.observedModel == some "gpt-syn-responses"
          && snap.finishReason == some "completed"
          && snap.usage.availability == .complete
          && snap.usage.input == .known 5 && snap.usage.output == .known 3
          && snap.usage.totalReported == .known 8
          && snap.usage.cacheRead == .known 2 && snap.usage.reasoning == .known 1
          && snap.usage.cacheWrite == .missing && snap.usage.nativeExtras == []
          && snap.eventCount == 0 && snap.jsonEventCount == 1
          && snap.invalidEventCount == 0
          && snap.observedBytes == finiteBody.toUTF8.size
          && snap.breach == none && !snap.sawErrorEvent)
        s!"finite parse control: {repr snap}"
      let finiteSuccess := classifyFinite 200 finiteBody.toUTF8
      ensure (finiteSuccess.outcome == .success && finiteSuccess.snapshot == snap)
        s!"finite classify success control: {repr finiteSuccess}"
  let finiteErrorMarker := "synthetic finite marker"
  let finiteErrorBody :=
    "{\"error\":{\"code\":\"syn_finite_code\",\"message\":\"" ++
    finiteErrorMarker ++ "\"}}"
  let finiteErrorResult := classifyFinite 200 finiteErrorBody.toUTF8
  ensure (finiteErrorResult.outcome == .providerError none (some "syn_finite_code")
      && !containsSubstr (reprStr finiteErrorResult.snapshot) finiteErrorMarker
      && finiteErrorResult.snapshot.eventCount == 0
      && finiteErrorResult.snapshot.jsonEventCount == 1)
    s!"finite error control: {repr finiteErrorResult}"

  IO.println "openai_responses_stream_check: PASS"
