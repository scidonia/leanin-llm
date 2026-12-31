import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Usage
open Llm.Request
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

/-- Locate the repository root by walking up from the current directory until the fixture
corpus directory is found. -/
partial def findRepoRoot (start : System.FilePath) (fuel : Nat) : IO System.FilePath := do
  if ← System.FilePath.isDir (start / "tests" / "fixtures" / "requests") then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

def listFixtureNames (dir : System.FilePath) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  pure (entries.toList.map (fun entry => entry.fileName))

def checkFixtureListing (area : String) (actual expected : List String) : IO Unit := do
  ensure (!expected.isEmpty) s!"{area}: expected fixture list is empty"
  ensure (expected.length == actual.length)
    s!"{area}: expected {expected.length} fixtures, found {actual.length}: {repr actual}"
  for name in expected do
    ensure (actual.contains name) s!"{area}: missing fixture {name}"
  for name in actual do
    ensure (expected.contains name) s!"{area}: unexpected fixture {name}"

def readFixture (root : System.FilePath) (sub name : String) : IO ByteArray := do
  let bytes ← IO.FS.readBinFile (root / "tests" / "fixtures" / sub / name)
  ensure (!bytes.isEmpty) s!"{sub}/{name}: fixture is empty"
  pure bytes

def loadFixtures (root : System.FilePath) (sub : String) (names : List String) :
    IO (List (String × ByteArray)) := do
  names.mapM (fun name => do
    let bytes ← readFixture root sub name
    pure (name, bytes))

def lookupFixture (fixtures : List (String × ByteArray)) (name : String) : IO ByteArray := do
  match fixtures.find? (fun (fixtureName, _) => fixtureName == name) with
  | some (_, bytes) => pure bytes
  | none => throw <| IO.userError s!"fixture not loaded: {name}"

def expectedRequestNames : List String := [
  "text_stream.json",
  "finite_stream_false.json",
  "finite_stream_omitted.json",
  "unknown_inert_extensions.json",
  "escaped_duplicate_key.json",
  "duplicate_nested_key.json",
  "non_object_root.json",
  "routing_override.json",
  "privileged_mode.json",
  "trailing_whitespace.json",
  "utf8_extension.json"
]

def expectedResponseNames : List String := [
  "text_done.sse",
  "tool_call_deltas.sse",
  "reasoning.sse",
  "trailing_usage.sse",
  "usage_cache_reasoning.sse",
  "missing_usage_clean.sse",
  "usage_zeros.sse",
  "repeated_usage.sse",
  "truncated_no_done.sse",
  "provider_error.sse",
  "malformed_event.sse",
  "split_utf8.sse",
  "split_cr.sse",
  "split_lf.sse",
  "split_crlf.sse",
  "comments.sse",
  "multi_data.sse",
  "empty_records.sse"
]

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def expectError {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: expected {code.wireName}, got {error.code.wireName}"
      ensure (error.param == param)
        s!"{name}: expected param {repr param}, got {repr error.param}"

def admitBytes (body : ByteArray) : Except Error ValidatedRequest :=
  Llm.Request.admit RequestLimits.default {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body
    nativeHeaders := []
  }

def requireCredential (secret : String) : IO Llm.DeepSeek.Credential :=
  expectOk "fixture credential" (Llm.DeepSeek.Credential.ofSecret secret)

def requireDeployment (idText model : String) : IO Deployment := do
  let id ← expectOk "deployment id" (DeploymentId.ofString idText)
  let origin ← expectOk "origin" (Origin.ofString "https://upstream.invalid")
  let ref ← expectOk "credential ref" (CredentialRef.ofString "env:SYNTHETIC_FIXTURE_KEY")
  pure {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := model
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := ref
    usageRole := .owner
  }

def checkAcceptedRequest (fixtures : List (String × ByteArray))
    (registry : DeploymentRegistry) (credential : Llm.DeepSeek.Credential)
    (name : String) (model : String) (mode : Mode)
    (payloadMarker : Option String := none) : IO Unit := do
  let bytes ← lookupFixture fixtures name
  let request ← expectOk s!"{name}: admission" (admitBytes bytes)
  let summaryValue := summary request
  ensure (summaryValue.provider == ProviderId.deepSeek) s!"{name}: provider"
  ensure (summaryValue.operation == .chatCompletions) s!"{name}: operation"
  ensure (summaryValue.requestedModel == model)
    s!"{name}: requested model {summaryValue.requestedModel}, expected {model}"
  ensure (summaryValue.mode == mode) s!"{name}: mode"
  ensure (summaryValue.bodyBytesCount == bytes.size)
    s!"{name}: summary body bytes {summaryValue.bodyBytesCount}, expected {bytes.size}"
  ensure (summaryValue.nativeHeaderCount == 0) s!"{name}: native header count"
  match payloadMarker with
  | some marker =>
      ensure (!containsSubstr (reprStr summaryValue) marker)
        s!"{name}: summary exposed payload marker"
  | none => pure ()
  let plan ← expectOk s!"{name}: plan" (Llm.DeepSeek.plan registry request)
  ensure (Llm.DeepSeek.requestedModel plan == model) s!"{name}: plan requested model"
  ensure (Llm.DeepSeek.upstreamModel plan == model) s!"{name}: plan upstream model"
  ensure (Llm.DeepSeek.mode plan == mode) s!"{name}: plan mode"
  ensure (Llm.DeepSeek.bodyBytesCount plan == bytes.size) s!"{name}: plan body bytes"
  ensure (Origin.render (Llm.DeepSeek.origin plan) == "https://upstream.invalid")
    s!"{name}: plan origin"
  let upstream ← expectOk s!"{name}: upstream"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)
  ensure (Llm.Request.method upstream == "POST") s!"{name}: upstream method"
  ensure (Llm.Request.origin upstream == "https://upstream.invalid") s!"{name}: upstream origin"
  ensure (Llm.Request.path upstream == "/chat/completions") s!"{name}: upstream path"
  ensure (Llm.Request.query upstream == none) s!"{name}: upstream query"
  ensure (Llm.Request.bodyBytes upstream == bytes) s!"{name}: upstream body bytes changed"
  let accept := match mode with
    | .stream => "text/event-stream"
    | .finite => "application/json"
  let expectedHeaders : List (String × String) := [
    ("Host", "upstream.invalid"),
    ("Authorization", "Bearer sk-synthetic-fixture-key"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString bytes.size),
    ("Accept", accept)
  ]
  ensure (Llm.Request.headers upstream == expectedHeaders)
    s!"{name}: upstream headers {repr (Llm.Request.headers upstream)}, expected {repr expectedHeaders}"

def checkRefusedRequest (fixtures : List (String × ByteArray)) (name : String)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  let bytes ← lookupFixture fixtures name
  expectError s!"{name}: admission" (admitBytes bytes) code param

def checkUsageFacts (name : String) (usage : UsageReport)
    (availability : UsageAvailability)
    (input output totalReported cacheRead cacheWrite reasoning : Count)
    (nativeExtras : List (String × Nat)) (derivedTotal : Count) : IO Unit := do
  ensure (usage.availability == availability)
    s!"{name}: usage availability {repr usage.availability}, expected {repr availability}"
  ensure (usage.input == input) s!"{name}: input {repr usage.input}, expected {repr input}"
  ensure (usage.output == output) s!"{name}: output {repr usage.output}, expected {repr output}"
  ensure (usage.totalReported == totalReported)
    s!"{name}: totalReported {repr usage.totalReported}, expected {repr totalReported}"
  ensure (usage.cacheRead == cacheRead)
    s!"{name}: cacheRead {repr usage.cacheRead}, expected {repr cacheRead}"
  ensure (usage.cacheWrite == cacheWrite)
    s!"{name}: cacheWrite {repr usage.cacheWrite}, expected {repr cacheWrite}"
  ensure (usage.reasoning == reasoning)
    s!"{name}: reasoning {repr usage.reasoning}, expected {repr reasoning}"
  ensure (usage.nativeExtras == nativeExtras)
    s!"{name}: nativeExtras {repr usage.nativeExtras}, expected {repr nativeExtras}"
  ensure (usage.derivedTotal == derivedTotal)
    s!"{name}: derivedTotal {repr usage.derivedTotal}, expected {repr derivedTotal}"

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

def checkResponseInvariance (name : String) (bytes : ByteArray)
    (expectedObservedBytes : Nat) : IO Llm.DeepSeek.ObserveSnapshot := do
  let base := observeChunks StreamLimits.default [bytes]
  ensure (base.breach == none) s!"{name}: unexpected breach {repr base.breach}"
  ensure (base.observedBytes == expectedObservedBytes)
    s!"{name}: observed bytes {base.observedBytes}, expected {expectedObservedBytes}"
  for chunks in [byteChunks bytes, fixedChunks 2 bytes, fixedChunks 3 bytes,
      fixedChunks 5 bytes, fixedChunks 7 bytes] do
    let snapshot := observeChunks StreamLimits.default chunks
    ensure (snapshot == base) s!"{name}: snapshot differs across chunk partitions"
  pure base

def checkStreamFacts (name : String) (snap : Llm.DeepSeek.ObserveSnapshot)
    (model : Option String) (finishReason : Option String) (done : Bool)
    (eventCount jsonEventCount invalidEventCount usageEventCount : Nat)
    (trailingUsage sawErrorEvent : Bool) : IO Unit := do
  ensure (snap.observedModel == model)
    s!"{name}: model {repr snap.observedModel}, expected {repr model}"
  ensure (snap.finishReason == finishReason)
    s!"{name}: finish reason {repr snap.finishReason}, expected {repr finishReason}"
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
  ensure (!snap.pendingEventAtEnd) s!"{name}: unexpected pending event at end"
  if !sawErrorEvent then
    ensure (snap.errorEventType == none && snap.errorEventCode == none)
      s!"{name}: unexpected error event fields"
  else
    pure ()

def checkResponseFixture (fixtures : List (String × ByteArray)) (name : String)
    (trailingIgnoredBytes : Nat) (model : Option String) (finishReason : Option String)
    (done : Bool) (eventCount jsonEventCount invalidEventCount usageEventCount : Nat)
    (trailingUsage sawErrorEvent : Bool) : IO Llm.DeepSeek.ObserveSnapshot := do
  let bytes ← lookupFixture fixtures name
  ensure (bytes.size >= trailingIgnoredBytes) s!"{name}: fixture too short"
  let expectedObserved := bytes.size - trailingIgnoredBytes
  let snap ← checkResponseInvariance name bytes expectedObserved
  checkStreamFacts name snap model finishReason done eventCount jsonEventCount
    invalidEventCount usageEventCount trailingUsage sawErrorEvent
  pure snap

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16
  let requestDirectory := root / "tests" / "fixtures" / "requests"
  let responseDirectory := root / "tests" / "fixtures" / "responses"
  let actualRequestNames ← listFixtureNames requestDirectory
  let actualResponseNames ← listFixtureNames responseDirectory
  checkFixtureListing "requests" actualRequestNames expectedRequestNames
  checkFixtureListing "responses" actualResponseNames expectedResponseNames
  let requestFixtures ← loadFixtures root "requests" expectedRequestNames
  let responseFixtures ← loadFixtures root "responses" expectedResponseNames
  ensure (requestFixtures.length == 11) s!"request fixture count {requestFixtures.length}"
  ensure (responseFixtures.length == 18) s!"response fixture count {responseFixtures.length}"

  -- Provenance note and non-vacuous synthetic corpus.
  let readme ← IO.FS.readFile (root / "tests" / "fixtures" / "README.md")
  ensure (!readme.isEmpty) "fixtures README is empty"
  for phrase in ["scidonia/sc-omp-proxy", "773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5",
      "hand-written synthetic", "https://upstream.invalid", "deepseek-chat",
      "deepseek-reasoner", "chatcmpl-syn-"] do
    ensure (containsSubstr readme phrase)
      s!"fixtures README missing provenance phrase: {phrase}"
  let forbiddenTokens := ["Bearer ", "sk-", "api.deepseek.com"]
  let detectorControl := "Authorization: Bearer sk-synthetic-probe api.deepseek.com"
  for token in forbiddenTokens do
    ensure (containsSubstr detectorControl token)
      s!"forbidden token detector control failed for {token}"
  for (name, bytes) in requestFixtures ++ responseFixtures do
    let text ← utf8Of name bytes
    for token in forbiddenTokens do
      ensure (!containsSubstr text token) s!"{name}: contains forbidden fixture token {token}"

  -- Request fixtures: exact bytes, admission, planning and fresh allowlisted upstream requests.
  let trailingBytes ← lookupFixture requestFixtures "trailing_whitespace.json"
  let trailingList := trailingBytes.toList
  ensure (trailingList.length >= 4) "trailing_whitespace.json: fixture too short"
  ensure (trailingList.drop (trailingList.length - 4) == [0x20, 0x09, 0x0D, 0x0A])
    "trailing_whitespace.json: fixture does not end with space tab CR LF"
  let escapedBytes ← lookupFixture requestFixtures "escaped_duplicate_key.json"
  let escapedText ← utf8Of "escaped_duplicate_key.json" escapedBytes
  let escapedNeedle := String.ofList
    (Char.ofNat 92 :: ['u', '0', '0', '6', 'd', 'o', 'd', 'e', 'l'])
  ensure (containsSubstr escapedText escapedNeedle)
    "escaped_duplicate_key.json: fixture lacks escaped key spelling"
  let streamBytes ← lookupFixture requestFixtures "text_stream.json"
  let streamText ← utf8Of "text_stream.json" streamBytes
  ensure (containsSubstr streamText "stream" && containsSubstr streamText "true")
    "text_stream.json: fixture does not carry stream true"
  let falseBytes ← lookupFixture requestFixtures "finite_stream_false.json"
  let falseText ← utf8Of "finite_stream_false.json" falseBytes
  ensure (containsSubstr falseText "stream" && containsSubstr falseText "false")
    "finite_stream_false.json: fixture does not carry stream false"
  let omittedBytes ← lookupFixture requestFixtures "finite_stream_omitted.json"
  let omittedText ← utf8Of "finite_stream_omitted.json" omittedBytes
  ensure (!containsSubstr omittedText "stream")
    "finite_stream_omitted.json: fixture carries a stream field"
  let routingBytes ← lookupFixture requestFixtures "routing_override.json"
  let routingText ← utf8Of "routing_override.json" routingBytes
  ensure (containsSubstr routingText "base_url")
    "routing_override.json: fixture lacks base_url"
  let privilegedBytes ← lookupFixture requestFixtures "privileged_mode.json"
  let privilegedText ← utf8Of "privileged_mode.json" privilegedBytes
  ensure (containsSubstr privilegedText "web_search")
    "privileged_mode.json: fixture lacks web_search"
  let nonObjectBytes ← lookupFixture requestFixtures "non_object_root.json"
  let nonObjectText ← utf8Of "non_object_root.json" nonObjectBytes
  ensure (nonObjectText.startsWith "[" && !nonObjectText.startsWith "{")
    "non_object_root.json: fixture root is not a non-object"
  let utf8Bytes ← lookupFixture requestFixtures "utf8_extension.json"
  let utf8Text ← utf8Of "utf8_extension.json" utf8Bytes
  ensure (containsSubstr utf8Text "héllo ✓ 😀" && containsSubstr utf8Text "synthetic-ünicode-marker")
    "utf8_extension.json: fixture lacks UTF-8 payload"

  let chatDeployment ← requireDeployment "deploy-syn-chat" "deepseek-chat"
  let reasonerDeployment ← requireDeployment "deploy-syn-reasoner" "deepseek-reasoner"
  let registry ← expectOk "fixture registry"
    (DeploymentRegistry.ofList [chatDeployment, reasonerDeployment])
  let credential ← requireCredential "sk-synthetic-fixture-key"

  checkAcceptedRequest requestFixtures registry credential "text_stream.json"
    "deepseek-chat" .stream
  checkAcceptedRequest requestFixtures registry credential "finite_stream_false.json"
    "deepseek-chat" .finite
  checkAcceptedRequest requestFixtures registry credential "finite_stream_omitted.json"
    "deepseek-chat" .finite
  checkAcceptedRequest requestFixtures registry credential "unknown_inert_extensions.json"
    "deepseek-reasoner" .stream (some "inert-extension-marker")
  checkAcceptedRequest requestFixtures registry credential "trailing_whitespace.json"
    "deepseek-chat" .stream
  checkAcceptedRequest requestFixtures registry credential "utf8_extension.json"
    "deepseek-chat" .finite (some "synthetic-ünicode-marker")
  checkRefusedRequest requestFixtures "escaped_duplicate_key.json" .duplicateJsonKey
  checkRefusedRequest requestFixtures "duplicate_nested_key.json" .duplicateJsonKey
  checkRefusedRequest requestFixtures "non_object_root.json" .invalidBody
  checkRefusedRequest requestFixtures "routing_override.json" .routingOverrideForbidden
    (some "base_url")
  checkRefusedRequest requestFixtures "privileged_mode.json" .unsupportedMode
    (some "web_search")

  -- Response fixtures: split-invariant observation and expected facts, usage and classification.
  let textDone ← checkResponseFixture responseFixtures "text_done.sse" 0
    (some "deepseek-chat") (some "stop") true 5 4 0 1 true false
  checkUsageFacts "text_done.sse" textDone.usage .complete (.known 10) (.known 5)
    (.known 15) .missing .missing .missing [] (.known 15)
  ensure (Llm.DeepSeek.classifyCleanEnd textDone == .success) "text_done.sse: classification"

  let toolDone ← checkResponseFixture responseFixtures "tool_call_deltas.sse" 0
    (some "deepseek-chat") (some "tool_calls") true 6 5 0 1 true false
  checkUsageFacts "tool_call_deltas.sse" toolDone.usage .complete (.known 21) (.known 9)
    (.known 30) .missing .missing .missing [] (.known 30)
  ensure (Llm.DeepSeek.classifyCleanEnd toolDone == .success)
    "tool_call_deltas.sse: classification"

  let reasoning ← checkResponseFixture responseFixtures "reasoning.sse" 0
    (some "deepseek-reasoner") (some "stop") true 5 4 0 1 true false
  checkUsageFacts "reasoning.sse" reasoning.usage .complete (.known 18) (.known 12)
    (.known 30) .missing .missing (.known 8) [] (.known 30)
  ensure (reasoning.usage.output == .known 12)
    "reasoning.sse: reasoning tokens added into output"
  ensure (Llm.DeepSeek.classifyCleanEnd reasoning == .success) "reasoning.sse: classification"

  let trailingUsage ← checkResponseFixture responseFixtures "trailing_usage.sse" 0
    (some "deepseek-chat") (some "stop") true 3 2 0 1 true false
  checkUsageFacts "trailing_usage.sse" trailingUsage.usage .complete (.known 14) (.known 6)
    (.known 20) .missing .missing .missing [] (.known 20)
  ensure (Llm.DeepSeek.classifyCleanEnd trailingUsage == .success)
    "trailing_usage.sse: classification"

  let cacheReasoning ← checkResponseFixture responseFixtures "usage_cache_reasoning.sse" 0
    (some "deepseek-reasoner") (some "stop") true 3 2 0 1 true false
  checkUsageFacts "usage_cache_reasoning.sse" cacheReasoning.usage .complete (.known 100)
    (.known 25) (.known 125) (.known 60) .missing (.known 7)
    [("prompt_cache_miss_tokens", 40)] (.known 125)
  ensure (cacheReasoning.usage.cacheRead == .known 60)
    "usage_cache_reasoning.sse: cache hit not recorded"
  ensure (Llm.DeepSeek.classifyCleanEnd cacheReasoning == .success)
    "usage_cache_reasoning.sse: classification"

  let missingUsage ← checkResponseFixture responseFixtures "missing_usage_clean.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "missing_usage_clean.sse" missingUsage.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd missingUsage == .success)
    "missing_usage_clean.sse: classification"

  let zeroUsage ← checkResponseFixture responseFixtures "usage_zeros.sse" 0
    (some "deepseek-chat") (some "stop") true 3 2 0 1 true false
  checkUsageFacts "usage_zeros.sse" zeroUsage.usage .complete (.known 0) (.known 0)
    (.known 0) (.known 0) .missing (.known 0) [("prompt_cache_miss_tokens", 0)] (.known 0)
  ensure (zeroUsage.usage.input != .missing && zeroUsage.usage.output != .missing)
    "usage_zeros.sse: explicit zero treated as missing"
  ensure (Llm.DeepSeek.classifyCleanEnd zeroUsage == .success) "usage_zeros.sse: classification"

  let repeatedUsage ← checkResponseFixture responseFixtures "repeated_usage.sse" 0
    (some "deepseek-chat") (some "length") true 4 3 0 2 true false
  checkUsageFacts "repeated_usage.sse" repeatedUsage.usage .complete (.known 20) .missing
    (.known 27) .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd repeatedUsage == .success)
    "repeated_usage.sse: classification"

  let truncated ← checkResponseFixture responseFixtures "truncated_no_done.sse" 0
    (some "deepseek-chat") (some "stop") false 2 2 0 1 true false
  checkUsageFacts "truncated_no_done.sse" truncated.usage .partial (.known 7) (.known 3)
    (.known 10) .missing .missing .missing [] (.known 10)
  ensure (Llm.DeepSeek.classifyCleanEnd truncated == .truncated)
    "truncated_no_done.sse: classification"

  let providerError ← checkResponseFixture responseFixtures "provider_error.sse" 0
    (some "deepseek-chat") none true 3 2 0 0 false true
  checkUsageFacts "provider_error.sse" providerError.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (providerError.errorEventType == some "server_error")
    s!"provider_error.sse: error type {repr providerError.errorEventType}"
  ensure (providerError.errorEventCode == some "overloaded")
    s!"provider_error.sse: error code {repr providerError.errorEventCode}"
  ensure (!containsSubstr (reprStr providerError) "synthetic provider failure payload")
    "provider_error.sse: provider message leaked into snapshot"
  ensure (Llm.DeepSeek.classifyCleanEnd providerError
      == .providerError none (some "overloaded"))
    "provider_error.sse: classification"

  let malformed ← checkResponseFixture responseFixtures "malformed_event.sse" 0
    (some "deepseek-chat") (some "stop") true 5 1 3 0 false false
  checkUsageFacts "malformed_event.sse" malformed.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd malformed == .malformedStream)
    "malformed_event.sse: classification"

  let splitUtf8 ← checkResponseFixture responseFixtures "split_utf8.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "split_utf8.sse" splitUtf8.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd splitUtf8 == .success)
    "split_utf8.sse: classification"

  let splitCr ← checkResponseFixture responseFixtures "split_cr.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "split_cr.sse" splitCr.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd splitCr == .success) "split_cr.sse: classification"

  let splitLf ← checkResponseFixture responseFixtures "split_lf.sse" 0
    (some "deepseek-reasoner") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "split_lf.sse" splitLf.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd splitLf == .success) "split_lf.sse: classification"

  let splitCrlf ← checkResponseFixture responseFixtures "split_crlf.sse" 1
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "split_crlf.sse" splitCrlf.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd splitCrlf == .success)
    "split_crlf.sse: classification"

  let comments ← checkResponseFixture responseFixtures "comments.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "comments.sse" comments.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd comments == .success) "comments.sse: classification"

  let multiData ← checkResponseFixture responseFixtures "multi_data.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "multi_data.sse" multiData.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd multiData == .success)
    "multi_data.sse: classification"

  let emptyRecords ← checkResponseFixture responseFixtures "empty_records.sse" 0
    (some "deepseek-chat") (some "stop") true 2 1 0 0 false false
  checkUsageFacts "empty_records.sse" emptyRecords.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing
  ensure (Llm.DeepSeek.classifyCleanEnd emptyRecords == .success)
    "empty_records.sse: classification"

  -- Non-vacuity: every mode, refusal category, availability and classification is present.
  ensure (textDone.usage.availability == .complete
      && missingUsage.usage.availability == .unknown
      && truncated.usage.availability == .partial)
    "fixture corpus does not cover complete, unknown and partial usage"
  ensure (trailingUsage.trailingUsage && !missingUsage.trailingUsage)
    "fixture corpus does not cover trailing and non-trailing usage"
  ensure (providerError.sawErrorEvent && malformed.invalidEventCount > 0 && !truncated.done)
    "fixture corpus does not cover provider error, malformed and truncated streams"
  ensure (Llm.DeepSeek.classifyCleanEnd textDone == .success
      && Llm.DeepSeek.classifyCleanEnd truncated == .truncated
      && Llm.DeepSeek.classifyCleanEnd malformed == .malformedStream
      && Llm.DeepSeek.classifyCleanEnd providerError == .providerError none (some "overloaded"))
    "fixture corpus does not cover all clean-end classifications"
  ensure (repeatedUsage.usage.input == .known 20 && zeroUsage.usage.input == .known 0)
    "fixture corpus does not cover repeated cumulative and explicit zero usage"
  IO.println "fixture_check: PASS"
