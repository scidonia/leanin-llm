import Llm

open Llm.Limits
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def bytesOfList (xs : List UInt8) : ByteArray :=
  ByteArray.mk xs.toArray

def utf8Of (name : String) (bytes : ByteArray) : IO String := do
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{name}: fixture is not valid UTF-8"

def observeChunks (limits : StreamLimits) (chunks : List ByteArray) :
    Llm.DeepSeek.ObserveSnapshot :=
  let rec go (state : Llm.DeepSeek.ObserveState) (rest : List ByteArray) :
      Llm.DeepSeek.ObserveSnapshot :=
    match rest with
    | [] => Llm.DeepSeek.observeEnd state
    | chunk :: more => go (Llm.DeepSeek.observeChunk limits state chunk) more
  go Llm.DeepSeek.observeStart chunks

def fixedChunks (size : Nat) (stream : ByteArray) : List ByteArray :=
  let xs := stream.toList
  if size == 0 || xs.isEmpty then [stream]
  else
    (List.range ((xs.length + size - 1) / size)).map (fun k =>
      bytesOfList ((xs.drop (k * size)).take size))

def byteChunks (stream : ByteArray) : List ByteArray :=
  stream.toList.map (fun b => bytesOfList [b])

def checkInvariance (name : String) (bytes : ByteArray)
    (expectedObserved : Nat) : IO Llm.DeepSeek.ObserveSnapshot := do
  let base := observeChunks StreamLimits.default [bytes]
  ensure (base.breach == none) s!"{name}: unexpected breach {repr base.breach}"
  ensure (!base.pendingEventAtEnd) s!"{name}: pendingEventAtEnd is true"
  ensure (base.observedBytes == expectedObserved)
    s!"{name}: observedBytes {base.observedBytes}, expected {expectedObserved}"
  for chunks in [byteChunks bytes, fixedChunks 2 bytes, fixedChunks 3 bytes,
      fixedChunks 5 bytes, fixedChunks 7 bytes] do
    let snapshot := observeChunks StreamLimits.default chunks
    ensure (snapshot == base)
      s!"{name}: snapshot differs across chunk partitions"
  pure base

def checkFacts (name : String) (snap : Llm.DeepSeek.ObserveSnapshot)
    (model : Option String) (finishReason : Option String) (done : Bool)
    (eventCount jsonEventCount invalidEventCount usageEventCount : Nat)
    (trailingUsage sawErrorEvent : Bool) : IO Unit := do
  ensure (snap.observedModel == model)
    s!"{name}: model {repr snap.observedModel}, expected {repr model}"
  ensure (snap.finishReason == finishReason)
    s!"{name}: finishReason {repr snap.finishReason}, expected {repr finishReason}"
  ensure (snap.done == done) s!"{name}: done {snap.done}, expected {done}"
  ensure (snap.eventCount == eventCount)
    s!"{name}: eventCount {snap.eventCount}, expected {eventCount}"
  ensure (snap.jsonEventCount == jsonEventCount)
    s!"{name}: jsonEventCount {snap.jsonEventCount}, expected {jsonEventCount}"
  ensure (snap.invalidEventCount == invalidEventCount)
    s!"{name}: invalidEventCount {snap.invalidEventCount}, expected {invalidEventCount}"
  ensure (snap.usageEventCount == usageEventCount)
    s!"{name}: usageEventCount {snap.usageEventCount}, expected {usageEventCount}"
  ensure (snap.trailingUsage == trailingUsage)
    s!"{name}: trailingUsage {snap.trailingUsage}, expected {trailingUsage}"
  ensure (snap.sawErrorEvent == sawErrorEvent)
    s!"{name}: sawErrorEvent {snap.sawErrorEvent}, expected {sawErrorEvent}"
  if !sawErrorEvent then
    ensure (snap.errorEventType == none && snap.errorEventCode == none)
      s!"{name}: unexpected error event fields {repr snap.errorEventType} {repr snap.errorEventCode}"

def checkClass (name : String) (snap : Llm.DeepSeek.ObserveSnapshot)
    (expected : Llm.Lifecycle.AttemptOutcome) : IO Unit := do
  let actual := Llm.DeepSeek.classifyCleanEnd snap
  ensure (actual == expected)
    s!"{name}: classification {repr actual}, expected {repr expected}"

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

def loadFixture (dir : System.FilePath) (name : String) : IO ByteArray := do
  let bytes ← IO.FS.readBinFile (pathOf dir name)
  ensure (!bytes.isEmpty) s!"{name}: fixture is empty"
  pure bytes

def checkFixture (dir : System.FilePath) (name : String) (ignoredBytes : Nat)
    (model : Option String) (finishReason : Option String) (done : Bool)
    (eventCount jsonEventCount invalidEventCount usageEventCount : Nat)
    (trailingUsage sawErrorEvent : Bool) :
    IO Llm.DeepSeek.ObserveSnapshot := do
  let bytes ← loadFixture dir name
  ensure (bytes.size >= ignoredBytes) s!"{name}: fixture too short"
  let snap ← checkInvariance name bytes (bytes.size - ignoredBytes)
  checkFacts name snap model finishReason done eventCount jsonEventCount
    invalidEventCount usageEventCount trailingUsage sawErrorEvent
  pure snap

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let responseDir := pathOf repoRoot "tests/fixtures/responses"

  let textDone ← checkFixture responseDir "text_done.sse" 0
    (some "deepseek-chat") (some "stop") true 5 4 0 1 true false
  checkClass "text_done.sse" textDone .success

  let toolDone ← checkFixture responseDir "tool_call_deltas.sse" 0
    (some "deepseek-chat") (some "tool_calls") true 6 5 0 1 true false
  checkClass "tool_call_deltas.sse" toolDone .success

  let reasoning ← checkFixture responseDir "reasoning.sse" 0
    (some "deepseek-reasoner") (some "stop") true 5 4 0 1 true false
  checkClass "reasoning.sse" reasoning .success

  let trailing ← checkFixture responseDir "trailing_usage.sse" 0
    (some "deepseek-chat") (some "stop") true 3 2 0 1 true false
  checkClass "trailing_usage.sse" trailing .success

  let cacheReasoning ← checkFixture responseDir "usage_cache_reasoning.sse" 0
    (some "deepseek-reasoner") (some "stop") true 3 2 0 1 true false
  checkClass "usage_cache_reasoning.sse" cacheReasoning .success

  let missingUsage ← checkFixture responseDir "missing_usage_clean.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "missing_usage_clean.sse" missingUsage .success

  let zeros ← checkFixture responseDir "usage_zeros.sse" 0
    (some "deepseek-chat") (some "stop") true 3 2 0 1 true false
  checkClass "usage_zeros.sse" zeros .success

  let repeated ← checkFixture responseDir "repeated_usage.sse" 0
    (some "deepseek-chat") (some "length") true 4 3 0 2 true false
  checkClass "repeated_usage.sse" repeated .success

  let truncated ← checkFixture responseDir "truncated_no_done.sse" 0
    (some "deepseek-chat") (some "stop") false 2 2 0 1 true false
  checkClass "truncated_no_done.sse" truncated .truncated

  let providerError ← checkFixture responseDir "provider_error.sse" 0
    (some "deepseek-chat") none true 3 2 0 0 false true
  ensure (providerError.errorEventType == some "server_error")
    s!"provider_error.sse: errorEventType {repr providerError.errorEventType}"
  ensure (providerError.errorEventCode == some "overloaded")
    s!"provider_error.sse: errorEventCode {repr providerError.errorEventCode}"
  let errorBytes ← loadFixture responseDir "provider_error.sse"
  let errorText ← utf8Of "provider_error.sse" errorBytes
  let errorMarker := "synthetic provider failure payload"
  ensure (containsSubstr errorText errorMarker)
    "provider_error.sse: raw fixture lacks provider failure payload control"
  ensure (!containsSubstr (s!"{repr providerError}") errorMarker)
    "provider_error.sse: snapshot rendering exposes provider failure payload"
  checkClass "provider_error.sse" providerError (.providerError none (some "overloaded"))

  let malformed ← checkFixture responseDir "malformed_event.sse" 0
    (some "deepseek-chat") (some "stop") true 5 1 3 0 false false
  checkClass "malformed_event.sse" malformed .malformedStream

  let splitUtf8 ← checkFixture responseDir "split_utf8.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "split_utf8.sse" splitUtf8 .success

  let splitCr ← checkFixture responseDir "split_cr.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "split_cr.sse" splitCr .success

  let splitLf ← checkFixture responseDir "split_lf.sse" 0
    (some "deepseek-reasoner") (some "stop") true 2 1 0 0 false false
  checkClass "split_lf.sse" splitLf .success

  let splitCrlf ← checkFixture responseDir "split_crlf.sse" 1
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "split_crlf.sse" splitCrlf .success

  let comments ← checkFixture responseDir "comments.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "comments.sse" comments .success

  let multiData ← checkFixture responseDir "multi_data.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "multi_data.sse" multiData .success

  let emptyRecords ← checkFixture responseDir "empty_records.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkClass "empty_records.sse" emptyRecords .success

  IO.println "C9d: PASS"
