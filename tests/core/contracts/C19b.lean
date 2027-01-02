import Llm

open Llm.Error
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

def observeResponses (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot × ResponseStreamContent :=
  let rec go (state : ObserveState) (rest : List ByteArray) :
      ObserveSnapshot × ResponseStreamContent :=
    match rest with
    | [] => (observeEnd state, observeContent state)
    | chunk :: more => go (observeChunk limits state chunk) more
  go observeStart chunks

def observeProgressStates (limits : StreamLimits) (name : String)
    (chunks : List ByteArray) : IO (ObserveSnapshot × ResponseStreamContent) := do
  let rec go (state : ObserveState) (rest : List ByteArray) : IO ObserveState := do
    match rest with
    | [] => pure state
    | chunk :: more =>
        let saved := chunk
        let progress := observeChunkProgress limits state chunk
        ensure (chunk == saved)
          s!"{name}: observeChunkProgress mutated the native input ByteArray"
        go progress.state more
  let finalState ← go observeStart chunks
  pure (observeEnd finalState, observeContent finalState)

def observeResponsesChecked (limits : StreamLimits) (name : String)
    (chunks : List ByteArray) : IO (ObserveSnapshot × ResponseStreamContent) := do
  let (snap, content) := observeResponses limits chunks
  let (progressSnap, progressContent) ← observeProgressStates limits name chunks
  ensure (progressSnap == snap)
    s!"{name}: observeChunkProgress end differs from observeChunk: {repr progressSnap}"
  ensure (progressContent == content)
    s!"{name}: observeChunkProgress content differs from observeChunk: {repr progressContent}"
  pure (snap, content)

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

def main : IO Unit := do
  -- 0. Count and substring-detector affirmative controls.
  ensure (Count.missing != Count.known 0)
    "count control: known zero and missing must be distinct"
  let probes : List (String × String) := [
    ("probe synth late_failed_code end", "late_failed_code"),
    ("probe synthetic late failure marker end", "synthetic late failure marker"),
    ("probe late_error_code end", "late_error_code"),
    ("probe synthetic late error marker end", "synthetic late error marker"),
    ("probe synthetic finite marker end", "synthetic finite marker"),
    ("probe not-json end", "not-json"),
    ("probe gpt-syn-first end", "gpt-syn-first"),
    ("probe gpt-syn-second end", "gpt-syn-second")
  ]
  for (hay, needle) in probes do
    ensure (containsSubstr hay needle)
      s!"detector control: known containing probe did not match {repr needle}"

  -- 1. Hard pending-event limit excludes the offending byte and reports the accepted prefix.
  let pendingLimit := 32
  let pendingLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := pendingLimit }
  let validBytes := "event: response.created\ndata: {}\n\n".toUTF8
  let savedValidBytes := validBytes
  let p1 := observeChunkProgress pendingLimits observeStart validBytes
  ensure (validBytes == savedValidBytes)
    "pending limit valid event: native input ByteArray was mutated"
  ensure (p1.acceptedBytes == validBytes.size && p1.breach == none)
    s!"pending limit valid event: progress {p1.acceptedBytes} {repr p1.breach}"
  let p1End := observeEnd p1.state
  ensure (p1End.eventCount == 1 && p1End.jsonEventCount == 1
      && p1End.invalidEventCount == 0 && !p1End.done
      && p1End.breach == none && !p1End.pendingEventAtEnd
      && !p1End.observationTruncated)
    s!"pending limit valid event: snapshot {repr p1End}"

  let breachChunkText := "data: " ++ String.ofList (List.replicate 40 '7') ++ "\n\n"
  let breachChunk := breachChunkText.toUTF8
  let savedBreachChunk := breachChunk
  let p2 := observeChunkProgress pendingLimits p1.state breachChunk
  ensure (breachChunk == savedBreachChunk)
    "pending breach: native input ByteArray was mutated"
  ensure (p2.acceptedBytes == 32)
    s!"pending breach: acceptedBytes {p2.acceptedBytes}, expected 32"
  ensure (p2.breach == some (LimitBreach.pendingEventBytes 33 32))
    s!"pending breach: breach {repr p2.breach}"
  ensure (bytesOfList (breachChunk.toList.take 32)
      == ("data: " ++ String.ofList (List.replicate 26 '7')).toUTF8)
    "pending breach: accepted prefix differs from native chunk prefix"
  ensure (bytesOfList (breachChunk.toList.drop 32)
      == (String.ofList (List.replicate 14 '7') ++ "\n\n").toUTF8)
    "pending breach: offending byte or later bytes were consumed"
  let p2End := observeEnd p2.state
  ensure (p2End.breach == some (LimitBreach.pendingEventBytes 33 32)
      && p2End.observedBytes == validBytes.size + 32
      && p2End.eventCount == 1 && p2End.jsonEventCount == 1
      && !p2End.done && p2End.pendingEventAtEnd
      && !p2End.observationTruncated
      && p2End.usage.availability == .unknown
      && classifyCleanEnd p2End
        == .limitBreach (LimitBreach.pendingEventBytes 33 32))
    s!"pending breach: snapshot {repr p2End}"
  ensure (observeEnd p2.state == observeEnd (observeChunk pendingLimits p1.state breachChunk)
      && observeContent p2.state
        == observeContent (observeChunk pendingLimits p1.state breachChunk))
    "pending breach: progress state differs from observeChunk state"
  let followChunk := "event: response.completed\ndata: {}\n\n".toUTF8
  let p3 := observeChunkProgress pendingLimits p2.state followChunk
  ensure (p3.acceptedBytes == 0
      && p3.breach == some (LimitBreach.pendingEventBytes 33 32)
      && observeEnd p3.state == p2End)
    s!"pending breach follow-up: accepted {p3.acceptedBytes}, breach {repr p3.breach}"

  -- 2. Retained facts and content survive a pending breach at partial availability.
  let retainedEvent :=
    "event: response.output_text.delta\ndata: {\"delta\":\"kept\",\"response\":{\"model\":\"gpt-syn-responses\",\"status\":\"in_progress\",\"usage\":{\"input_tokens\":3,\"output_tokens\":2,\"total_tokens\":5}}}\n\n"
  let retainedBytes := retainedEvent.toUTF8
  let retainedLimit := retainedBytes.size
  let retainedLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := retainedLimit }
  let savedRetainedBytes := retainedBytes
  let r1 := observeChunkProgress retainedLimits observeStart retainedBytes
  ensure (retainedBytes == savedRetainedBytes)
    "retained before breach: native input ByteArray was mutated"
  ensure (r1.acceptedBytes == retainedBytes.size && r1.breach == none)
    s!"retained before breach: first event progress {r1.acceptedBytes} {repr r1.breach}"
  let hugeChunkText := "data: " ++ String.ofList (List.replicate (retainedLimit + 20) 'x')
  let hugeChunk := hugeChunkText.toUTF8
  let savedHugeChunk := hugeChunk
  ensure (retainedLimit >= 6 && hugeChunk.size > retainedLimit)
    s!"retained before breach setup: limits {retainedLimit} {hugeChunk.size}"
  let r2 := observeChunkProgress retainedLimits r1.state hugeChunk
  ensure (hugeChunk == savedHugeChunk)
    "retained before breach: native input ByteArray was mutated"
  ensure (r2.acceptedBytes == retainedLimit
      && r2.breach
        == some (LimitBreach.pendingEventBytes (retainedLimit + 1) retainedLimit))
    s!"retained before breach: progress {r2.acceptedBytes} {repr r2.breach}"
  let expectedPrefixBytes :=
    ("data: " ++ String.ofList (List.replicate (retainedLimit - 6) 'x')).toUTF8
  ensure (bytesOfList (hugeChunk.toList.take r2.acceptedBytes) == expectedPrefixBytes)
    "retained before breach: accepted prefix differs from native chunk prefix"
  let r2End := observeEnd r2.state
  ensure (r2End.observedBytes == retainedBytes.size + retainedLimit
      && r2End.breach
        == some (LimitBreach.pendingEventBytes (retainedLimit + 1) retainedLimit)
      && !r2End.done
      && r2End.eventCount == 1 && r2End.jsonEventCount == 1
      && r2End.invalidEventCount == 0 && r2End.usageEventCount == 1
      && r2End.observedModel == some "gpt-syn-responses"
      && r2End.finishReason == some "in_progress"
      && !r2End.trailingUsage && !r2End.sawErrorEvent
      && r2End.usage.availability == .partial
      && r2End.usage.input == .known 3
      && r2End.usage.output == .known 2
      && r2End.usage.totalReported == .known 5
      && r2End.usage.cacheRead == .missing
      && r2End.usage.cacheWrite == .missing
      && r2End.usage.reasoning == .missing
      && r2End.usage.nativeExtras == []
      && r2End.pendingEventAtEnd && !r2End.observationTruncated
      && classifyCleanEnd r2End
        == .limitBreach (LimitBreach.pendingEventBytes (retainedLimit + 1) retainedLimit))
    s!"retained before breach: snapshot {repr r2End}"
  let expectedKeptContent : ResponseStreamContent := { text := "kept", toolCalls := [] }
  ensure (observeContent r2.state == expectedKeptContent)
    s!"retained before breach: content {repr (observeContent r2.state)}"
  ensure (observeEnd r2.state == observeEnd (observeChunk retainedLimits r1.state hugeChunk)
      && observeContent r2.state
        == observeContent (observeChunk retainedLimits r1.state hugeChunk))
    "retained before breach: progress state differs from observeChunk state"

  -- 3. Observation-only maxResponseBytes truncation continues framing, stops
  --    JSON/content/usage and recognizes later named terminal/error events without parsing.
  let baseEvent1 :=
    "event: response.created\ndata: {\"response\":{\"model\":\"gpt-syn-responses\",\"status\":\"in_progress\"}}\n\n"
  let baseEvent2 :=
    "event: response.output_text.delta\ndata: {\"delta\":\"visible\",\"response\":{\"usage\":{\"input_tokens\":3,\"output_tokens\":2,\"total_tokens\":5}}}\n\n"
  let baseBytes1 := baseEvent1.toUTF8
  let baseBytes2 := baseEvent2.toUTF8
  let truncationLimit := baseBytes1.size + baseBytes2.size
  let truncLimits : StreamLimits :=
    { StreamLimits.default with maxResponseBytes := some truncationLimit }
  let savedBaseBytes1 := baseBytes1
  let t1 := observeChunkProgress truncLimits observeStart baseBytes1
  ensure (baseBytes1 == savedBaseBytes1)
    "truncation base event 1: native input ByteArray was mutated"
  ensure (t1.acceptedBytes == baseBytes1.size && t1.breach == none)
    s!"truncation base event 1: progress {t1.acceptedBytes} {repr t1.breach}"
  let savedBaseBytes2 := baseBytes2
  let t2 := observeChunkProgress truncLimits t1.state baseBytes2
  ensure (baseBytes2 == savedBaseBytes2)
    "truncation base event 2: native input ByteArray was mutated"
  ensure (t2.acceptedBytes == baseBytes2.size && t2.breach == none)
    s!"truncation base event 2: progress {t2.acceptedBytes} {repr t2.breach}"
  let baseSnap := observeEnd t2.state
  ensure (!baseSnap.observationTruncated && baseSnap.observedBytes == truncationLimit
      && baseSnap.eventCount == 2 && baseSnap.jsonEventCount == 2
      && baseSnap.invalidEventCount == 0 && baseSnap.usageEventCount == 1
      && !baseSnap.done
      && baseSnap.observedModel == some "gpt-syn-responses"
      && baseSnap.finishReason == some "in_progress"
      && baseSnap.usage.availability == .partial
      && baseSnap.usage.input == .known 3
      && baseSnap.usage.output == .known 2
      && baseSnap.usage.totalReported == .known 5
      && baseSnap.usage.cacheRead == .missing
      && baseSnap.usage.cacheWrite == .missing
      && baseSnap.usage.reasoning == .missing
      && baseSnap.usage.nativeExtras == []
      && !baseSnap.trailingUsage)
    s!"truncation base setup: snapshot {repr baseSnap}"

  let lateContent :=
    "event: response.output_text.delta\ndata: {\"delta\":\"late\",\"response\":{\"model\":\"gpt-syn-late\",\"usage\":{\"input_tokens\":99,\"output_tokens\":99,\"total_tokens\":198}}}\n\n"
  let lateMalformed := "event: response.output_text.delta\ndata: not-json\n\n"
  let lateCompleted := "event: response.completed\ndata: not-json-completed\n\n"
  let lateFailed :=
    "event: response.failed\ndata: {\"error\":{\"code\":\"late_failed_code\",\"message\":\"synthetic late failure marker\"}}\n\n"
  let lateError :=
    "event: error\ndata: {\"error\":{\"code\":\"late_error_code\",\"message\":\"synthetic late error marker\"}}\n\n"
  let lateIncomplete :=
    "event: response.incomplete\ndata: {\"response\":{\"status\":\"incomplete\"}}\n\n"
  ensure (containsSubstr lateContent "\"delta\":\"late\""
      && containsSubstr lateContent "gpt-syn-late"
      && containsSubstr lateContent "\"total_tokens\":198"
      && containsSubstr lateMalformed "not-json"
      && containsSubstr lateFailed "late_failed_code"
      && containsSubstr lateFailed "synthetic late failure marker"
      && containsSubstr lateError "late_error_code"
      && containsSubstr lateError "synthetic late error marker")
    "late truncation control: raw late chunks lack marker spellings"

  let checkLateChunk (label : String) (target : String) :
      IO (ObserveSnapshot × ResponseStreamContent) := do
    let lateChunkText := lateContent ++ lateMalformed ++ target
    let lateChunk := lateChunkText.toUTF8
    let savedLateChunk := lateChunk
    let progress := observeChunkProgress truncLimits t2.state lateChunk
    ensure (lateChunk == savedLateChunk)
      s!"{label}: native input ByteArray was mutated"
    ensure (progress.acceptedBytes == lateChunk.size && progress.breach == none)
      s!"{label}: progress {progress.acceptedBytes} {repr progress.breach}"
    let snap := observeEnd progress.state
    let content := observeContent progress.state
    ensure (snap.observationTruncated && snap.breach == none
        && snap.observedBytes == truncationLimit
        && snap.eventCount == 2 && snap.jsonEventCount == 2
        && snap.invalidEventCount == 0 && snap.usageEventCount == 1
        && snap.observedModel == some "gpt-syn-responses"
        && snap.finishReason == some "in_progress"
        && !snap.pendingEventAtEnd
        && snap.usage.availability == .partial
        && snap.usage.input == .known 3
        && snap.usage.output == .known 2
        && snap.usage.totalReported == .known 5
        && snap.usage.cacheRead == .missing
        && snap.usage.cacheWrite == .missing
        && snap.usage.reasoning == .missing
        && snap.usage.nativeExtras == [])
      s!"{label}: snapshot {repr snap}"
    ensure (content == ({ text := "visible", toolCalls := [] } : ResponseStreamContent))
      s!"{label}: content {repr content}"
    ensure (snap == observeEnd (observeChunk truncLimits t2.state lateChunk)
        && content == observeContent (observeChunk truncLimits t2.state lateChunk))
      s!"{label}: progress state differs from observeChunk state"
    pure (snap, content)

  let (lateCompletedSnap, _) ← checkLateChunk "late completed" lateCompleted
  ensure (lateCompletedSnap.done && !lateCompletedSnap.sawErrorEvent
      && lateCompletedSnap.errorEventType == none
      && lateCompletedSnap.errorEventCode == none
      && classifyCleanEnd lateCompletedSnap == .success)
    s!"late completed: snapshot {repr lateCompletedSnap}"

  let (lateFailedSnap, _) ← checkLateChunk "late failed" lateFailed
  ensure (!lateFailedSnap.done && lateFailedSnap.sawErrorEvent
      && lateFailedSnap.errorEventType == none
      && lateFailedSnap.errorEventCode == none
      && classifyCleanEnd lateFailedSnap == .providerError none none)
    s!"late failed: snapshot {repr lateFailedSnap}"
  ensure (!containsSubstr (reprStr lateFailedSnap) "late_failed_code"
      && !containsSubstr (reprStr lateFailedSnap) "synthetic late failure marker"
      && !containsSubstr (reprStr (classifyCleanEnd lateFailedSnap)) "late_failed_code"
      && !containsSubstr (reprStr (classifyCleanEnd lateFailedSnap)) "synthetic late failure marker")
    "late failed: rendering exposed unparsed late error fields"

  let (lateErrorSnap, _) ← checkLateChunk "late error" lateError
  ensure (!lateErrorSnap.done && lateErrorSnap.sawErrorEvent
      && lateErrorSnap.errorEventType == none
      && lateErrorSnap.errorEventCode == none
      && classifyCleanEnd lateErrorSnap == .providerError none none)
    s!"late error: snapshot {repr lateErrorSnap}"
  ensure (!containsSubstr (reprStr lateErrorSnap) "late_error_code"
      && !containsSubstr (reprStr lateErrorSnap) "synthetic late error marker"
      && !containsSubstr (reprStr (classifyCleanEnd lateErrorSnap)) "late_error_code"
      && !containsSubstr (reprStr (classifyCleanEnd lateErrorSnap)) "synthetic late error marker")
    "late error: rendering exposed unparsed late error fields"

  let (lateIncompleteSnap, _) ← checkLateChunk "late incomplete" lateIncomplete
  ensure (!lateIncompleteSnap.done && !lateIncompleteSnap.sawErrorEvent
      && lateIncompleteSnap.errorEventType == none
      && lateIncompleteSnap.errorEventCode == none
      && classifyCleanEnd lateIncompleteSnap == .truncated)
    s!"late incomplete: snapshot {repr lateIncompleteSnap}"

  let (lateNoTerminalSnap, _) ← checkLateChunk "late no terminal" ""
  ensure (!lateNoTerminalSnap.done && !lateNoTerminalSnap.sawErrorEvent
      && lateNoTerminalSnap.errorEventType == none
      && lateNoTerminalSnap.errorEventCode == none
      && classifyCleanEnd lateNoTerminalSnap == .truncated)
    s!"late no terminal: snapshot {repr lateNoTerminalSnap}"

  -- 4. Malformed, non-object, duplicate-key and dangling events retain facts and rank correctly.
  let malformedStream :=
    "event: response.output_text.delta\ndata: {\"response\":{\"model\":\"gpt-syn-responses\"},\"delta\":\"kept\"}\n\n" ++
    "event: response.output_text.delta\ndata: not-json\n\n" ++
    "event: response.output_text.delta\ndata: []\n\n" ++
    "event: response.output_text.delta\ndata: {\"model\":\"gpt-syn-first\",\"model\":\"gpt-syn-second\"}\n\n" ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  ensure (containsSubstr malformedStream "not-json"
      && containsSubstr malformedStream "gpt-syn-first"
      && containsSubstr malformedStream "gpt-syn-second")
    "malformed stream control: raw stream lacks malformed marker spellings"
  let (malformedSnap, malformedContent) ←
    observeResponsesChecked StreamLimits.default "malformed stream" [malformedStream.toUTF8]
  ensure (malformedContent.text == "kept" && malformedContent.toolCalls == [])
    s!"malformed events: content {repr malformedContent}"
  ensure (malformedSnap.eventCount == 5 && malformedSnap.jsonEventCount == 2
      && malformedSnap.invalidEventCount == 3 && malformedSnap.done
      && !malformedSnap.sawErrorEvent
      && malformedSnap.observedModel == some "gpt-syn-responses"
      && malformedSnap.usage.availability == .unknown
      && !malformedSnap.pendingEventAtEnd && malformedSnap.breach == none
      && !malformedSnap.observationTruncated
      && classifyCleanEnd malformedSnap == .malformedStream
      && classifyCleanEnd malformedSnap != .success)
    s!"malformed events: snapshot {repr malformedSnap}"
  ensure (!containsSubstr (reprStr malformedSnap) "not-json"
      && !containsSubstr (reprStr malformedSnap) "gpt-syn-first"
      && !containsSubstr (reprStr malformedSnap) "gpt-syn-second")
    "malformed events: snapshot rendering exposed malformed marker/model strings"

  let firstMalformedCompleted := "event: response.completed\ndata: not-json\n\n"
  let firstMalformedCompletedBytes := firstMalformedCompleted.toUTF8
  let malformedCompletedStream := firstMalformedCompleted ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (malformedCompletedSnap, _) ←
    observeResponsesChecked StreamLimits.default "malformed completed terminal"
      [malformedCompletedStream.toUTF8]
  ensure (malformedCompletedSnap.eventCount == 1
      && malformedCompletedSnap.jsonEventCount == 0
      && malformedCompletedSnap.invalidEventCount == 1
      && !malformedCompletedSnap.done
      && !malformedCompletedSnap.sawErrorEvent
      && malformedCompletedSnap.observedBytes == firstMalformedCompletedBytes.size
      && classifyCleanEnd malformedCompletedSnap == .malformedStream
      && classifyCleanEnd malformedCompletedSnap != .success)
    s!"malformed completed terminal: snapshot {repr malformedCompletedSnap}"

  let malformedFailedStream := "event: response.failed\ndata: not-json\n\n"
  let (malformedFailedSnap, _) ←
    observeResponsesChecked StreamLimits.default "malformed failed terminal"
      [malformedFailedStream.toUTF8]
  ensure (malformedFailedSnap.eventCount == 1
      && malformedFailedSnap.jsonEventCount == 0
      && malformedFailedSnap.invalidEventCount == 1
      && malformedFailedSnap.sawErrorEvent && !malformedFailedSnap.done
      && malformedFailedSnap.errorEventType == none
      && malformedFailedSnap.errorEventCode == none
      && classifyCleanEnd malformedFailedSnap == .providerError none none)
    s!"malformed failed terminal: snapshot {repr malformedFailedSnap}"

  let danglingStream := "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}"
  let danglingBytes := danglingStream.toUTF8
  let (danglingSnap, danglingContent) ←
    observeResponsesChecked StreamLimits.default "dangling event" [danglingBytes]
  ensure (danglingSnap.pendingEventAtEnd && danglingSnap.eventCount == 0
      && danglingSnap.jsonEventCount == 0 && danglingSnap.invalidEventCount == 0
      && !danglingSnap.done && danglingSnap.observedBytes == danglingBytes.size
      && danglingSnap.breach == none
      && classifyCleanEnd danglingSnap == .truncated
      && classifyCleanEnd danglingSnap != .success
      && danglingContent.text == "" && danglingContent.toolCalls == [])
    s!"dangling event: snapshot {repr danglingSnap} {repr danglingContent}"

  let danglingPrefix :=
    "event: response.output_text.delta\ndata: {\"delta\":\"prefix\"}\n\n"
  let danglingAfterPrefix := danglingPrefix ++ "event: response.completed\ndata: {}"
  let (danglingPrefixSnap, danglingPrefixContent) ←
    observeResponsesChecked StreamLimits.default "dangling after valid prefix"
      [danglingAfterPrefix.toUTF8]
  ensure (danglingPrefixContent.text == "prefix"
      && danglingPrefixSnap.eventCount == 1
      && danglingPrefixSnap.jsonEventCount == 1
      && danglingPrefixSnap.pendingEventAtEnd && !danglingPrefixSnap.done
      && classifyCleanEnd danglingPrefixSnap == .truncated
      && classifyCleanEnd danglingPrefixSnap != .success)
    s!"dangling after valid prefix: {repr danglingPrefixContent} {repr danglingPrefixSnap}"

  -- 5. classifyCleanEnd complete precedence ranking and discrimination controls.
  let rankErrorEvent :=
    "event: response.output_text.delta\ndata: {\"error\":{\"code\":\"syn_error_before_breach\"}}\n\n"
  let rankErrorBytes := rankErrorEvent.toUTF8
  let limit := rankErrorBytes.size
  let rankErrorLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := limit }
  let savedRankErrorBytes := rankErrorBytes
  let e1 := observeChunkProgress rankErrorLimits observeStart rankErrorBytes
  ensure (rankErrorBytes == savedRankErrorBytes)
    "error before breach: native input ByteArray was mutated"
  ensure (e1.acceptedBytes == limit && e1.breach == none)
    s!"error before breach: first event progress {e1.acceptedBytes} {repr e1.breach}"
  let hugeRankChunkText := "data: " ++ String.ofList (List.replicate (limit + 20) 'x')
  let hugeRankChunk := hugeRankChunkText.toUTF8
  let savedHugeRankChunk := hugeRankChunk
  let e2 := observeChunkProgress rankErrorLimits e1.state hugeRankChunk
  ensure (hugeRankChunk == savedHugeRankChunk)
    "error before breach: native input ByteArray was mutated"
  ensure (e2.acceptedBytes == limit
      && e2.breach == some (LimitBreach.pendingEventBytes (limit + 1) limit))
    s!"error before breach: progress {e2.acceptedBytes} {repr e2.breach}"
  let e2End := observeEnd e2.state
  ensure (e2End.sawErrorEvent
      && e2End.errorEventCode == some "syn_error_before_breach"
      && e2End.breach == some (LimitBreach.pendingEventBytes (limit + 1) limit)
      && e2End.observedBytes == rankErrorBytes.size + limit
      && e2End.pendingEventAtEnd && e2End.eventCount == 1
      && e2End.jsonEventCount == 1
      && classifyCleanEnd e2End
        == .limitBreach (LimitBreach.pendingEventBytes (limit + 1) limit)
      && classifyCleanEnd e2End
        != .providerError none (some "syn_error_before_breach"))
    s!"error before breach: snapshot {repr e2End}"

  let errorMalformedCompleted :=
    "event: response.output_text.delta\ndata: {\"error\":{\"code\":\"syn_error_wins\"}}\n\n" ++
    "event: response.output_text.delta\ndata: not-json\n\n" ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (errorWinsSnap, _) ←
    observeResponsesChecked StreamLimits.default "error beats malformed and done"
      [errorMalformedCompleted.toUTF8]
  ensure (errorWinsSnap.sawErrorEvent
      && errorWinsSnap.errorEventCode == some "syn_error_wins"
      && errorWinsSnap.invalidEventCount == 1 && errorWinsSnap.done
      && classifyCleanEnd errorWinsSnap
        == .providerError none (some "syn_error_wins")
      && classifyCleanEnd errorWinsSnap != .malformedStream
      && classifyCleanEnd errorWinsSnap != .success)
    s!"error beats malformed and done: snapshot {repr errorWinsSnap}"

  let malformedThenCompleted :=
    "event: response.output_text.delta\ndata: not-json\n\n" ++
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let (malformedThenDoneSnap, _) ←
    observeResponsesChecked StreamLimits.default "malformed beats done"
      [malformedThenCompleted.toUTF8]
  ensure (malformedThenDoneSnap.invalidEventCount == 1 && malformedThenDoneSnap.done
      && classifyCleanEnd malformedThenDoneSnap == .malformedStream
      && classifyCleanEnd malformedThenDoneSnap != .success)
    s!"malformed beats done: snapshot {repr malformedThenDoneSnap}"

  let cleanCompletedStream :=
    "event: response.completed\ndata: {\"response\":{\"status\":\"completed\"}}\n\n"
  let cleanCompletedBytes := cleanCompletedStream.toUTF8
  let (successSnap, _) ←
    observeResponsesChecked StreamLimits.default "clean completed stream" [cleanCompletedBytes]
  ensure (successSnap.done && successSnap.invalidEventCount == 0
      && !successSnap.sawErrorEvent && successSnap.breach == none
      && !successSnap.observationTruncated
      && classifyCleanEnd successSnap == .success)
    s!"clean completed stream: snapshot {repr successSnap}"

  let root ← findRepoRoot (← IO.currentDir) 16
  let ttBytes ← readProviderFixtureBytes root "openai_responses" "stream_text_tool_deltas.sse"
  let (ttSnap, _) ←
    observeResponsesChecked StreamLimits.default "stream_text_tool_deltas.sse" [ttBytes]
  ensure (classifyCleanEnd ttSnap == .success)
    s!"text/tool fixture outcome: {repr (classifyCleanEnd ttSnap)}"

  let (emptySnap, _) ←
    observeResponsesChecked StreamLimits.default "empty stream" ["".toUTF8]
  ensure (emptySnap.eventCount == 0 && emptySnap.jsonEventCount == 0
      && emptySnap.invalidEventCount == 0 && !emptySnap.done
      && emptySnap.observedBytes == 0 && !emptySnap.pendingEventAtEnd
      && emptySnap.breach == none && emptySnap.usage.availability == .unknown
      && classifyCleanEnd emptySnap == .truncated)
    s!"empty stream: snapshot {repr emptySnap}"

  let ntBytes ← readProviderFixtureBytes root "openai_responses" "stream_no_terminal.sse"
  let incBytes ← readProviderFixtureBytes root "openai_responses" "stream_incomplete.sse"
  let (ntSnap, _) ←
    observeResponsesChecked StreamLimits.default "stream_no_terminal.sse" [ntBytes]
  let (incSnap, _) ←
    observeResponsesChecked StreamLimits.default "stream_incomplete.sse" [incBytes]
  ensure (classifyCleanEnd ntSnap == .truncated
      && classifyCleanEnd incSnap == .truncated)
    s!"truncated fixture outcomes: {repr (classifyCleanEnd ntSnap)} {repr (classifyCleanEnd incSnap)}"

  ensure (classifyCleanEnd lateCompletedSnap == .success
      && classifyCleanEnd lateCompletedSnap != .malformedStream
      && classifyCleanEnd lateNoTerminalSnap == .truncated)
    "truncation alone: outcome differs from limit breach or malformed"
  ensure (classifyCleanEnd lateCompletedSnap
        != .limitBreach (LimitBreach.pendingEventBytes 1 1)
      && classifyCleanEnd lateNoTerminalSnap
        != .limitBreach (LimitBreach.pendingEventBytes 1 1))
    "truncation alone: produced a limit breach outcome"

  let successOutcome := classifyCleanEnd successSnap
  let malformedOutcome := classifyCleanEnd malformedSnap
  let errorOutcome := classifyCleanEnd errorWinsSnap
  let breachOutcome := classifyCleanEnd e2End
  let truncatedOutcome := classifyCleanEnd emptySnap
  ensure (successOutcome == .success
      && successOutcome != .truncated
      && successOutcome != .malformedStream
      && successOutcome != .providerError none none)
    "discrimination control: success equals a neighbour outcome"
  ensure (malformedOutcome == .malformedStream
      && malformedOutcome != .success
      && malformedOutcome != errorOutcome)
    "discrimination control: malformed equals success or provider error"
  ensure (errorOutcome == .providerError none (some "syn_error_wins")
      && errorOutcome != .success
      && errorOutcome != .malformedStream)
    "discrimination control: error equals success or malformed"
  ensure (breachOutcome
        == .limitBreach (LimitBreach.pendingEventBytes (limit + 1) limit)
      && breachOutcome != .providerError none (some "syn_error_before_breach")
      && breachOutcome != .providerError none none
      && breachOutcome != .malformedStream
      && breachOutcome != .success)
    "discrimination control: breach equals provider error, malformed or success"
  ensure (truncatedOutcome == .truncated && truncatedOutcome != .success)
    "discrimination control: truncated equals success"

  -- 6. Unchanged adjacent observer and finite-classifier controls.
  let namedBytes ← readProviderFixtureBytes root "openai_responses" "stream_named_events.sse"
  let chatFinalBytes ← readProviderFixtureBytes root "openai_chat" "stream_final_usage.sse"

  let dsNamedSnap := observeDeepSeek [namedBytes]
  ensure (!dsNamedSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsNamedSnap == .truncated
      && dsNamedSnap.eventCount == 4 && dsNamedSnap.jsonEventCount == 4
      && dsNamedSnap.invalidEventCount == 0 && dsNamedSnap.usageEventCount == 3
      && dsNamedSnap.usage.availability == .partial
      && dsNamedSnap.breach == none && !dsNamedSnap.pendingEventAtEnd)
    s!"DeepSeek observer named events control: {repr dsNamedSnap}"

  let dsChatFinalSnap := observeDeepSeek [chatFinalBytes]
  ensure (dsChatFinalSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsChatFinalSnap == .success
      && dsChatFinalSnap.eventCount == 4 && dsChatFinalSnap.jsonEventCount == 3
      && dsChatFinalSnap.usage.availability == .complete
      && dsChatFinalSnap.usage.input == .known 8
      && dsChatFinalSnap.usage.output == .known 4
      && dsChatFinalSnap.usage.totalReported == .known 12)
    s!"DeepSeek observer chat final usage control: {repr dsChatFinalSnap}"

  let (chatFinalSnap, _) := observeChat StreamLimits.default [chatFinalBytes]
  ensure (chatFinalSnap.done
      && Llm.OpenAI.classifyCleanEnd chatFinalSnap == .success
      && chatFinalSnap.eventCount == 4 && chatFinalSnap.jsonEventCount == 3
      && chatFinalSnap.usageEventCount == 1
      && chatFinalSnap.usage.availability == .complete
      && chatFinalSnap.usage.input == .known 8
      && chatFinalSnap.usage.output == .known 4
      && chatFinalSnap.usage.totalReported == .known 12
      && chatFinalSnap.trailingUsage)
    s!"OpenAI Chat observer final usage control: {repr chatFinalSnap}"

  let finiteBody :=
    "{\"model\":\"gpt-syn-responses\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[]}],\"usage\":{\"input_tokens\":5,\"output_tokens\":3,\"total_tokens\":8,\"input_tokens_details\":{\"cached_tokens\":2},\"output_tokens_details\":{\"reasoning_tokens\":1}}}"
  let finiteBytes := finiteBody.toUTF8
  match parseFiniteSnapshot finiteBytes with
  | .error error =>
      throw <| IO.userError
        s!"finite success parse failed: {error.code.wireName} param {repr error.param}"
  | .ok snap =>
      ensure (snap.done
          && snap.observedModel == some "gpt-syn-responses"
          && snap.finishReason == some "completed"
          && snap.usage.availability == .complete
          && snap.usage.input == .known 5
          && snap.usage.output == .known 3
          && snap.usage.totalReported == .known 8
          && snap.usage.cacheRead == .known 2
          && snap.usage.reasoning == .known 1
          && snap.usage.cacheWrite == .missing
          && snap.usage.nativeExtras == []
          && snap.eventCount == 0 && snap.jsonEventCount == 1
          && snap.invalidEventCount == 0
          && snap.observedBytes == finiteBytes.size
          && snap.breach == none && !snap.sawErrorEvent)
        s!"finite parse control: {repr snap}"
      let finiteSuccess := classifyFinite 200 finiteBytes
      ensure (finiteSuccess.outcome == .success && finiteSuccess.snapshot == snap)
        s!"finite classify success control: {repr finiteSuccess}"

  let finiteErrorMarker := "synthetic finite marker"
  let finiteErrorBody :=
    "{\"error\":{\"code\":\"syn_finite_code\",\"message\":\"" ++
    finiteErrorMarker ++ "\"}}"
  ensure (containsSubstr finiteErrorBody finiteErrorMarker)
    "finite error control: raw body lacks synthetic message marker"
  let finiteErrorBytes := finiteErrorBody.toUTF8
  let finiteErrorResult := classifyFinite 200 finiteErrorBytes
  ensure (finiteErrorResult.outcome == .providerError none (some "syn_finite_code"))
    s!"finite error outcome: {repr finiteErrorResult}"
  ensure (!containsSubstr (reprStr finiteErrorResult.snapshot) finiteErrorMarker)
    "finite error: snapshot rendering exposed provider message"
  ensure (finiteErrorResult.snapshot.eventCount == 0
      && finiteErrorResult.snapshot.jsonEventCount == 1)
    s!"finite error snapshot counts: {repr finiteErrorResult.snapshot}"

  -- 7. Native input bytes and progress equivalence throughout.
  let completedState := observeChunk StreamLimits.default observeStart cleanCompletedBytes
  let followAfterTerminated := "event: response.completed\ndata: {}\n\n".toUTF8
  let savedFollow := followAfterTerminated
  let followProgress :=
    observeChunkProgress StreamLimits.default completedState followAfterTerminated
  ensure (followAfterTerminated == savedFollow)
    "terminated follow-up: native input ByteArray was mutated"
  ensure (followProgress.acceptedBytes == 0
      && observeEnd followProgress.state == observeEnd completedState
      && observeContent followProgress.state == observeContent completedState)
    s!"terminated follow-up: accepted {followProgress.acceptedBytes}"

  IO.println "C19b: PASS"
