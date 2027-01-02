import Llm

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Deployment
open Llm.DeepSeek
open Llm.DeepSeek.Sse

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

def sseRun (limits : StreamLimits) (chunks : List ByteArray) : List SseEvent × SseState :=
  let rec go (chunks : List ByteArray) (state : SseState) (acc : List SseEvent) :
      List SseEvent × SseState :=
    match chunks with
    | [] => (acc.reverse, state)
    | chunk :: rest =>
        let (state', acc') := Sse.foldChunk limits state acc chunk
          (fun acc event => event :: acc)
        go rest state' acc'
  go chunks Sse.empty []

def eventPairs (events : List SseEvent) : List (Option String × String) :=
  events.map (fun event => (event.eventName, event.data))

def eventNames (events : List SseEvent) : List (Option String) :=
  events.map (fun event => event.eventName)

def checkSseStream (name : String) (stream : ByteArray) : IO (List SseEvent) := do
  let (baseEvents, baseState) := sseRun StreamLimits.default [stream]
  let basePairs := eventPairs baseEvents
  let baseSnapshot := Sse.snapshot (Sse.finish baseState)
  ensure (baseSnapshot.breach.isNone)
    s!"{name}: unexpected scanner breach {repr baseSnapshot.breach}"
  ensure (!baseSnapshot.observationTruncated)
    s!"{name}: unexpected observation truncation"
  ensure (baseSnapshot.framedBytes == baseSnapshot.observedBytes)
    s!"{name}: framed bytes {baseSnapshot.framedBytes} differ from observed {baseSnapshot.observedBytes}"
  ensure (!baseSnapshot.pendingEventAtEnd) s!"{name}: unexpected pending event at end"
  ensure (baseSnapshot.eventCount == baseEvents.length)
    s!"{name}: eventCount {baseSnapshot.eventCount} differs from dispatched {baseEvents.length}"
  for chunks in partitionsOf stream do
    let (events, state) := sseRun StreamLimits.default chunks
    ensure (eventPairs events == basePairs)
      s!"{name}: event name/data sequence differs across chunk partitions"
    let snap := Sse.snapshot (Sse.finish state)
    ensure (snap == baseSnapshot)
      s!"{name}: scanner snapshot differs across chunk partitions"
  pure baseEvents

def eventAt (name : String) (events : List SseEvent) (index : Nat) : IO SseEvent := do
  match events[index]? with
  | some event => pure event
  | none => throw <| IO.userError s!"{name}: missing event index {index} of {events.length}"

def checkNames (name : String) (events : List SseEvent)
    (expected : List (Option String)) : IO Unit := do
  ensure (eventNames events == expected)
    s!"{name}: event names {repr (eventNames events)}, expected {repr expected}"

def observeChunks (limits : StreamLimits) (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (state : ObserveState) (rest : List ByteArray) : ObserveSnapshot :=
    match rest with
    | [] => observeEnd state
    | chunk :: more => go (observeChunk limits state chunk) more
  go observeStart chunks

def checkObserver (name : String) (stream : ByteArray) : IO ObserveSnapshot := do
  let base := observeChunks StreamLimits.default [stream]
  ensure (base.breach.isNone) s!"{name}: observer breach {repr base.breach}"
  ensure (!base.observationTruncated) s!"{name}: observer truncated observation"
  for chunks in partitionsOf stream do
    let snap := observeChunks StreamLimits.default chunks
    ensure (snap == base) s!"{name}: observer snapshot differs across chunk partitions"
  pure base

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: expected {code.wireName}, got {error.code.wireName}"
      ensure (error.param == param)
        s!"{name}: expected param {repr param}, got {repr error.param}"

partial def findRepoRoot (start : System.FilePath) (fuel : Nat) : IO System.FilePath := do
  if ← System.FilePath.isDir (start / "tests" / "fixtures" / "providers") then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

def readTextFixture (root : System.FilePath) (group name : String) : IO String := do
  let bytes ← IO.FS.readBinFile (root / "tests" / "fixtures" / "providers" / group / name)
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def readBytesFixture (root : System.FilePath) (group name : String) : IO ByteArray := do
  let bytes ← IO.FS.readBinFile (root / "tests" / "fixtures" / "providers" / group / name)
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def afterPrefix? (s pre : String) : Option String :=
  if s.startsWith pre then
    some (String.ofList (s.toList.drop pre.toList.length))
  else
    none

def stripOneSpace : String → String
  | s =>
    match s.toList with
    | ' ' :: rest => String.ofList rest
    | _ => s

def descriptorField (lines : List String) (key : String) : Option String :=
  let fieldPrefix := key ++ ": "
  match lines.find? (fun line => line.startsWith fieldPrefix) with
  | some line => afterPrefix? line fieldPrefix
  | none => none

def parseHeaderLine (line : String) : Option (String × String) :=
  match afterPrefix? line "header: " with
  | none => none
  | some rest =>
      match rest.splitOn ":" with
      | name :: valueParts =>
          if valueParts.isEmpty then none
          else some (name, stripOneSpace (String.intercalate ":" valueParts))
      | [] => none

def parseHeaders : List String → List (String × String)
  | [] => []
  | line :: rest =>
      match parseHeaderLine line with
      | some header => header :: parseHeaders rest
      | none => parseHeaders rest

structure WireDescriptor where
  provider : String
  path : String
  query : Option String
  headers : List (String × String)

def parseDescriptor (text : String) : WireDescriptor :=
  let lines := text.splitOn "\n"
  let query :=
    match descriptorField lines "query" with
    | some "-" => none
    | some value => some value
    | none => none
  {
    provider := (descriptorField lines "provider").getD ""
    path := (descriptorField lines "path").getD ""
    query := query
    headers := parseHeaders lines
  }

structure GroupSpec where
  group : String
  provider : String
  path : String
  query : Option String
  headers : List (String × String)
  extraBodyAbsentTokens : List String
  bodyMarker : String

def groups : List GroupSpec := [
  {
    group := "openai_chat"
    provider := "openai"
    path := "/v1/chat/completions"
    query := none
    headers := [
      ("OpenAI-Organization", "org-syn-placeholder"),
      ("OpenAI-Project", "proj-syn-placeholder")
    ]
    extraBodyAbsentTokens := []
    bodyMarker := "gpt-syn-chat"
  },
  {
    group := "openai_responses"
    provider := "openai"
    path := "/v1/responses"
    query := none
    headers := [
      ("OpenAI-Organization", "org-syn-placeholder"),
      ("OpenAI-Beta", "responses-syn-v1")
    ]
    extraBodyAbsentTokens := []
    bodyMarker := "gpt-syn-responses"
  },
  {
    group := "anthropic_messages"
    provider := "anthropic"
    path := "/v1/messages"
    query := none
    headers := [
      ("anthropic-version", "2023-syn-06-01"),
      ("x-api-key", "placeholder-syn-anthropic-key")
    ]
    extraBodyAbsentTokens := []
    bodyMarker := "claude-syn-messages"
  },
  {
    group := "azure"
    provider := "azure"
    path := "/openai/deployments/deploy-syn-azure/chat/completions"
    query := some "api-version=2024-syn-01"
    headers := [("api-key", "placeholder-syn-azure-key")]
    extraBodyAbsentTokens := ["deploy-syn-azure", "api-version"]
    bodyMarker := "azure-syn-chat"
  }
]

def deepSeekBody : String :=
  "{\"model\":\"deepseek-chat\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider counterexample prompt\"}]}"

def makeDeepSeekPlan (body : String) : IO Llm.Request.ExchangePlan := do
  let request ← expectOk "deepseek admission"
    (Llm.Request.admit RequestLimits.default {
      provider := ProviderId.deepSeek
      operation := .chatCompletions
      body := body.toUTF8
      nativeHeaders := []
    })
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-syn-provider-wire")
  let origin ← expectOk "origin" (Origin.ofString "https://upstream.invalid")
  let ref ← expectOk "credential ref"
    (CredentialRef.ofString "env:SYNTHETIC_PROVIDER_WIRE_KEY")
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := ref
    usageRole := .owner
  }
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])
  expectOk "deepseek plan" (Llm.Request.plan registry request)

partial def listLeanFiles (dir : System.FilePath) (pre : String) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  let names := entries.toList.map (fun entry => entry.fileName)
  let rec go (remaining : List String) (acc : List String) : IO (List String) := do
    match remaining with
    | [] => pure acc
    | name :: rest =>
        let rel := if pre.isEmpty then name else pre ++ "/" ++ name
        let full := dir / name
        if ← System.FilePath.isDir full then
          let nested ← listLeanFiles full rel
          go rest (acc ++ nested)
        else if name.endsWith ".lean" then
          go rest (rel :: acc)
        else
          go rest acc
  go names []

def expectedLlmFiles : List String := [
  "Anthropic.lean",
  "Anthropic/Finite.lean",
  "Anthropic/Inspect.lean",
  "Anthropic/Plan.lean",
  "DeepSeek.lean",
  "DeepSeek/Finite.lean",
  "DeepSeek/Inspect.lean",
  "DeepSeek/Observe.lean",
  "DeepSeek/Plan.lean",
  "DeepSeek/Snapshot.lean",
  "DeepSeek/Sse.lean",
  "DeepSeek/UsageFacts.lean",
  "Deployment.lean",
  "Error.lean",
  "Json.lean",
  "Lifecycle.lean",
  "Limits.lean",
  "OpenAI.lean",
  "OpenAI/Finite.lean",
  "OpenAI/Inspect.lean",
  "OpenAI/Observe.lean",
  "OpenAI/Plan.lean",
  "OpenAI/Responses/Finite.lean",
  "OpenAI/Responses/Inspect.lean",
  "OpenAI/Responses/Observe.lean",
  "Pricing.lean",
  "Request.lean",
  "Snapshot.lean",
  "Usage.lean"
]

def checkLlmModuleBoundary (root : System.FilePath) : IO Unit := do
  let actual ← listLeanFiles (root / "Llm") ""
  ensure (!expectedLlmFiles.isEmpty) "expected Llm file list is empty"
  ensure (actual.length == expectedLlmFiles.length)
    s!"Llm file count {actual.length}, expected {expectedLlmFiles.length}: {repr actual}"
  for name in expectedLlmFiles do
    ensure (actual.contains name) s!"missing expected Llm module {name}"
  for name in actual do
    ensure (expectedLlmFiles.contains name) s!"unexpected additional Llm module {name}"
  ensure (actual.contains "DeepSeek/Sse.lean" && actual.contains "DeepSeek/Observe.lean"
      && actual.contains "Request.lean")
    "detector control: listed Llm files do not include existing DeepSeek modules"
  let forbiddenNames := ["Azure", "azure"]
  ensure (forbiddenNames.any (fun token => containsSubstr "Azure/Messages.lean" token))
    "detector control: module-name detector did not match Azure/Messages.lean"
  ensure (!(forbiddenNames.any (fun token => containsSubstr "OpenAI/Inspect.lean" token)))
    "detector control: module-name detector false-positive on OpenAI/Inspect.lean"
  ensure (!(forbiddenNames.any (fun token => containsSubstr "Anthropic/Inspect.lean" token)))
    "detector control: module-name detector false-positive on Anthropic/Inspect.lean"
  for name in actual do
    for token in forbiddenNames do
      ensure (!containsSubstr name token)
        s!"Llm module boundary: unexpected provider module {name}"
  let forbiddenImports := [
    "LeanIn", "Http", "Gateway", "Otel", "Telemetry", "Azure", "azure"
  ]
  ensure (forbiddenImports.any (fun token => containsSubstr "import Llm.Gateway" token))
    "detector control: import detector did not match import Llm.Gateway"
  ensure (forbiddenImports.any (fun token => containsSubstr "import Llm.Azure" token))
    "detector control: import detector did not match Azure in import Llm.Azure"
  ensure (!(forbiddenImports.any (fun token => containsSubstr "import Llm.Anthropic" token)))
    "detector control: import detector false-positive on import Llm.Anthropic"
  ensure (!(forbiddenImports.any (fun token => containsSubstr "import Llm.Limits" token)))
    "detector control: import detector false-positive on import Llm.Limits"
  for name in actual do
    let source ← IO.FS.readFile (root / "Llm" / name)
    for line in source.splitOn "\n" do
      if line.startsWith "import " then
        for token in forbiddenImports do
          ensure (!containsSubstr line token)
            s!"Llm/{name}: forbidden import line {line}"

def checkNoForbiddenTokens (name text : String) : IO Unit := do
  let forbidden := ["Bearer ", "sk-", "api.deepseek.com", "api.openai.com", "api.anthropic.com"]
  for token in forbidden do
    ensure (!containsSubstr text token) s!"{name}: contains forbidden fixture token {token}"

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16
  let detectorControl := "Authorization: Bearer sk-synthetic-probe api.openai.com"
  for token in ["Bearer ", "sk-", "api.openai.com"] do
    ensure (containsSubstr detectorControl token)
      s!"forbidden fixture token detector control failed for {token}"

  let ocBytes ← readBytesFixture root "openai_chat" "stream_final_usage.sse"
  let ocText ← readTextFixture root "openai_chat" "stream_final_usage.sse"
  let orBytes ← readBytesFixture root "openai_responses" "stream_named_events.sse"
  let orText ← readTextFixture root "openai_responses" "stream_named_events.sse"
  let amBytes ← readBytesFixture root "anthropic_messages" "stream_named_events.sse"
  let amText ← readTextFixture root "anthropic_messages" "stream_named_events.sse"
  let azBytes ← readBytesFixture root "azure" "stream_named_events.sse"
  let azText ← readTextFixture root "azure" "stream_named_events.sse"
  checkNoForbiddenTokens "openai_chat SSE" ocText
  checkNoForbiddenTokens "openai_responses SSE" orText
  checkNoForbiddenTokens "anthropic_messages SSE" amText
  checkNoForbiddenTokens "azure SSE" azText

  -- Shared scanner across whole, two-way, byte and fixed-size partitions.
  let ocEvents ← checkSseStream "openai_chat" ocBytes
  checkNames "openai_chat" ocEvents [none, none, none, none]
  ensure (containsSubstr ocText "[DONE]") "openai_chat: missing [DONE] detector control"
  ensure (!containsSubstr ocText "event:") "openai_chat: unexpected named event field"
  let ocLast ← eventAt "openai_chat" ocEvents 3
  ensure (ocLast.data == "[DONE]") s!"openai_chat: last event {repr ocLast.data}"
  let ocUsage ← eventAt "openai_chat" ocEvents 2
  ensure (containsSubstr ocUsage.data "\"usage\"")
    "openai_chat: final usage frame lacks usage object"

  let orEvents ← checkSseStream "openai_responses" orBytes
  checkNames "openai_responses" orEvents
    [some "response.created", some "response.output_text.delta",
     some "response.output_text.done", some "response.completed"]
  ensure (!containsSubstr orText "[DONE]") "openai_responses: stream contains [DONE]"
  for event in orEvents do
    ensure (event.eventName.isSome) "openai_responses: unnamed events present"
  let orFirst ← eventAt "openai_responses" orEvents 0
  let orMid ← eventAt "openai_responses" orEvents 1
  let orLast ← eventAt "openai_responses" orEvents 3
  ensure (containsSubstr orFirst.data "\"usage\"")
    "openai_responses: first frame lacks usage object"
  ensure (containsSubstr orMid.data "\"usage\"")
    "openai_responses: intermediate frame lacks usage object"
  ensure (containsSubstr orLast.data "\"usage\"")
    "openai_responses: last frame lacks usage object"
  ensure (orLast.eventName == some "response.completed"
      && containsSubstr orLast.data "\"status\":\"completed\"")
    "openai_responses: named terminal completion missing"

  let amEvents ← checkSseStream "anthropic_messages" amBytes
  checkNames "anthropic_messages" amEvents
    [some "message_start", some "content_block_delta",
     some "message_delta", some "message_stop"]
  ensure (!containsSubstr amText "[DONE]") "anthropic_messages: stream contains [DONE]"
  for event in amEvents do
    ensure (event.eventName.isSome) "anthropic_messages: unnamed events present"
  let amFirst ← eventAt "anthropic_messages" amEvents 0
  let amUsage ← eventAt "anthropic_messages" amEvents 2
  let amLast ← eventAt "anthropic_messages" amEvents 3
  ensure (containsSubstr amFirst.data "\"usage\"")
    "anthropic_messages: first frame lacks usage object"
  ensure (containsSubstr amUsage.data "\"usage\"")
    "anthropic_messages: intermediate frame lacks usage object"
  ensure (amLast.eventName == some "message_stop"
      && containsSubstr amLast.data "\"type\":\"message_stop\"")
    "anthropic_messages: named terminal completion missing"

  -- Named records still dispatch on non-empty data only; the event name is preserved,
  -- the last event name before the blank line wins, and the next record resets it.
  let (emptyNamedEvents, emptyNamedState) :=
    sseRun StreamLimits.default ["event: ping\n\n".toUTF8]
  ensure (emptyNamedEvents.isEmpty)
    s!"named empty record unexpectedly dispatched: {repr (eventPairs emptyNamedEvents)}"
  let emptyNamedSnap := Sse.snapshot (Sse.finish emptyNamedState)
  ensure (emptyNamedSnap.eventCount == 0) "named empty record counted"
  ensure (!emptyNamedSnap.pendingEventAtEnd) "named empty record left pending state"
  let (namedEvents, namedState) :=
    sseRun StreamLimits.default ["event: ping\ndata: {}\n\n".toUTF8]
  match namedEvents with
  | [event] =>
      ensure (event.eventName == some "ping") "named event name not preserved"
      ensure (event.data == "{}") "named event data changed"
  | _ => throw <| IO.userError s!"named event dispatch count {namedEvents.length}"
  let (namedResetEvents, namedResetState) := sseRun StreamLimits.default
    ["event: first\nevent: second\ndata: a\n\ndata: b\n\n".toUTF8]
  checkNames "named reset" namedResetEvents [some "second", none]
  ensure (namedResetEvents.length == 2) "named reset event count"
  ensure ((Sse.snapshot (Sse.finish namedResetState)).eventCount == 2)
    "named reset scanner eventCount"
  ensure ((Sse.snapshot (Sse.finish namedState)).eventCount == 1)
    "named event scanner eventCount"

  let azEvents ← checkSseStream "azure" azBytes
  checkNames "azure" azEvents
    [some "response.created", some "response.output_text.delta", some "response.completed"]
  ensure (!containsSubstr azText "[DONE]") "azure: stream contains [DONE]"
  for event in azEvents do
    ensure (event.eventName.isSome) "azure: unnamed events present"
  let azFirst ← eventAt "azure" azEvents 0
  let azMid ← eventAt "azure" azEvents 1
  let azLast ← eventAt "azure" azEvents 2
  ensure (containsSubstr azFirst.data "\"usage\"")
    "azure: first frame lacks usage object"
  ensure (containsSubstr azMid.data "\"usage\"")
    "azure: intermediate frame lacks usage object"
  ensure (containsSubstr azLast.data "\"usage\"")
    "azure: last frame lacks usage object"
  ensure (azLast.eventName == some "response.completed"
      && containsSubstr azLast.data "\"status\":\"completed\"")
    "azure: named terminal completion missing"

  -- Shared observer boundary: DeepSeek [DONE]/final-usage assumptions do not complete
  -- the named counterexample streams.
  let ocSnap ← checkObserver "openai_chat" ocBytes
  ensure ocSnap.done "openai_chat: [DONE] not observed by DeepSeek observer"
  ensure (classifyCleanEnd ocSnap == .success) "openai_chat: not classified success"
  ensure (ocSnap.eventCount == 4) s!"openai_chat: event count {ocSnap.eventCount}"
  ensure (ocSnap.usage.availability == .complete)
    "openai_chat: final usage not complete on [DONE] stream"

  let orSnap ← checkObserver "openai_responses" orBytes
  ensure (!orSnap.done) "openai_responses: named terminal falsely set done"
  ensure (classifyCleanEnd orSnap != .success)
    "openai_responses: named stream falsely classified success"
  ensure (orSnap.eventCount == 4)
    s!"openai_responses: event count {orSnap.eventCount}, expected 4"
  ensure (orSnap.usage.availability == .partial)
    s!"openai_responses: usage availability {repr orSnap.usage.availability}, expected partial"
  ensure (orSnap.usage.availability != .complete)
    "openai_responses: usage falsely complete without [DONE]"

  let amSnap ← checkObserver "anthropic_messages" amBytes
  ensure (!amSnap.done) "anthropic_messages: named terminal falsely set done"
  ensure (classifyCleanEnd amSnap != .success)
    "anthropic_messages: named stream falsely classified success"
  ensure (amSnap.eventCount == 4)
    s!"anthropic_messages: event count {amSnap.eventCount}, expected 4"
  ensure (amSnap.invalidEventCount == 0)
    s!"anthropic_messages: invalid event count {amSnap.invalidEventCount}, expected 0"
  ensure (amSnap.usage.availability == .partial)
    s!"anthropic_messages: usage availability {repr amSnap.usage.availability}, expected partial"
  ensure (amSnap.usage.availability != .complete)
    "anthropic_messages: usage falsely complete without [DONE]"

  let azSnap ← checkObserver "azure" azBytes
  ensure (!azSnap.done) "azure: named terminal falsely set done"
  ensure (classifyCleanEnd azSnap != .success)
    "azure: named stream falsely classified success"
  ensure (azSnap.eventCount == 3) s!"azure: event count {azSnap.eventCount}, expected 3"
  ensure (azSnap.usage.availability == .partial)
    s!"azure: usage availability {repr azSnap.usage.availability}, expected partial"
  ensure (azSnap.usage.availability != .complete)
    "azure: usage falsely complete without [DONE]"

  -- Provider-specific options/deployment/query selection stay outside the JSON body.
  let plan ← makeDeepSeekPlan deepSeekBody
  let sealedBody := deepSeekBody.toUTF8
  ensure (Llm.Request.planUpstreamModel plan == "deepseek-chat")
    "deepseek plan: upstream model changed"
  ensure (Llm.Request.planMode plan == .stream) "deepseek plan: mode changed"
  ensure (Origin.render (Llm.Request.planOrigin plan) == "https://upstream.invalid")
    "deepseek plan: origin changed"
  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "synthetic-provider-wire-secret")
  let prepared ← expectOk "deepseek prepared upstream"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)
  ensure (Llm.Request.path prepared == "/chat/completions")
    "deepseek prepared upstream: path changed"
  ensure (Llm.Request.query prepared == none)
    "deepseek prepared upstream: query changed"
  ensure (Llm.Request.bodyBytes prepared == sealedBody)
    "deepseek prepared upstream: body bytes changed"
  ensure ((Llm.Request.headers prepared).length == 5)
    "deepseek prepared upstream: header allowlist changed"

  for spec in groups do
    let optionsText ← readTextFixture root spec.group "options.txt"
    let bodyText ← readTextFixture root spec.group "request.json"
    checkNoForbiddenTokens s!"{spec.group}/options.txt" optionsText
    checkNoForbiddenTokens s!"{spec.group}/request.json" bodyText
    let desc := parseDescriptor optionsText
    ensure (desc.provider == spec.provider)
      s!"{spec.group}: descriptor provider {desc.provider}, expected {spec.provider}"
    ensure (desc.path == spec.path)
      s!"{spec.group}: descriptor path {desc.path}, expected {spec.path}"
    ensure (desc.query == spec.query)
      s!"{spec.group}: descriptor query {repr desc.query}, expected {repr spec.query}"
    ensure (desc.headers == spec.headers)
      s!"{spec.group}: descriptor headers {repr desc.headers}, expected {repr spec.headers}"
    ensure (containsSubstr bodyText spec.bodyMarker)
      s!"{spec.group}: request body lacks expected marker {spec.bodyMarker}"
    let assembled ← expectOk s!"{spec.group}: assemble upstream"
      (Llm.Request.assembleUpstream plan desc.path desc.query desc.headers)
    ensure (Llm.Request.Generic.method assembled == "POST")
      s!"{spec.group}: assembled method changed"
    ensure (Llm.Request.Generic.origin assembled == "https://upstream.invalid")
      s!"{spec.group}: assembled origin changed"
    ensure (Llm.Request.Generic.path assembled == desc.path)
      s!"{spec.group}: assembled path {Llm.Request.Generic.path assembled}"
    ensure (Llm.Request.Generic.query assembled == desc.query)
      s!"{spec.group}: assembled query {repr (Llm.Request.Generic.query assembled)}"
    ensure (Llm.Request.Generic.headers assembled == desc.headers)
      s!"{spec.group}: assembled headers {repr (Llm.Request.Generic.headers assembled)}"
    ensure (Llm.Request.Generic.bodyBytes assembled == sealedBody)
      s!"{spec.group}: assembled body bytes changed"
    let descriptorTokens := [desc.path] ++
      (match desc.query with | some query => [query] | none => [])
      ++ desc.headers.map (fun header => header.1)
      ++ desc.headers.map (fun header => header.2)
      ++ spec.extraBodyAbsentTokens
    for token in descriptorTokens do
      ensure (containsSubstr optionsText token)
        s!"{spec.group}: detector control missing descriptor token {token}"
      ensure (!containsSubstr bodyText token)
        s!"{spec.group}: option token {token} appears inside native JSON body"
      ensure (!containsSubstr deepSeekBody token)
        s!"{spec.group}: option token {token} appears inside sealed body"

  -- OpenAI Chat Completions core admission is accepted; other providers, unsupported OpenAI
  -- operations and unsupported DeepSeek operations are refused before JSON body parsing.
  let openaiProvider ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openaiProvider == "openai")
    "detector control: openai provider wire name mismatch"
  let openaiBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider wire openai prompt\"}]}"
  let openaiAdmitted ← expectOk "openai chatCompletions admission"
    (Llm.Request.admit RequestLimits.default {
      provider := openaiProvider
      operation := .chatCompletions
      body := openaiBody.toUTF8
      nativeHeaders := []
    })
  let openaiSummary := Llm.Request.summary openaiAdmitted
  ensure (openaiSummary.provider == openaiProvider)
    "openai admission: provider changed"
  ensure (ProviderId.value openaiSummary.provider == "openai")
    s!"openai admission: provider wire name {ProviderId.value openaiSummary.provider}"
  ensure (openaiSummary.operation == .chatCompletions)
    "openai admission: operation changed"
  ensure (openaiSummary.requestedModel == "gpt-syn-chat")
    s!"openai admission: requestedModel {openaiSummary.requestedModel}"
  ensure (openaiSummary.mode == .finite)
    s!"openai admission: mode {repr openaiSummary.mode}, expected finite"
  ensure (openaiSummary.bodyBytesCount == openaiBody.toUTF8.size)
    s!"openai admission: bodyBytesCount {openaiSummary.bodyBytesCount}"
  ensure (openaiSummary.nativeHeaderCount == 0)
    "openai admission: nativeHeaderCount changed"

  -- Refusal detector control: the same refusal detector matches an actually refused provider.
  let refusedControl ← expectOk "provider refusal control" (ProviderId.ofString "other")
  let refusedControlRes := Llm.Request.admit RequestLimits.default {
    provider := refusedControl
    operation := .chatCompletions
    body := "not json".toUTF8
    nativeHeaders := []
  }
  match refusedControlRes with
  | .error error =>
      ensure (error.code == .unsupportedParameter && error.param == some "provider")
        "detector control: refused provider did not yield unsupported provider"
      expectRefusal "refusal detector control" refusedControlRes
        .unsupportedParameter (some "provider")
  | .ok _ =>
      throw <| IO.userError "detector control: expected refused provider, got ok"

  let anthropicProvider ← expectOk "provider anthropic"
    (ProviderId.ofString "anthropic")
  ensure (ProviderId.value anthropicProvider == "anthropic"
      && anthropicProvider == ProviderId.anthropic)
    s!"anthropic provider control: wire name {ProviderId.value anthropicProvider}"
  for operation in [Operation.chatCompletions, Operation.responses] do
    expectRefusal s!"anthropic unsupported operation {repr operation}"
      (Llm.Request.admit RequestLimits.default {
        provider := anthropicProvider
        operation := operation
        body := "not json".toUTF8
        nativeHeaders := []
      }) .unsupportedParameter (some "operation")
  expectRefusal "anthropic messages reaches strict JSON parsing"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropicProvider
      operation := .messages
      body := "not json".toUTF8
      nativeHeaders := []
    }) .invalidJson none
  for providerName in ["azure", "other"] do
    let provider ← expectOk s!"provider {providerName}"
      (ProviderId.ofString providerName)
    expectRefusal s!"absent provider {providerName}"
      (Llm.Request.admit RequestLimits.default {
        provider := provider
        operation := .chatCompletions
        body := "not json".toUTF8
        nativeHeaders := []
      }) .unsupportedParameter (some "provider")
  expectRefusal "openai messages unsupported operation"
    (Llm.Request.admit RequestLimits.default {
      provider := openaiProvider
      operation := .messages
      body := "not json".toUTF8
      nativeHeaders := []
    }) .unsupportedParameter (some "operation")
  expectRefusal "openai responses reaches strict JSON parsing"
    (Llm.Request.admit RequestLimits.default {
      provider := openaiProvider
      operation := .responses
      body := "not json".toUTF8
      nativeHeaders := []
    }) .invalidJson none
  for operation in [Operation.responses, Operation.messages] do
    expectRefusal s!"deepseek unsupported operation {repr operation}"
      (Llm.Request.admit RequestLimits.default {
        provider := ProviderId.deepSeek
        operation := operation
        body := "{}".toUTF8
        nativeHeaders := []
      }) .unsupportedParameter (some "operation")

  -- Provider-neutral core module and import boundary.
  checkLlmModuleBoundary root

  IO.println "provider_wire_check: PASS"
