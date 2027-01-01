import Llm

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Snapshot
open Llm.Lifecycle
open Llm.Deployment
open Llm.OpenAI

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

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

def observeOpenAI (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot × StreamContent :=
  let rec go (state : ObserveState) (rest : List ByteArray) :
      ObserveSnapshot × StreamContent :=
    match rest with
    | [] => (observeEnd state, observeContent state)
    | chunk :: more => go (observeChunk limits state chunk) more
  go observeStart chunks

def observeChunkProgressSnap (limits : StreamLimits) (chunks : List ByteArray) :
    ObserveSnapshot :=
  let rec go (state : ObserveState) (rest : List ByteArray) : ObserveSnapshot :=
    match rest with
    | [] => observeEnd state
    | chunk :: more => go (observeChunkProgress limits state chunk).state more
  go observeStart chunks

def observeDeepSeek (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (state : Llm.DeepSeek.ObserveState) (rest : List ByteArray) : ObserveSnapshot :=
    match rest with
    | [] => Llm.DeepSeek.observeEnd state
    | chunk :: more => go (Llm.DeepSeek.observeChunk StreamLimits.default state chunk) more
  go Llm.DeepSeek.observeStart chunks

def mkDeployment (idName : String) (provider : ProviderId) (operation : Operation)
    (requestedModel : String) (upstreamModel : Option String) (originName : String)
    (credentialRefName : String) (apiVersion : Option String) : IO Deployment := do
  let id ← expectOk s!"deployment id {idName}" (DeploymentId.ofString idName)
  let origin ← expectOk s!"origin {originName}" (Origin.ofString originName)
  let credentialRef ← expectOk s!"credential ref {credentialRefName}"
    (CredentialRef.ofString credentialRefName)
  pure {
    id := id
    provider := provider
    operation := operation
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := apiVersion
    credentialRef := credentialRef
    usageRole := .owner
  }

def main : IO Unit := do
  -- 0. Count and substring-detector affirmative controls.
  ensure (Count.missing != Count.known 0)
    "count control: known zero and missing must be distinct"
  ensure (containsSubstr "probe synthetic-provider-message-marker-c17b end"
      "synthetic-provider-message-marker-c17b")
    "error marker detector control: known containing probe did not match"

  -- 1. Hard pending-event limit on the accepted prefix, offending byte excluded,
  --    native input bytes unchanged, later chunks refused.
  let pendingLimit := 12
  let pendingLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := pendingLimit }
  let validBytes := "data: {}\n\n".toUTF8
  let savedValidBytes := validBytes
  let p1 := observeChunkProgress pendingLimits observeStart validBytes
  ensure (p1.acceptedBytes == validBytes.size && p1.breach == none)
    s!"pending limit valid event: progress {p1.acceptedBytes} {repr p1.breach}"
  ensure (validBytes == savedValidBytes)
    "pending limit valid event: native input ByteArray was mutated"
  let p1End := observeEnd p1.state
  ensure (p1End.eventCount == 1 && p1End.jsonEventCount == 1 && !p1End.done
      && p1End.breach == none && !p1End.pendingEventAtEnd && !p1End.observationTruncated)
    s!"pending limit valid event: snapshot {repr p1End}"

  let breachChunkText := "data: 1234567890\n\n"
  let breachChunk := breachChunkText.toUTF8
  let savedBreachChunk := breachChunk
  ensure (pendingLimit < breachChunk.size)
    s!"pending breach setup: chunk size {breachChunk.size} not above limit {pendingLimit}"
  let p2 := observeChunkProgress pendingLimits p1.state breachChunk
  ensure (p2.acceptedBytes == pendingLimit)
    s!"pending breach: acceptedBytes {p2.acceptedBytes}, expected {pendingLimit}"
  ensure (p2.breach == some (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    s!"pending breach: breach {repr p2.breach}"
  ensure (breachChunk == savedBreachChunk)
    "pending breach: native input ByteArray was mutated"
  ensure (bytesOfList (breachChunk.toList.take p2.acceptedBytes) == "data: 123456".toUTF8)
    "pending breach: accepted prefix differs from native chunk prefix"
  ensure (bytesOfList (breachChunk.toList.drop p2.acceptedBytes) == "7890\n\n".toUTF8)
    "pending breach: offending byte or later bytes were consumed"
  let p2End := observeEnd p2.state
  ensure (p2End.breach == some (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit)
      && p2End.observedBytes == validBytes.size + pendingLimit
      && p2End.eventCount == 1 && p2End.jsonEventCount == 1 && !p2End.done
      -- The accepted prefix leaves an incomplete pending line, dropped without dispatch.
      && p2End.pendingEventAtEnd && !p2End.observationTruncated)
    s!"pending breach: snapshot {repr p2End}"
  ensure (observeEnd p2.state == observeEnd (observeChunk pendingLimits p1.state breachChunk)
      && observeContent p2.state == observeContent (observeChunk pendingLimits p1.state breachChunk))
    "pending breach: progress state differs from observeChunk state"
  ensure (classifyCleanEnd p2End
      == .limitBreach (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit))
    "pending breach: outcome mismatch"
  let followChunk := "data: [DONE]\n\n".toUTF8
  let p3 := observeChunkProgress pendingLimits p2.state followChunk
  ensure (p3.acceptedBytes == 0
      && p3.breach == some (LimitBreach.pendingEventBytes (pendingLimit + 1) pendingLimit)
      && observeEnd p3.state == p2End)
    s!"pending breach follow-up: accepted {p3.acceptedBytes}, breach {repr p3.breach}"

  -- 1b. Usage-only event with absent `choices` sets trailingUsage, whole and split, and
  --     observeChunkProgress over the same chunks yields observeChunk's end snapshot.
  let absentChoicesStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2,\"total_tokens\":6}}\n\n" ++
    "data: [DONE]\n\n"
  let absentChoicesBytes := absentChoicesStream.toUTF8
  let absentChoicesSplit : List ByteArray :=
    [bytesOfList (absentChoicesBytes.toList.take (absentChoicesBytes.size / 2)),
     bytesOfList (absentChoicesBytes.toList.drop (absentChoicesBytes.size / 2))]
  let (absentWholeSnap, absentWholeContent) :=
    observeOpenAI StreamLimits.default [absentChoicesBytes]
  let (absentSplitSnap, absentSplitContent) :=
    observeOpenAI StreamLimits.default absentChoicesSplit
  ensure (absentSplitSnap == absentWholeSnap
      && absentSplitContent == absentWholeContent)
    s!"absent-choices usage-only: split differs from whole {repr absentSplitSnap}"
  ensure (absentWholeContent.text == "" && absentWholeContent.toolCalls == [])
    s!"absent-choices usage-only: content {repr absentWholeContent}"
  ensure (absentWholeSnap.trailingUsage && absentWholeSnap.usageEventCount == 1
      && absentWholeSnap.usage.availability == .complete
      && absentWholeSnap.usage.input == .known 4
      && absentWholeSnap.usage.output == .known 2
      && absentWholeSnap.usage.totalReported == .known 6
      && absentWholeSnap.usage.cacheRead == .missing
      && absentWholeSnap.usage.cacheWrite == .missing
      && absentWholeSnap.usage.reasoning == .missing
      && absentWholeSnap.usage.nativeExtras == []
      && absentWholeSnap.breach == none
      && !absentWholeSnap.observationTruncated
      && classifyCleanEnd absentWholeSnap == .success)
    s!"absent-choices usage-only: snapshot {repr absentWholeSnap}"
  ensure (observeChunkProgressSnap StreamLimits.default [absentChoicesBytes] == absentWholeSnap
      && observeChunkProgressSnap StreamLimits.default absentChoicesSplit == absentWholeSnap)
    s!"absent-choices usage-only: observeChunkProgress end differs from observeChunk"

  -- 2. Facts, content and usage observed before a breach survive at partial availability.
  let retainedEvent :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"kept\"}}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2,\"total_tokens\":5}}\n\n"
  let retainedBytes := retainedEvent.toUTF8
  let retainedLimit := retainedBytes.size
  let retainedLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := retainedLimit }
  let r1 := observeChunkProgress retainedLimits observeStart retainedBytes
  ensure (r1.acceptedBytes == retainedBytes.size && r1.breach == none)
    s!"retained before breach: first event progress {r1.acceptedBytes} {repr r1.breach}"
  let hugeChunkText := "data: " ++ String.ofList (List.replicate (retainedLimit + 20) 'x')
  let hugeChunk := hugeChunkText.toUTF8
  let savedHugeChunk := hugeChunk
  ensure (retainedLimit >= 6 && hugeChunk.size > retainedLimit)
    s!"retained before breach setup: limits {retainedLimit} {hugeChunk.size}"
  let r2 := observeChunkProgress retainedLimits r1.state hugeChunk
  ensure (r2.acceptedBytes == retainedLimit
      && r2.breach == some (LimitBreach.pendingEventBytes (retainedLimit + 1) retainedLimit))
    s!"retained before breach: progress {r2.acceptedBytes} {repr r2.breach}"
  ensure (hugeChunk == savedHugeChunk)
    "retained before breach: native input ByteArray was mutated"
  let expectedPrefixBytes :=
    ("data: " ++ String.ofList (List.replicate (retainedLimit - 6) 'x')).toUTF8
  ensure (bytesOfList (hugeChunk.toList.take r2.acceptedBytes) == expectedPrefixBytes)
    "retained before breach: accepted prefix differs from native chunk prefix"
  let r2End := observeEnd r2.state
  ensure (r2End.observedBytes == retainedBytes.size + retainedLimit
      && r2End.breach == some (LimitBreach.pendingEventBytes (retainedLimit + 1) retainedLimit)
      && !r2End.done && r2End.eventCount == 1 && r2End.jsonEventCount == 1
      && r2End.usageEventCount == 1 && r2End.observedModel == some "gpt-syn-chat"
      && !r2End.trailingUsage
      && r2End.usage.availability == .partial
      && r2End.usage.input == .known 3
      && r2End.usage.output == .known 2
      && r2End.usage.totalReported == .known 5
      && r2End.usage.cacheRead == .missing
      && r2End.usage.cacheWrite == .missing
      && r2End.usage.reasoning == .missing
      && r2End.usage.nativeExtras == [])
    s!"retained before breach: snapshot {repr r2End}"
  let expectedKeptContent : StreamContent := { text := "kept", toolCalls := [] }
  ensure (observeContent r2.state == expectedKeptContent)
    s!"retained before breach: content {repr (observeContent r2.state)}"
  ensure (classifyCleanEnd r2End
      == .limitBreach (LimitBreach.pendingEventBytes (retainedLimit + 1) retainedLimit))
    "retained before breach: outcome mismatch"

  -- 3. Observation-only maxResponseBytes truncation: framing and [DONE] continue,
  --    JSON/usage/accumulation stop, retained facts stay at partial availability.
  let truncBaseEvent := "data: {\"model\":\"gpt-syn-chat\"}\n\n"
  let truncBaseBytes := truncBaseEvent.toUTF8
  let truncUsageEvent :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2,\"total_tokens\":5}}\n\n"
  let truncUsageBytes := truncUsageEvent.toUTF8
  let truncationLimit := truncBaseBytes.size + truncUsageBytes.size
  let truncLimits : StreamLimits :=
    { StreamLimits.default with maxResponseBytes := some truncationLimit }
  let t1 := observeChunkProgress truncLimits observeStart truncBaseBytes
  ensure (t1.acceptedBytes == truncBaseBytes.size && t1.breach == none)
    s!"truncation prefix: first event progress {t1.acceptedBytes} {repr t1.breach}"
  let t2 := observeChunkProgress truncLimits t1.state truncUsageBytes
  ensure (t2.acceptedBytes == truncUsageBytes.size && t2.breach == none)
    s!"truncation prefix: usage event progress {t2.acceptedBytes} {repr t2.breach}"
  let t2End := observeEnd t2.state
  ensure (!t2End.observationTruncated && t2End.observedBytes == truncationLimit
      && !t2End.done && t2End.eventCount == 2 && t2End.jsonEventCount == 2
      && t2End.usageEventCount == 1)
    s!"truncation prefix setup: snapshot {repr t2End}"

  let lateEvent :=
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"}}],\"usage\":{\"prompt_tokens\":99,\"completion_tokens\":99,\"total_tokens\":198}}\n\n"
  let malformedLate := "data: not-json\n\n"
  let lateDone := "data: [DONE]\n\n"
  let lateChunkText := lateEvent ++ malformedLate ++ lateDone
  ensure (containsSubstr lateChunkText "\"content\":\"late\""
      && containsSubstr lateChunkText "\"usage\""
      && containsSubstr lateChunkText "\"prompt_tokens\":99"
      && containsSubstr lateChunkText "not-json")
    "late truncation control: raw late chunk lacks late content/usage/malformed marker spellings"
  ensure (containsSubstr ("probe \"content\":\"late\" end") "\"content\":\"late\""
      && containsSubstr ("probe \"usage\" end") "\"usage\""
      && containsSubstr ("probe \"prompt_tokens\":99 end") "\"prompt_tokens\":99"
      && containsSubstr ("probe not-json end") "not-json")
    "late truncation marker detector control: known containing probe did not match"
  let lateChunk := lateChunkText.toUTF8
  let savedLateChunk := lateChunk
  let t3 := observeChunkProgress truncLimits t2.state lateChunk
  ensure (t3.acceptedBytes == lateChunk.size && t3.breach == none)
    s!"truncation: progress {t3.acceptedBytes} {repr t3.breach}"
  ensure (lateChunk == savedLateChunk)
    "truncation: native input ByteArray was mutated"
  let truncSnap := observeEnd t3.state
  ensure (truncSnap.observationTruncated && truncSnap.breach == none
      && truncSnap.observedBytes == truncationLimit
      && truncSnap.done && truncSnap.eventCount == 2
      && truncSnap.jsonEventCount == 2 && truncSnap.invalidEventCount == 0
      && truncSnap.usageEventCount == 1 && truncSnap.trailingUsage
      && truncSnap.observedModel == some "gpt-syn-chat"
      && !truncSnap.pendingEventAtEnd)
    s!"truncation: snapshot {repr truncSnap}"
  ensure (observeContent t3.state == ({ text := "", toolCalls := [] } : StreamContent))
    s!"truncation: late content accumulated {repr (observeContent t3.state)}"
  ensure (truncSnap.usage.availability == .partial
      && truncSnap.usage.input == .known 3
      && truncSnap.usage.output == .known 2
      && truncSnap.usage.totalReported == .known 5
      && truncSnap.usage.cacheRead == .missing
      && truncSnap.usage.cacheWrite == .missing
      && truncSnap.usage.reasoning == .missing
      && truncSnap.usage.nativeExtras == [])
    s!"truncation: usage {repr truncSnap.usage}"
  ensure (classifyCleanEnd truncSnap == .success)
    s!"truncation after [DONE]: outcome {repr (classifyCleanEnd truncSnap)}"
  let lateOnlyChunk := (lateEvent ++ malformedLate).toUTF8
  let t4 := observeChunkProgress truncLimits t2.state lateOnlyChunk
  let truncEofSnap := observeEnd t4.state
  ensure (t4.acceptedBytes == lateOnlyChunk.size && t4.breach == none)
    s!"truncation without [DONE]: progress {t4.acceptedBytes} {repr t4.breach}"
  ensure (truncEofSnap.observationTruncated && truncEofSnap.breach == none
      && !truncEofSnap.done && truncEofSnap.eventCount == 2
      && truncEofSnap.jsonEventCount == 2 && truncEofSnap.invalidEventCount == 0
      && truncEofSnap.usageEventCount == 1
      && truncEofSnap.usage.availability == .partial
      && truncEofSnap.usage.input == .known 3
      && classifyCleanEnd truncEofSnap == .truncated)
    s!"truncation without [DONE]: snapshot {repr truncEofSnap}"

  -- 4. Malformed events and dangling events retain facts without breaching.
  let malformedStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"kept\"}}]}\n\n" ++
    "data: not-json\n\n" ++
    "data: [1,2]\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n"
  ensure (containsSubstr malformedStream "not-json"
      && containsSubstr malformedStream "[1,2]")
    "malformed stream control: raw stream lacks malformed marker spellings"
  let (malformedSnap, malformedContent) :=
    observeOpenAI StreamLimits.default [malformedStream.toUTF8]
  ensure (malformedContent.text == "kept"
      && malformedSnap.observedModel == some "gpt-syn-chat"
      && malformedSnap.finishReason == some "stop"
      && malformedSnap.done)
    s!"malformed events: facts {repr malformedContent} {repr malformedSnap}"
  ensure (malformedSnap.eventCount == 5 && malformedSnap.jsonEventCount == 2
      && malformedSnap.invalidEventCount == 2 && malformedSnap.breach == none
      && !malformedSnap.observationTruncated && !malformedSnap.pendingEventAtEnd)
    s!"malformed events: counts {repr malformedSnap}"
  ensure (classifyCleanEnd malformedSnap == .malformedStream)
    s!"malformed events: outcome {repr (classifyCleanEnd malformedSnap)}"

  let danglingStream := "data: {\"model\":\"gpt-syn-chat\"}"
  let (danglingSnap, danglingContent) :=
    observeOpenAI StreamLimits.default [danglingStream.toUTF8]
  ensure (!danglingSnap.done && danglingSnap.pendingEventAtEnd
      && danglingSnap.eventCount == 0 && danglingSnap.jsonEventCount == 0
      && danglingSnap.observedModel == none && danglingContent.text == ""
      && danglingSnap.observedBytes == danglingStream.toUTF8.size)
    s!"dangling event: snapshot {repr danglingSnap} {repr danglingContent}"
  ensure (classifyCleanEnd danglingSnap == .truncated)
    "dangling event: not truncated"

  let validPrefixEvent :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"kept\"},\"finish_reason\":\"stop\"}]}\n\n"
  let partialStream := validPrefixEvent ++ "data: {\"model\":\"late\"}"
  let (partialSnap, partialContent) :=
    observeOpenAI StreamLimits.default [partialStream.toUTF8]
  ensure (!partialSnap.done && partialSnap.pendingEventAtEnd
      && partialSnap.eventCount == 1 && partialSnap.jsonEventCount == 1
      && partialSnap.observedModel == some "gpt-syn-chat"
      && partialSnap.finishReason == some "stop"
      && partialContent.text == "kept")
    s!"partial event at end: {repr partialSnap} {repr partialContent}"
  ensure (classifyCleanEnd partialSnap == .truncated)
    "partial event at end: not truncated"

  -- 5. Payload-free in-band error snapshot and bounded code/type extraction.
  let errorMarker := "synthetic-provider-message-marker-c17b"
  let errorStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"error\":{\"message\":\"" ++ errorMarker ++
    "\",\"type\":\"syn_error_type\",\"code\":\"syn_error_code\"}}\n\n" ++
    "data: [DONE]\n\n"
  ensure (containsSubstr errorStream errorMarker)
    "error stream control: raw stream lacks synthetic provider message marker"
  ensure (containsSubstr ("probe " ++ errorMarker ++ " end") errorMarker)
    "error marker detector control: known containing probe did not match"
  let (errorSnap, _) := observeOpenAI StreamLimits.default [errorStream.toUTF8]
  ensure (errorSnap.sawErrorEvent
      && errorSnap.errorEventType == some "syn_error_type"
      && errorSnap.errorEventCode == some "syn_error_code"
      && errorSnap.done && errorSnap.observedModel == some "gpt-syn-chat")
    s!"provider error: snapshot {repr errorSnap}"
  ensure (classifyCleanEnd errorSnap == .providerError none (some "syn_error_code"))
    s!"provider error: outcome {repr (classifyCleanEnd errorSnap)}"
  ensure (!containsSubstr (reprStr errorSnap) errorMarker)
    "provider error: snapshot rendering exposed provider message"

  let typeOnlyMarker := "synthetic-hidden-message-type-only"
  let typeOnlyStream :=
    "data: {\"error\":{\"message\":\"" ++ typeOnlyMarker ++
    "\",\"type\":\"syn_type_only\"}}\n\n"
  ensure (containsSubstr typeOnlyStream typeOnlyMarker)
    "type-only error control: raw stream lacks synthetic message marker"
  ensure (containsSubstr ("probe " ++ typeOnlyMarker ++ " end") typeOnlyMarker)
    "type-only marker detector control: known containing probe did not match"
  let (typeOnlySnap, _) := observeOpenAI StreamLimits.default [typeOnlyStream.toUTF8]
  ensure (typeOnlySnap.errorEventCode == none
      && typeOnlySnap.errorEventType == some "syn_type_only"
      && classifyCleanEnd typeOnlySnap == .providerError none (some "syn_type_only"))
    s!"provider error type only: {repr typeOnlySnap}"
  ensure (!containsSubstr (reprStr typeOnlySnap) typeOnlyMarker)
    "provider error type only: snapshot rendering exposed provider message"

  let longCode := String.ofList (List.replicate 300 'c')
  let boundedCode := String.ofList (List.replicate 256 'c')
  ensure (longCode.length == 300 && boundedCode.length == 256)
    s!"long code control: lengths {longCode.length} and {boundedCode.length}"
  let longCodeStream := "data: {\"error\":{\"code\":\"" ++ longCode ++ "\"}}\n\n"
  ensure (containsSubstr longCodeStream longCode)
    "long code control: raw stream lacks long code spelling"
  let (longCodeSnap, _) := observeOpenAI StreamLimits.default [longCodeStream.toUTF8]
  ensure (longCodeSnap.errorEventCode == some boundedCode
      && classifyCleanEnd longCodeSnap == .providerError none (some boundedCode))
    s!"long code: snapshot {repr longCodeSnap}"

  -- 6. classifyCleanEnd precedence: breach > error > malformed > success > truncated.
  let errorMalformedStream :=
    "data: {\"error\":{\"code\":\"syn_error_wins\"}}\n\n" ++
    "data: not-json\n\n" ++
    "data: [DONE]\n\n"
  let (errorMalformedSnap, _) :=
    observeOpenAI StreamLimits.default [errorMalformedStream.toUTF8]
  ensure (errorMalformedSnap.invalidEventCount == 1 && errorMalformedSnap.done)
    s!"provider error beats malformed: snapshot {repr errorMalformedSnap}"
  ensure (classifyCleanEnd errorMalformedSnap
      == .providerError none (some "syn_error_wins"))
    s!"provider error beats malformed: outcome {repr (classifyCleanEnd errorMalformedSnap)}"

  let errorBeforeBreachText := "data: {\"error\":{\"code\":\"syn_b\"}}\n\n"
  let errorBeforeBreachBytes := errorBeforeBreachText.toUTF8
  let errorBreachLimit := errorBeforeBreachBytes.size
  let errorBreachLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := errorBreachLimit }
  let e1 := observeChunkProgress errorBreachLimits observeStart errorBeforeBreachBytes
  ensure (e1.acceptedBytes == errorBeforeBreachBytes.size && e1.breach == none)
    s!"error before breach: first event progress {e1.acceptedBytes} {repr e1.breach}"
  let errorBreachChunk :=
    ("data: " ++ String.ofList (List.replicate (errorBreachLimit + 20) 'x')).toUTF8
  let e2 := observeChunkProgress errorBreachLimits e1.state errorBreachChunk
  ensure (e2.acceptedBytes == errorBreachLimit
      && e2.breach == some (LimitBreach.pendingEventBytes (errorBreachLimit + 1) errorBreachLimit))
    s!"error before breach: progress {e2.acceptedBytes} {repr e2.breach}"
  let errorBreachSnap := observeEnd e2.state
  ensure (errorBreachSnap.sawErrorEvent && errorBreachSnap.errorEventCode == some "syn_b"
      && errorBreachSnap.breach
        == some (LimitBreach.pendingEventBytes (errorBreachLimit + 1) errorBreachLimit))
    s!"error before breach: snapshot {repr errorBreachSnap}"
  ensure (classifyCleanEnd errorBreachSnap
      == .limitBreach (LimitBreach.pendingEventBytes (errorBreachLimit + 1) errorBreachLimit))
    s!"error before breach: breach precedence outcome {repr (classifyCleanEnd errorBreachSnap)}"

  let (successSnap, _) := observeOpenAI StreamLimits.default ["data: [DONE]\n\n".toUTF8]
  ensure (successSnap.done && classifyCleanEnd successSnap == .success)
    s!"precedence success control: {repr successSnap}"
  let cleanEofStream :=
    "data: {\"model\":\"gpt-syn-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"eof\"}}]}\n\n"
  let (cleanEofSnap, _) :=
    observeOpenAI StreamLimits.default [cleanEofStream.toUTF8]
  ensure (!cleanEofSnap.done && !cleanEofSnap.pendingEventAtEnd
      && classifyCleanEnd cleanEofSnap == .truncated)
    s!"precedence clean EOF control: {repr cleanEofSnap}"
  let emptySnap := observeEnd observeStart
  ensure (!emptySnap.done && emptySnap.eventCount == 0
      && classifyCleanEnd emptySnap == .truncated)
    s!"precedence empty stream control: {repr emptySnap}"
  ensure (classifyCleanEnd malformedSnap != .success
      && classifyCleanEnd errorSnap != .malformedStream
      && classifyCleanEnd errorSnap != .success)
    "precedence discrimination controls failed"

  -- 7. DeepSeek observer over fixtures and provider-specific usage fields is unchanged.
  let root ← findRepoRoot (← IO.currentDir) 16
  let dsFinalBytes ← readFixtureBytes root "stream_final_usage.sse"
  let dsFinalSnap := observeDeepSeek [dsFinalBytes]
  ensure (dsFinalSnap.done && Llm.DeepSeek.classifyCleanEnd dsFinalSnap == .success
      && dsFinalSnap.eventCount == 4 && dsFinalSnap.jsonEventCount == 3
      && dsFinalSnap.usageEventCount == 1 && dsFinalSnap.trailingUsage
      && dsFinalSnap.usage.availability == .complete
      && dsFinalSnap.usage.input == .known 8
      && dsFinalSnap.usage.output == .known 4
      && dsFinalSnap.usage.totalReported == .known 12)
    s!"DeepSeek observer fixture control: {repr dsFinalSnap}"
  let dsTextToolBytes ← readFixtureBytes root "stream_text_tool_deltas.sse"
  let dsTextToolSnap := observeDeepSeek [dsTextToolBytes]
  ensure (dsTextToolSnap.done
      && Llm.DeepSeek.classifyCleanEnd dsTextToolSnap == .success
      && dsTextToolSnap.eventCount == 7 && dsTextToolSnap.jsonEventCount == 6
      && dsTextToolSnap.usageEventCount == 1
      && dsTextToolSnap.usage.availability == .complete
      && dsTextToolSnap.usage.input == .known 11
      && dsTextToolSnap.usage.output == .known 7
      && dsTextToolSnap.usage.totalReported == .known 18)
    s!"DeepSeek observer text/tool fixture control: {repr dsTextToolSnap}"
  let dsFactsStream :=
    "data: {\"model\":\"deepseek-syn\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ds\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":2,\"total_tokens\":9,\"prompt_cache_hit_tokens\":4,\"prompt_cache_miss_tokens\":1,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: [DONE]\n\n"
  ensure (containsSubstr dsFactsStream "prompt_cache_hit_tokens"
      && containsSubstr dsFactsStream "reasoning_tokens")
    "DeepSeek facts control: raw stream lacks cache/reasoning marker spellings"
  let dsFactsBytes := dsFactsStream.toUTF8
  let dsFactsSnap := observeDeepSeek [dsFactsBytes]
  ensure (dsFactsSnap.done && dsFactsSnap.usage.availability == .complete
      && dsFactsSnap.usage.input == .known 7
      && dsFactsSnap.usage.output == .known 2
      && dsFactsSnap.usage.totalReported == .known 9
      && dsFactsSnap.usage.cacheRead == .known 4
      && dsFactsSnap.usage.cacheWrite == .missing
      && dsFactsSnap.usage.reasoning == .known 2
      && dsFactsSnap.usage.nativeExtras == [("prompt_cache_miss_tokens", 1)])
    s!"DeepSeek observer cache/reasoning control: {repr dsFactsSnap}"
  let (dsFactsOpenAI, dsFactsContent) := observeOpenAI StreamLimits.default [dsFactsBytes]
  ensure (dsFactsContent.text == "ds" && dsFactsOpenAI.done
      && dsFactsOpenAI.usage.availability == .complete
      && dsFactsOpenAI.usage.input == .known 7
      && dsFactsOpenAI.usage.output == .known 2
      && dsFactsOpenAI.usage.totalReported == .known 9
      && dsFactsOpenAI.usage.cacheRead == .missing
      && dsFactsOpenAI.usage.cacheWrite == .missing
      && dsFactsOpenAI.usage.reasoning == .missing
      && dsFactsOpenAI.usage.nativeExtras == [])
    s!"OpenAI observer mapping on provider fields: {repr dsFactsOpenAI.usage}"

  -- 8. P2 OpenAI admission, planning and finite classification controls remain unchanged.
  let openaiProvider ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openaiProvider == "openai")
    "provider control: ofString openai wire name differs from openai"
  let streamBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai admission control\"}]}"
  let admitted ← expectOk "openai stream admission" (Llm.OpenAI.admit RequestLimits.default {
    provider := openaiProvider
    operation := .chatCompletions
    body := streamBody.toUTF8
    nativeHeaders := []
  })
  let admittedSummary := Llm.Request.summary admitted
  ensure (admittedSummary.provider == openaiProvider
      && ProviderId.value admittedSummary.provider == "openai"
      && admittedSummary.operation == .chatCompletions
      && admittedSummary.requestedModel == "gpt-syn-chat"
      && admittedSummary.mode == .stream
      && admittedSummary.bodyBytesCount == streamBody.toUTF8.size
      && admittedSummary.nativeHeaderCount == 0)
    s!"openai admission invariance: summary {repr admittedSummary}"

  let badBody := "{\"model\":\"gpt-syn-chat\",\"messages\":["
  match Llm.OpenAI.admit RequestLimits.default {
      provider := openaiProvider
      operation := .chatCompletions
      body := badBody.toUTF8
      nativeHeaders := []
    } with
  | .ok _ =>
      throw <| IO.userError "openai admission invariance: invalid JSON was accepted"
  | .error error =>
      ensure (error.code == .invalidJson && error.param == none)
        s!"openai admission invariance: expected invalidJson with no param, got {error.code.wireName} param {repr error.param}"

  let mainIdName := "deploy-syn-openai"
  let mainOrigin := "https://upstream.invalid"
  let mainCredRef := "env:SYNTHETIC_OPENAI_KEY"
  let deployment ← mkDeployment mainIdName openaiProvider .chatCompletions "gpt-syn-chat"
    none mainOrigin mainCredRef none
  let registry ← expectOk "deployment registry" (DeploymentRegistry.ofList [deployment])
  let planned ← expectOk "openai stream plan" (Llm.OpenAI.plan registry admitted)
  ensure (DeploymentId.value (Llm.OpenAI.deploymentId planned) == mainIdName
      && DeploymentId.value (Llm.OpenAI.deploymentId planned) == DeploymentId.value deployment.id)
    s!"openai plan invariance: deployment id {DeploymentId.value (Llm.OpenAI.deploymentId planned)}, expected {mainIdName}"
  ensure (Llm.OpenAI.requestedModel planned == "gpt-syn-chat"
      && Llm.OpenAI.requestedModel planned == admittedSummary.requestedModel)
    s!"openai plan invariance: requested model {Llm.OpenAI.requestedModel planned}"
  ensure (Llm.OpenAI.upstreamModel planned == Llm.OpenAI.requestedModel planned)
    s!"openai plan invariance: upstream model {Llm.OpenAI.upstreamModel planned}, expected requested model {Llm.OpenAI.requestedModel planned}"
  ensure (Llm.OpenAI.mode planned == .stream
      && Llm.OpenAI.mode planned == admittedSummary.mode)
    s!"openai plan invariance: mode {repr (Llm.OpenAI.mode planned)}"
  ensure (Origin.render (Llm.OpenAI.origin planned) == mainOrigin
      && Origin.render (Llm.OpenAI.origin planned) == Origin.render deployment.origin)
    s!"openai plan invariance: origin {Origin.render (Llm.OpenAI.origin planned)}"
  ensure (Llm.OpenAI.apiVersion planned == none
      && Llm.OpenAI.apiVersion planned == deployment.apiVersion)
    s!"openai plan invariance: apiVersion {repr (Llm.OpenAI.apiVersion planned)}"
  ensure (credentialRefLabel (Llm.OpenAI.credentialRef planned) == mainCredRef
      && credentialRefLabel (Llm.OpenAI.credentialRef planned)
        == credentialRefLabel deployment.credentialRef)
    s!"openai plan invariance: credentialRef {credentialRefLabel (Llm.OpenAI.credentialRef planned)}"
  ensure (Llm.OpenAI.usageRole planned == .owner
      && Llm.OpenAI.usageRole planned == deployment.usageRole)
    s!"openai plan invariance: usageRole {repr (Llm.OpenAI.usageRole planned)}"
  ensure (Llm.OpenAI.bodyBytesCount planned == streamBody.toUTF8.size
      && Llm.OpenAI.bodyBytesCount planned == admittedSummary.bodyBytesCount)
    s!"openai plan invariance: bodyBytesCount {Llm.OpenAI.bodyBytesCount planned}"
  let plannedSummary := Llm.OpenAI.summary planned
  ensure (plannedSummary.provider == openaiProvider
      && ProviderId.value plannedSummary.provider == "openai"
      && plannedSummary.operation == .chatCompletions
      && plannedSummary.requestedModel == admittedSummary.requestedModel
      && plannedSummary.mode == admittedSummary.mode
      && plannedSummary.bodyBytesCount == admittedSummary.bodyBytesCount
      && plannedSummary.nativeHeaderCount == admittedSummary.nativeHeaderCount)
    s!"openai plan invariance: summary {repr plannedSummary}"

  let finiteBody :=
    "{\"id\":\"chatcmpl-syn-finite\",\"model\":\"gpt-syn-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"syn finite\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8,\"prompt_tokens_details\":{\"cached_tokens\":2},\"completion_tokens_details\":{\"reasoning_tokens\":1}}}"
  ensure (containsSubstr finiteBody "cached_tokens"
      && containsSubstr finiteBody "reasoning_tokens")
    "finite usage control: raw body lacks cache/reasoning field spellings"
  let finiteResult := classifyFinite 200 finiteBody.toUTF8
  ensure (finiteResult.outcome == .success
      && finiteResult.snapshot.observedModel == some "gpt-syn-chat"
      && finiteResult.snapshot.finishReason == some "stop"
      && finiteResult.snapshot.usage.availability == .complete
      && finiteResult.snapshot.usage.input == .known 5
      && finiteResult.snapshot.usage.output == .known 3
      && finiteResult.snapshot.usage.totalReported == .known 8
      && finiteResult.snapshot.usage.cacheRead == .known 2
      && finiteResult.snapshot.usage.cacheWrite == .missing
      && finiteResult.snapshot.usage.reasoning == .known 1
      && finiteResult.snapshot.usage.nativeExtras == []
      && finiteResult.snapshot.observedBytes == finiteBody.toUTF8.size)
    s!"P2 finite control: {repr finiteResult}"

  let finiteErrorMarker := "synthetic-finite-hidden-message"
  let finiteErrorBody :=
    "{\"error\":{\"message\":\"" ++ finiteErrorMarker ++
    "\",\"type\":\"syn_finite_type\",\"code\":\"syn_finite_code\"}}"
  ensure (containsSubstr finiteErrorBody finiteErrorMarker)
    "finite error control: raw body lacks synthetic message marker"
  ensure (containsSubstr ("probe " ++ finiteErrorMarker ++ " end") finiteErrorMarker)
    "finite error marker detector control: known containing probe did not match"
  let finiteErrorResult := classifyFinite 200 finiteErrorBody.toUTF8
  ensure (finiteErrorResult.outcome == .providerError none (some "syn_finite_code")
      && finiteErrorResult.snapshot.sawErrorEvent
      && finiteErrorResult.snapshot.errorEventType == some "syn_finite_type"
      && finiteErrorResult.snapshot.errorEventCode == some "syn_finite_code")
    s!"P2 finite error control: {repr finiteErrorResult}"
  ensure (!containsSubstr (reprStr finiteErrorResult.snapshot) finiteErrorMarker)
    "P2 finite error: snapshot rendering exposed provider message"

  let finiteMalformed :=
    classifyFinite 200 "{\"model\":\"gpt-syn-chat\",\"choices\":[".toUTF8
  ensure (finiteMalformed.outcome == .malformedStream)
    s!"P2 finite malformed control: {repr finiteMalformed}"

  IO.println "C17b: PASS"
