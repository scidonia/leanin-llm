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

def readProviderFixtureBytes (root : System.FilePath) (group name : String) :
    IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / group / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def readProviderFixtureText (root : System.FilePath) (group name : String) : IO String := do
  let bytes ← readProviderFixtureBytes root group name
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
  -- 0. Count and substring-detector affirmative controls.
  ensure (Count.missing != Count.known 0)
    "count control: known zero and missing must be distinct"
  let probes : List (String × String) := [
    ("probe synthetic provider failure payload end", "synthetic provider failure payload"),
    ("probe synthetic type only marker end", "synthetic type only marker"),
    ("probe synthetic bounded code marker end", "synthetic bounded code marker"),
    ("probe synthetic_failure_code end", "synthetic_failure_code"),
    ("probe max_output_tokens end", "max_output_tokens"),
    ("probe \"usage\" end", "\"usage\""),
    ("probe \"cached_tokens\":4 end", "\"cached_tokens\":4"),
    ("probe \"cached_tokens\":0 end", "\"cached_tokens\":0"),
    ("probe \"reasoning_tokens\":0 end", "\"reasoning_tokens\":0"),
    ("probe [DONE] end", "[DONE]"),
    ("probe gpt-syn-late end", "gpt-syn-late"),
    ("probe not-json end", "not-json"),
    ("probe gpt-syn-first end", "gpt-syn-first"),
    ("probe gpt-syn-second end", "gpt-syn-second")
  ]
  for (hay, needle) in probes do
    ensure (containsSubstr hay needle)
      s!"detector control: known containing probe did not match {repr needle}"

  let root ← findRepoRoot (← IO.currentDir) 16
  let ttBytes ← readProviderFixtureBytes root "openai_responses" "stream_text_tool_deltas.sse"
  let ttText ← readProviderFixtureText root "openai_responses" "stream_text_tool_deltas.sse"
  let muBytes ← readProviderFixtureBytes root "openai_responses" "stream_missing_usage.sse"
  let muText ← readProviderFixtureText root "openai_responses" "stream_missing_usage.sse"
  let uzBytes ← readProviderFixtureBytes root "openai_responses" "stream_usage_zeros.sse"
  let uzText ← readProviderFixtureText root "openai_responses" "stream_usage_zeros.sse"
  let feBytes ← readProviderFixtureBytes root "openai_responses" "stream_failed_error.sse"
  let feText ← readProviderFixtureText root "openai_responses" "stream_failed_error.sse"
  let incBytes ← readProviderFixtureBytes root "openai_responses" "stream_incomplete.sse"
  let incText ← readProviderFixtureText root "openai_responses" "stream_incomplete.sse"
  let ntBytes ← readProviderFixtureBytes root "openai_responses" "stream_no_terminal.sse"
  let ntText ← readProviderFixtureText root "openai_responses" "stream_no_terminal.sse"
  let namedBytes ← readProviderFixtureBytes root "openai_responses" "stream_named_events.sse"
  let namedText ← readProviderFixtureText root "openai_responses" "stream_named_events.sse"
  let chatFinalBytes ← readProviderFixtureBytes root "openai_chat" "stream_final_usage.sse"
  let chatToolBytes ← readProviderFixtureBytes root "openai_chat" "stream_text_tool_deltas.sse"

  -- 1. Fixture corpus affirmative controls.
  ensure (containsSubstr ttText "gpt-syn-responses"
      && containsSubstr ttText "text ✓"
      && containsSubstr ttText "seed"
      && containsSubstr ttText "custom_tool_call"
      && containsSubstr ttText "\"usage\""
      && containsSubstr ttText "\"cached_tokens\":4")
    "stream_text_tool_deltas.sse: missing affirmative fixture token"
  ensure (containsSubstr muText "gpt-syn-responses" && !containsSubstr muText "\"usage\"")
    "stream_missing_usage.sse: missing model or unexpectedly contains usage"
  ensure (containsSubstr uzText "\"usage\""
      && containsSubstr uzText "\"cached_tokens\":0"
      && containsSubstr uzText "\"reasoning_tokens\":0")
    "stream_usage_zeros.sse: missing zero-usage fixture token"
  ensure (containsSubstr feText "synthetic provider failure payload"
      && containsSubstr feText "synthetic_failure_code")
    "stream_failed_error.sse: missing error fixture token"
  ensure (containsSubstr incText "incomplete" && containsSubstr incText "max_output_tokens")
    "stream_incomplete.sse: missing incomplete fixture token"
  ensure (containsSubstr ntText "no terminal")
    "stream_no_terminal.sse: missing no-terminal fixture token"
  ensure (containsSubstr namedText "gpt-syn-responses" && !containsSubstr namedText "[DONE]")
    "stream_named_events.sse: missing model or unexpectedly contains [DONE]"

  -- 2-3. Split invariance, accumulation, usage and terminal fixture facts.
  let (ttSnap, ttContent) := observeResponses StreamLimits.default [ttBytes]
  checkPartitionInvariance "stream_text_tool_deltas.sse" ttBytes ttSnap ttContent
  ensure (ttContent.text == "syn text ✓")
    s!"text tool fixture: text {repr ttContent.text}"
  ensure (ttContent.toolCalls == expectedTextToolCalls)
    s!"text tool fixture: toolCalls {repr ttContent.toolCalls}"
  ensure (ttSnap.observedModel == some "gpt-syn-responses"
      && ttSnap.finishReason == some "completed"
      && ttSnap.done && ttSnap.trailingUsage)
    s!"text tool fixture: model/finish/terminal {repr ttSnap}"
  ensure (ttSnap.eventCount == 11 && ttSnap.jsonEventCount == 11
      && ttSnap.invalidEventCount == 0 && ttSnap.usageEventCount == 1)
    s!"text tool fixture: counts {repr ttSnap}"
  ensure (ttSnap.observedBytes == ttBytes.size && ttSnap.breach == none
      && !ttSnap.observationTruncated && !ttSnap.pendingEventAtEnd
      && !ttSnap.sawErrorEvent && ttSnap.errorEventType == none
      && ttSnap.errorEventCode == none)
    s!"text tool fixture: limit/error facts {repr ttSnap}"
  ensure (ttSnap.usage.availability == .complete
      && ttSnap.usage.input == .known 13
      && ttSnap.usage.output == .known 9
      && ttSnap.usage.totalReported == .known 22
      && ttSnap.usage.cacheRead == .known 4
      && ttSnap.usage.cacheWrite == .missing
      && ttSnap.usage.reasoning == .known 3
      && ttSnap.usage.nativeExtras == []
      && ttSnap.usage.derivedTotal == .known 22)
    s!"text tool fixture: usage {repr ttSnap.usage}"
  ensure (classifyCleanEnd ttSnap == .success)
    s!"text tool fixture: outcome {repr (classifyCleanEnd ttSnap)}"

  let (muSnap, muContent) := observeResponses StreamLimits.default [muBytes]
  checkPartitionInvariance "stream_missing_usage.sse" muBytes muSnap muContent
  ensure (muContent.text == "no counts" && muContent.toolCalls == [])
    s!"missing usage fixture: content {repr muContent}"
  ensure (muSnap.observedModel == some "gpt-syn-responses"
      && muSnap.finishReason == some "completed"
      && muSnap.done && !muSnap.trailingUsage)
    s!"missing usage fixture: terminal/facts {repr muSnap}"
  ensure (muSnap.eventCount == 3 && muSnap.jsonEventCount == 3
      && muSnap.invalidEventCount == 0 && muSnap.usageEventCount == 0)
    s!"missing usage fixture: counts {repr muSnap}"
  ensure (muSnap.observedBytes == muBytes.size && muSnap.breach == none
      && !muSnap.observationTruncated && !muSnap.pendingEventAtEnd
      && !muSnap.sawErrorEvent && muSnap.errorEventType == none
      && muSnap.errorEventCode == none)
    s!"missing usage fixture: limit/error facts {repr muSnap}"
  ensure (muSnap.usage.availability == .unknown
      && muSnap.usage.input == .missing
      && muSnap.usage.output == .missing
      && muSnap.usage.totalReported == .missing
      && muSnap.usage.cacheRead == .missing
      && muSnap.usage.cacheWrite == .missing
      && muSnap.usage.reasoning == .missing
      && muSnap.usage.nativeExtras == []
      && muSnap.usage.derivedTotal == .missing)
    s!"missing usage fixture: usage {repr muSnap.usage}"
  ensure (classifyCleanEnd muSnap == .success)
    s!"missing usage fixture: outcome {repr (classifyCleanEnd muSnap)}"

  let (uzSnap, uzContent) := observeResponses StreamLimits.default [uzBytes]
  checkPartitionInvariance "stream_usage_zeros.sse" uzBytes uzSnap uzContent
  ensure (uzContent.text == "zero counts" && uzContent.toolCalls == [])
    s!"zero usage fixture: content {repr uzContent}"
  ensure (uzSnap.observedModel == some "gpt-syn-responses"
      && uzSnap.finishReason == some "completed"
      && uzSnap.done && uzSnap.trailingUsage)
    s!"zero usage fixture: terminal/facts {repr uzSnap}"
  ensure (uzSnap.eventCount == 3 && uzSnap.jsonEventCount == 3
      && uzSnap.invalidEventCount == 0 && uzSnap.usageEventCount == 1)
    s!"zero usage fixture: counts {repr uzSnap}"
  ensure (uzSnap.observedBytes == uzBytes.size && uzSnap.breach == none
      && !uzSnap.observationTruncated && !uzSnap.pendingEventAtEnd
      && !uzSnap.sawErrorEvent && uzSnap.errorEventType == none
      && uzSnap.errorEventCode == none)
    s!"zero usage fixture: limit/error facts {repr uzSnap}"
  ensure (uzSnap.usage.availability == .complete
      && uzSnap.usage.input == .known 0
      && uzSnap.usage.output == .known 0
      && uzSnap.usage.totalReported == .known 0
      && uzSnap.usage.cacheRead == .known 0
      && uzSnap.usage.cacheWrite == .missing
      && uzSnap.usage.reasoning == .known 0
      && uzSnap.usage.nativeExtras == []
      && uzSnap.usage.input != .missing
      && uzSnap.usage.output != .missing
      && uzSnap.usage.totalReported != .missing
      && uzSnap.usage.cacheRead != .missing
      && uzSnap.usage.reasoning != .missing
      && uzSnap.usage.derivedTotal == .known 0)
    s!"zero usage fixture: usage {repr uzSnap.usage}"
  ensure (classifyCleanEnd uzSnap == .success)
    s!"zero usage fixture: outcome {repr (classifyCleanEnd uzSnap)}"

  let (feSnap, feContent) := observeResponses StreamLimits.default [feBytes]
  checkPartitionInvariance "stream_failed_error.sse" feBytes feSnap feContent
  ensure (feContent.text == "partial before failure" && feContent.toolCalls == [])
    s!"failed error fixture: content {repr feContent}"
  ensure (feSnap.observedModel == some "gpt-syn-responses"
      && feSnap.finishReason == some "failed"
      && !feSnap.done && !feSnap.trailingUsage
      && feSnap.sawErrorEvent
      && feSnap.errorEventType == some "server_error"
      && feSnap.errorEventCode == some "synthetic_failure_code")
    s!"failed error fixture: facts {repr feSnap}"
  ensure (feSnap.eventCount == 4 && feSnap.jsonEventCount == 4
      && feSnap.invalidEventCount == 0 && feSnap.usageEventCount == 0)
    s!"failed error fixture: counts {repr feSnap}"
  ensure (feSnap.observedBytes == feBytes.size && feSnap.breach == none
      && !feSnap.observationTruncated && !feSnap.pendingEventAtEnd)
    s!"failed error fixture: limit facts {repr feSnap}"
  ensure (feSnap.usage.availability == .unknown
      && feSnap.usage.input == .missing
      && feSnap.usage.output == .missing
      && feSnap.usage.totalReported == .missing
      && feSnap.usage.cacheRead == .missing
      && feSnap.usage.cacheWrite == .missing
      && feSnap.usage.reasoning == .missing
      && feSnap.usage.nativeExtras == []
      && feSnap.usage.derivedTotal == .missing)
    s!"failed error fixture: usage {repr feSnap.usage}"
  ensure (!containsSubstr (reprStr feSnap) "synthetic provider failure payload")
    "failed error fixture: snapshot rendering exposed provider message"
  ensure (classifyCleanEnd feSnap == .providerError none (some "synthetic_failure_code")
      && classifyCleanEnd feSnap != .success)
    s!"failed error fixture: outcome {repr (classifyCleanEnd feSnap)}"

  let (incSnap, incContent) := observeResponses StreamLimits.default [incBytes]
  checkPartitionInvariance "stream_incomplete.sse" incBytes incSnap incContent
  ensure (incContent.text == "incomplete text" && incContent.toolCalls == [])
    s!"incomplete fixture: content {repr incContent}"
  ensure (incSnap.observedModel == some "gpt-syn-responses"
      && incSnap.finishReason == some "incomplete"
      && !incSnap.done && !incSnap.sawErrorEvent
      && incSnap.errorEventType == none && incSnap.errorEventCode == none
      && incSnap.trailingUsage)
    s!"incomplete fixture: facts {repr incSnap}"
  ensure (incSnap.eventCount == 3 && incSnap.jsonEventCount == 3
      && incSnap.invalidEventCount == 0 && incSnap.usageEventCount == 1)
    s!"incomplete fixture: counts {repr incSnap}"
  ensure (incSnap.observedBytes == incBytes.size && incSnap.breach == none
      && !incSnap.observationTruncated && !incSnap.pendingEventAtEnd)
    s!"incomplete fixture: limit facts {repr incSnap}"
  ensure (incSnap.usage.availability == .partial
      && incSnap.usage.input == .known 5
      && incSnap.usage.output == .known 2
      && incSnap.usage.totalReported == .known 7
      && incSnap.usage.cacheRead == .missing
      && incSnap.usage.cacheWrite == .missing
      && incSnap.usage.reasoning == .missing
      && incSnap.usage.nativeExtras == []
      && incSnap.usage.derivedTotal == .known 7)
    s!"incomplete fixture: usage {repr incSnap.usage}"
  ensure (classifyCleanEnd incSnap == .truncated && classifyCleanEnd incSnap != .success)
    s!"incomplete fixture: outcome {repr (classifyCleanEnd incSnap)}"

  let (ntSnap, ntContent) := observeResponses StreamLimits.default [ntBytes]
  checkPartitionInvariance "stream_no_terminal.sse" ntBytes ntSnap ntContent
  ensure (ntContent.text == "no terminal" && ntContent.toolCalls == [])
    s!"no terminal fixture: content {repr ntContent}"
  ensure (ntSnap.observedModel == some "gpt-syn-responses"
      && ntSnap.finishReason == some "in_progress"
      && !ntSnap.done && !ntSnap.trailingUsage
      && !ntSnap.sawErrorEvent && ntSnap.errorEventType == none
      && ntSnap.errorEventCode == none)
    s!"no terminal fixture: facts {repr ntSnap}"
  ensure (ntSnap.eventCount == 3 && ntSnap.jsonEventCount == 3
      && ntSnap.invalidEventCount == 0 && ntSnap.usageEventCount == 0)
    s!"no terminal fixture: counts {repr ntSnap}"
  ensure (ntSnap.observedBytes == ntBytes.size && ntSnap.breach == none
      && !ntSnap.observationTruncated && !ntSnap.pendingEventAtEnd)
    s!"no terminal fixture: limit facts {repr ntSnap}"
  ensure (ntSnap.usage.availability == .unknown
      && ntSnap.usage.input == .missing
      && ntSnap.usage.output == .missing
      && ntSnap.usage.totalReported == .missing
      && ntSnap.usage.cacheRead == .missing
      && ntSnap.usage.cacheWrite == .missing
      && ntSnap.usage.reasoning == .missing
      && ntSnap.usage.nativeExtras == []
      && ntSnap.usage.derivedTotal == .missing)
    s!"no terminal fixture: usage {repr ntSnap.usage}"
  ensure (classifyCleanEnd ntSnap == .truncated && classifyCleanEnd ntSnap != .success)
    s!"no terminal fixture: outcome {repr (classifyCleanEnd ntSnap)}"

  let (namedSnap, namedContent) := observeResponses StreamLimits.default [namedBytes]
  checkPartitionInvariance "stream_named_events.sse" namedBytes namedSnap namedContent
  ensure (namedContent.text == "syn-or-ok" && namedContent.toolCalls == [])
    s!"named events fixture: content {repr namedContent}"
  ensure (namedSnap.eventCount == 4 && namedSnap.jsonEventCount == 4
      && namedSnap.invalidEventCount == 0 && namedSnap.usageEventCount == 3)
    s!"named events fixture: counts {repr namedSnap}"
  ensure (namedSnap.observedModel == some "gpt-syn-responses"
      && namedSnap.finishReason == some "completed"
      && namedSnap.done && namedSnap.trailingUsage)
    s!"named events fixture: facts {repr namedSnap}"
  ensure (namedSnap.observedBytes == namedBytes.size && namedSnap.breach == none
      && !namedSnap.observationTruncated && !namedSnap.pendingEventAtEnd
      && !namedSnap.sawErrorEvent && namedSnap.errorEventType == none
      && namedSnap.errorEventCode == none)
    s!"named events fixture: limit/error facts {repr namedSnap}"
  ensure (namedSnap.usage.availability == .complete
      && namedSnap.usage.input == .known 12
      && namedSnap.usage.output == .known 8
      && namedSnap.usage.totalReported == .missing
      && namedSnap.usage.cacheRead == .missing
      && namedSnap.usage.cacheWrite == .missing
      && namedSnap.usage.reasoning == .missing
      && namedSnap.usage.nativeExtras == []
      && namedSnap.usage.derivedTotal == .known 20)
    s!"named events fixture: usage {repr namedSnap.usage}"
  ensure (classifyCleanEnd namedSnap == .success)
    s!"named events fixture: outcome {repr (classifyCleanEnd namedSnap)}"

  -- 4. Named-event authority and payload/type independence.
  let authorityData :=
    "{\"type\":\"response.completed\",\"model\":\"gpt-syn-authority\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2}}"
  let authorityCompleted := "event: response.completed\ndata: " ++ authorityData ++ "\n\n"
  let authorityCreated := "event: response.created\ndata: " ++ authorityData ++ "\n\n"
  let (authDoneSnap, authDoneContent) ←
    observeInline "named-event authority completed" authorityCompleted
  let (authCreatedSnap, authCreatedContent) ←
    observeInline "named-event authority created" authorityCreated
  ensure (authDoneContent.text == "" && authDoneContent.toolCalls == []
      && authCreatedContent.text == "" && authCreatedContent.toolCalls == [])
    "named-event authority: unexpected content"
  ensure (authDoneSnap.done && authDoneSnap.usage.availability == .complete
      && classifyCleanEnd authDoneSnap == .success)
    s!"named-event authority completed: snapshot {repr authDoneSnap}"
  ensure (!authCreatedSnap.done && authCreatedSnap.usage.availability == .partial
      && classifyCleanEnd authCreatedSnap == .truncated
      && classifyCleanEnd authCreatedSnap != .success)
    s!"named-event authority created: snapshot {repr authCreatedSnap}"
  ensure (authDoneSnap.observedModel == some "gpt-syn-authority"
      && authCreatedSnap.observedModel == some "gpt-syn-authority"
      && authDoneSnap.finishReason == some "completed"
      && authCreatedSnap.finishReason == some "completed"
      && authDoneSnap.usage.input == .known 1
      && authCreatedSnap.usage.input == .known 1
      && authDoneSnap.usage.output == .known 1
      && authCreatedSnap.usage.output == .known 1
      && authDoneSnap.usage.totalReported == .known 2
      && authCreatedSnap.usage.totalReported == .known 2
      && authDoneSnap.usage.derivedTotal == .known 2
      && authCreatedSnap.usage.derivedTotal == .known 2)
    s!"named-event authority: generic facts differ {repr authDoneSnap} {repr authCreatedSnap}"
  ensure (authDoneSnap.eventCount == 1 && authDoneSnap.jsonEventCount == 1
      && authDoneSnap.invalidEventCount == 0 && authDoneSnap.usageEventCount == 1
      && authCreatedSnap.eventCount == 1 && authCreatedSnap.jsonEventCount == 1
      && authCreatedSnap.invalidEventCount == 0 && authCreatedSnap.usageEventCount == 1)
    s!"named-event authority: counts {repr authDoneSnap} {repr authCreatedSnap}"

  let customEventStream :=
    "event: custom.event\ndata: {\"delta\":\"ignored\",\"response\":{\"model\":\"gpt-syn-unknown\"}}\n\n"
  let (customSnap, customContent) ← observeInline "custom event" customEventStream
  ensure (customContent.text == "" && customContent.toolCalls == [])
    s!"custom event: content {repr customContent}"
  ensure (customSnap.observedModel == some "gpt-syn-unknown"
      && !customSnap.done && customSnap.eventCount == 1
      && customSnap.jsonEventCount == 1 && customSnap.invalidEventCount == 0
      && classifyCleanEnd customSnap == .truncated)
    s!"custom event: snapshot {repr customSnap}"

  let flatPayloadStream :=
    "event: response.completed\ndata: {\"model\":\"gpt-syn-flat\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":2,\"total_tokens\":3}}\n\n"
  let (flatSnap, _) ← observeInline "flat payload control" flatPayloadStream
  ensure (flatSnap.done && flatSnap.observedModel == some "gpt-syn-flat"
      && flatSnap.finishReason == some "completed"
      && flatSnap.usage.availability == .complete
      && flatSnap.usage.input == .known 1
      && flatSnap.usage.output == .known 2
      && flatSnap.usage.totalReported == .known 3
      && flatSnap.usage.derivedTotal == .known 3
      && classifyCleanEnd flatSnap == .success)
    s!"flat payload control: snapshot {repr flatSnap}"

  -- 5. Terminal status handling on response.completed.
  let lateDeltaEvent :=
    "event: response.output_text.delta\ndata: {\"response\":{\"model\":\"gpt-syn-late\"},\"delta\":\"late\",\"usage\":{\"input_tokens\":99,\"output_tokens\":99,\"total_tokens\":198}}\n\n"
  let completedFailed :=
    "event: response.completed\ndata: {\"response\":{\"status\":\"failed\"}}\n\n"
  let (failedStatusSnap, _) ←
    observeInline "completed with failed status" completedFailed
  ensure (!failedStatusSnap.done && failedStatusSnap.sawErrorEvent
      && failedStatusSnap.errorEventCode == none
      && failedStatusSnap.errorEventType == none
      && failedStatusSnap.observedBytes == completedFailed.toUTF8.size
      && classifyCleanEnd failedStatusSnap == .providerError none none
      && classifyCleanEnd failedStatusSnap != .success)
    s!"completed failed status: snapshot {repr failedStatusSnap}"
  let (failedStatusLateSnap, _) ←
    observeInline "completed failed status with late bytes" (completedFailed ++ lateDeltaEvent)
  ensure (failedStatusLateSnap == failedStatusSnap)
    s!"completed failed status: late bytes altered snapshot {repr failedStatusLateSnap}"
  let completedIncomplete :=
    "event: response.completed\ndata: {\"response\":{\"status\":\"incomplete\"}}\n\n"
  let (completedIncompleteSnap, _) ←
    observeInline "completed with incomplete status" completedIncomplete
  ensure (!completedIncompleteSnap.done && !completedIncompleteSnap.sawErrorEvent
      && classifyCleanEnd completedIncompleteSnap == .truncated
      && classifyCleanEnd completedIncompleteSnap != .success)
    s!"completed incomplete status: snapshot {repr completedIncompleteSnap}"

  -- 6. Error events, bounded fields and no payload/message retention.
  let errorEventStream :=
    "event: error\ndata: {\"error\":{\"type\":\"syn_error_type\",\"code\":\"syn_error_code\",\"message\":\"synthetic provider failure payload\"}}\n\n"
  ensure (containsSubstr errorEventStream "synthetic provider failure payload")
    "error event control: raw stream lacks provider message marker"
  let (errorEventSnap, _) ← observeInline "error event" errorEventStream
  ensure (errorEventSnap.sawErrorEvent
      && errorEventSnap.errorEventType == some "syn_error_type"
      && errorEventSnap.errorEventCode == some "syn_error_code"
      && !errorEventSnap.done
      && errorEventSnap.eventCount == 1 && errorEventSnap.jsonEventCount == 1
      && errorEventSnap.invalidEventCount == 0
      && classifyCleanEnd errorEventSnap
        == .providerError none (some "syn_error_code"))
    s!"error event: snapshot {repr errorEventSnap}"
  ensure (!containsSubstr (reprStr errorEventSnap) "synthetic provider failure payload")
    "error event: snapshot rendering exposed provider message"

  let typeOnlyStream :=
    "event: error\ndata: {\"error\":{\"type\":\"syn_type_only\",\"message\":\"synthetic type only marker\"}}\n\n"
  ensure (containsSubstr typeOnlyStream "synthetic type only marker")
    "type-only error control: raw stream lacks message marker"
  let (typeOnlySnap, _) ← observeInline "type only error" typeOnlyStream
  ensure (typeOnlySnap.errorEventCode == none
      && typeOnlySnap.errorEventType == some "syn_type_only"
      && classifyCleanEnd typeOnlySnap == .providerError none (some "syn_type_only"))
    s!"type only error: snapshot {repr typeOnlySnap}"
  ensure (!containsSubstr (reprStr typeOnlySnap) "synthetic type only marker")
    "type only error: snapshot rendering exposed provider message"

  let failedNoErrorStream :=
    "event: response.failed\ndata: {\"response\":{\"status\":\"failed\"}}\n\n"
  let (failedNoErrorSnap, _) ←
    observeInline "failed without error object" failedNoErrorStream
  ensure (failedNoErrorSnap.sawErrorEvent
      && failedNoErrorSnap.errorEventType == none
      && failedNoErrorSnap.errorEventCode == none
      && !failedNoErrorSnap.done
      && classifyCleanEnd failedNoErrorSnap == .providerError none none)
    s!"failed without error object: snapshot {repr failedNoErrorSnap}"

  let longCode := String.ofList (List.replicate 300 'c')
  let boundedCode := String.ofList (List.replicate 256 'c')
  let boundedCodeStream :=
    "event: error\ndata: {\"error\":{\"code\":\"" ++ longCode ++
    "\",\"message\":\"synthetic bounded code marker\"}}\n\n"
  ensure (containsSubstr boundedCodeStream longCode
      && containsSubstr boundedCodeStream "synthetic bounded code marker")
    "bounded code control: raw stream lacks long code or message marker"
  let (boundedSnap, _) ← observeInline "bounded error code" boundedCodeStream
  ensure (boundedSnap.errorEventCode == some boundedCode
      && classifyCleanEnd boundedSnap
        == .providerError none (some boundedCode))
    s!"bounded error code: snapshot {repr boundedSnap}"
  ensure (!containsSubstr (reprStr boundedSnap) "synthetic bounded code marker")
    "bounded error code: snapshot rendering exposed provider message"

  -- 7. [DONE] and bytes after terminal.
  let doneControlStream := "data: [DONE]\n\n"
  let doneControlBytes := doneControlStream.toUTF8
  let (doneControlSnap, doneControlContent) ←
    observeInline "responses [DONE] control" doneControlStream
  ensure (doneControlSnap.eventCount == 1 && doneControlSnap.jsonEventCount == 0
      && doneControlSnap.invalidEventCount == 1 && !doneControlSnap.done
      && !doneControlSnap.sawErrorEvent
      && doneControlContent.text == "" && doneControlContent.toolCalls == []
      && doneControlSnap.usage.availability == .unknown
      && !doneControlSnap.pendingEventAtEnd
      && doneControlSnap.observedBytes == doneControlBytes.size
      && classifyCleanEnd doneControlSnap == .malformedStream
      && classifyCleanEnd doneControlSnap != .success
      && classifyCleanEnd doneControlSnap != .truncated)
    s!"responses [DONE] control: snapshot {repr doneControlSnap}"
  let dsDoneSnap := observeDeepSeek [doneControlBytes]
  ensure (dsDoneSnap.done && Llm.DeepSeek.classifyCleanEnd dsDoneSnap == .success
      && dsDoneSnap.eventCount == 1 && dsDoneSnap.jsonEventCount == 0
      && dsDoneSnap.invalidEventCount == 0
      && dsDoneSnap.usage.availability == .unknown)
    s!"DeepSeek [DONE] control: snapshot {repr dsDoneSnap}"

  let terminalPrefix :=
    "event: response.completed\ndata: {\"response\":{\"model\":\"gpt-syn-terminal\",\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1,\"total_tokens\":3}}}\n\n"
  let terminalPrefixBytes := terminalPrefix.toUTF8
  let (prefixSnap, prefixContent) := observeResponses StreamLimits.default [terminalPrefixBytes]
  checkPartitionInvariance "terminal prefix" terminalPrefixBytes prefixSnap prefixContent
  let afterTerminalStream := terminalPrefix ++ lateDeltaEvent
  ensure (containsSubstr afterTerminalStream "gpt-syn-late"
      && containsSubstr afterTerminalStream "\"delta\":\"late\""
      && containsSubstr afterTerminalStream "\"total_tokens\":198")
    "bytes after terminal control: raw stream lacks late marker spellings"
  let afterTerminalBytes := afterTerminalStream.toUTF8
  let savedAfterTerminalBytes := afterTerminalBytes
  let (afterSnap, afterContent) :=
    observeResponses StreamLimits.default [afterTerminalBytes]
  ensure (afterTerminalBytes == savedAfterTerminalBytes)
    "bytes after terminal: native input ByteArray was mutated"
  checkPartitionInvariance "bytes after terminal" afterTerminalBytes afterSnap afterContent
  ensure (afterSnap == prefixSnap)
    s!"bytes after terminal: snapshot differs from terminal prefix {repr afterSnap}"
  ensure (afterContent == ({ text := "", toolCalls := [] } : ResponseStreamContent))
    s!"bytes after terminal: content {repr afterContent}"
  ensure (afterSnap.eventCount == 1 && afterSnap.jsonEventCount == 1
      && afterSnap.usageEventCount == 1
      && afterSnap.observedModel == some "gpt-syn-terminal"
      && afterSnap.usage.availability == .complete
      && afterSnap.usage.input == .known 2
      && afterSnap.usage.output == .known 1
      && afterSnap.usage.totalReported == .known 3
      && afterSnap.usage.derivedTotal == .known 3
      && afterSnap.observedBytes == terminalPrefixBytes.size
      && classifyCleanEnd afterSnap == .success)
    s!"bytes after terminal: snapshot facts {repr afterSnap}"
  ensure (!containsSubstr (reprStr afterSnap) "gpt-syn-late"
      && !containsSubstr (reprStr afterSnap) "198"
      && !containsSubstr afterContent.text "late"
      && !containsSubstr (reprStr (classifyCleanEnd afterSnap)) "gpt-syn-late")
    "bytes after terminal: late facts entered snapshot or content"

  -- 8. Tool item merge and ordering on inline reverse-order stream.
  let reverseToolStream :=
    "event: response.output_item.added\ndata: {\"output_index\":1,\"item\":{\"id\":\"ct_syn_b\",\"type\":\"tool_call\",\"call_id\":\"call-syn-b\",\"name\":\"syn_b\",\"arguments\":\"B\"}}\n\n" ++
    "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"id\":\"fc_syn_a\",\"type\":\"function_call\",\"call_id\":\"call-syn-a\",\"name\":\"syn_a\",\"arguments\":\"A\"}}\n\n" ++
    "event: response.function_call_arguments.delta\ndata: {\"item_id\":\"fc_syn_a\",\"delta\":\"1\"}\n\n" ++
    "event: response.tool_call_arguments.delta\ndata: {\"output_index\":1,\"item_id\":\"ct_syn_b\",\"delta\":\"2\"}\n\n" ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (reverseSnap, reverseContent) ←
    observeInline "reverse tool merge" reverseToolStream
  let expectedReverseCalls : List AccumulatedResponseToolCall := [
    { outputIndex := 0, itemId := "fc_syn_a", itemType := "function_call",
      callId := "call-syn-a", name := "syn_a", arguments := "A1" },
    { outputIndex := 1, itemId := "ct_syn_b", itemType := "tool_call",
      callId := "call-syn-b", name := "syn_b", arguments := "B2" }
  ]
  ensure (reverseContent.toolCalls == expectedReverseCalls)
    s!"reverse tool merge: toolCalls {repr reverseContent.toolCalls}"
  ensure (reverseContent.text == "" && reverseSnap.done
      && classifyCleanEnd reverseSnap == .success)
    s!"reverse tool merge: snapshot {repr reverseSnap}"

  -- 9. Line-ending and multi-byte UTF-8 split invariance.
  let lfStream :=
    "event: response.output_text.delta\ndata: {\"delta\":\"lf\"}\n\nevent: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (lfSnap, lfContent) ← observeInline "inline LF" lfStream
  ensure (lfContent.text == "lf" && lfSnap.done
      && lfSnap.observedBytes == lfStream.toUTF8.size
      && classifyCleanEnd lfSnap == .success)
    s!"inline LF: {repr lfContent} {repr lfSnap}"
  let crlfStream :=
    "event: response.output_text.delta\r\ndata: {\"delta\":\"crlf\"}\r\n\r\nevent: response.completed\r\ndata: {\"response\":{\"status\":\"completed\"}}\r\n\r\n"
  let (crlfSnap, crlfContent) ← observeInline "inline CRLF" crlfStream
  ensure (crlfContent.text == "crlf" && crlfSnap.done
      && crlfSnap.observedBytes == crlfStream.toUTF8.size - 1
      && classifyCleanEnd crlfSnap == .success)
    s!"inline CRLF: {repr crlfContent} {repr crlfSnap}"
  let crStream :=
    "event: response.output_text.delta\rdata: {\"delta\":\"cr\"}\r\revent: response.completed\rdata: {\"response\":{\"status\":\"completed\"}}\r\r"
  let (crSnap, crContent) ← observeInline "inline CR" crStream
  ensure (crContent.text == "cr" && crSnap.done
      && crSnap.observedBytes == crStream.toUTF8.size
      && classifyCleanEnd crSnap == .success)
    s!"inline CR: {repr crContent} {repr crSnap}"
  let utf8Stream :=
    "event: response.output_text.delta\ndata: {\"delta\":\"héllo ✓ 😀\"}\n\nevent: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (utf8Snap, utf8Content) ← observeInline "inline UTF-8" utf8Stream
  ensure (utf8Content.text == "héllo ✓ 😀" && utf8Snap.done
      && utf8Snap.observedBytes == utf8Stream.toUTF8.size
      && classifyCleanEnd utf8Snap == .success)
    s!"inline UTF-8: {repr utf8Content} {repr utf8Snap}"

  -- 10. Unchanged adjacent observer controls.
  let dsNamedSnap := observeDeepSeek [namedBytes]
  ensure (!dsNamedSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsNamedSnap == .truncated
      && dsNamedSnap.eventCount == 4 && dsNamedSnap.jsonEventCount == 4
      && dsNamedSnap.invalidEventCount == 0 && dsNamedSnap.usageEventCount == 3
      && dsNamedSnap.usage.availability == .partial
      && dsNamedSnap.breach == none && !dsNamedSnap.pendingEventAtEnd)
    s!"DeepSeek observer on named events fixture: {repr dsNamedSnap}"
  let dsChatFinalSnap := observeDeepSeek [chatFinalBytes]
  ensure (dsChatFinalSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsChatFinalSnap == .success
      && dsChatFinalSnap.eventCount == 4 && dsChatFinalSnap.jsonEventCount == 3
      && dsChatFinalSnap.invalidEventCount == 0 && dsChatFinalSnap.usageEventCount == 1
      && dsChatFinalSnap.usage.availability == .complete
      && dsChatFinalSnap.usage.input == .known 8
      && dsChatFinalSnap.usage.output == .known 4
      && dsChatFinalSnap.usage.totalReported == .known 12
      && dsChatFinalSnap.trailingUsage && dsChatFinalSnap.breach == none)
    s!"DeepSeek observer on chat final usage fixture: {repr dsChatFinalSnap}"

  let (chatFinalSnap, chatFinalContent) :=
    observeChat StreamLimits.default [chatFinalBytes]
  ensure (chatFinalContent.text == "syn-oc-ok" && chatFinalContent.toolCalls == []
      && chatFinalSnap.observedModel == some "gpt-syn-chat"
      && chatFinalSnap.finishReason == some "stop"
      && chatFinalSnap.done && chatFinalSnap.trailingUsage
      && chatFinalSnap.eventCount == 4 && chatFinalSnap.jsonEventCount == 3
      && chatFinalSnap.usageEventCount == 1
      && chatFinalSnap.usage.availability == .complete
      && chatFinalSnap.usage.input == .known 8
      && chatFinalSnap.usage.output == .known 4
      && chatFinalSnap.usage.totalReported == .known 12
      && chatFinalSnap.usage.derivedTotal == .known 12
      && Llm.OpenAI.classifyCleanEnd chatFinalSnap == .success)
    s!"OpenAI Chat observer on final usage fixture: {repr chatFinalContent} {repr chatFinalSnap}"

  let (chatToolSnap, chatToolContent) :=
    observeChat StreamLimits.default [chatToolBytes]
  let expectedChatToolCalls : List Llm.OpenAI.AccumulatedToolCall := [
    { choiceIndex := 0, callIndex := 0, id := "call-syn-tool-1", name := "syn_tool",
      arguments := "{\"arg\":\"part\"}" }
  ]
  ensure (chatToolContent.text == "syn text ✓"
      && chatToolContent.toolCalls == expectedChatToolCalls
      && chatToolSnap.observedModel == some "gpt-syn-chat"
      && chatToolSnap.finishReason == some "tool_calls"
      && chatToolSnap.done && chatToolSnap.trailingUsage
      && chatToolSnap.eventCount == 7 && chatToolSnap.jsonEventCount == 6
      && chatToolSnap.usageEventCount == 1
      && chatToolSnap.usage.availability == .complete
      && chatToolSnap.usage.input == .known 11
      && chatToolSnap.usage.output == .known 7
      && chatToolSnap.usage.totalReported == .known 18
      && chatToolSnap.usage.derivedTotal == .known 18
      && Llm.OpenAI.classifyCleanEnd chatToolSnap == .success)
    s!"OpenAI Chat observer on text/tool fixture: {repr chatToolContent} {repr chatToolSnap}"

  IO.println "C19a: PASS"
