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

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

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

def exactSet (label : String) (actual expected : List String) : IO Unit := do
  ensure (!expected.isEmpty) s!"{label}: expected name list is empty"
  ensure (actual.length == expected.length)
    s!"{label}: expected {expected.length} entries, found {actual.length}: {repr actual}"
  for name in expected do
    ensure (actual.contains name) s!"{label}: missing entry {name}"
  for name in actual do
    ensure (expected.contains name) s!"{label}: unexpected entry {name}"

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

def listNames (dir : System.FilePath) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  pure (entries.toList.map (fun entry => entry.fileName))

def readTextFixture (root : System.FilePath) (group name : String) : IO String := do
  let path := root / "tests" / "fixtures" / "providers" / group / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some text =>
      ensure (!text.isEmpty) s!"{group}/{name}: fixture decodes to empty text"
      pure text
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def readBytesFixture (root : System.FilePath) (group name : String) : IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / group / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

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

def ssePartitionCheck (name : String) (stream : ByteArray) :
    IO (List SseEvent × SseSnapshot) := do
  let (baseEvents, baseState) := sseRun StreamLimits.default [stream]
  let basePairs := eventPairs baseEvents
  let baseSnapshot := Sse.snapshot (Sse.finish baseState)
  for chunks in partitionsOf stream do
    let (events, state) := sseRun StreamLimits.default chunks
    ensure (eventPairs events == basePairs)
      s!"{name}: event name/data sequence differs across chunk partitions"
    let snap := Sse.snapshot (Sse.finish state)
    ensure (snap == baseSnapshot)
      s!"{name}: scanner snapshot differs across chunk partitions"
  pure (baseEvents, baseSnapshot)

def eventAt (name : String) (events : List SseEvent) (index : Nat) : IO SseEvent := do
  match events[index]? with
  | some event => pure event
  | none => throw <| IO.userError s!"{name}: missing event index {index} of {events.length}"

def checkNames (name : String) (events : List SseEvent)
    (expected : List (Option String)) : IO Unit := do
  ensure (eventNames events == expected)
    s!"{name}: event names {repr (eventNames events)}, expected {repr expected}"

def checkFixtureSnapshot (name : String) (events : List SseEvent) (snap : SseSnapshot) :
    IO Unit := do
  ensure (snap.breach == none) s!"{name}: unexpected scanner breach {repr snap.breach}"
  ensure (!snap.observationTruncated) s!"{name}: unexpected observation truncation"
  ensure (snap.framedBytes == snap.observedBytes)
    s!"{name}: framed bytes {snap.framedBytes} differ from observed {snap.observedBytes}"
  ensure (!snap.pendingEventAtEnd) s!"{name}: unexpected pending event at end"
  ensure (snap.eventCount == events.length)
    s!"{name}: eventCount {snap.eventCount} differs from dispatched {events.length}"

def observeChunks (limits : StreamLimits) (chunks : List ByteArray) : ObserveSnapshot :=
  let rec go (state : ObserveState) (rest : List ByteArray) : ObserveSnapshot :=
    match rest with
    | [] => observeEnd state
    | chunk :: more => go (observeChunk limits state chunk) more
  go observeStart chunks

def observePartitionCheck (name : String) (stream : ByteArray) : IO ObserveSnapshot := do
  let base := observeChunks StreamLimits.default [stream]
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

def parseHeaderLine (line : String) : Option (String × String) :=
  match afterPrefix? line "header: " with
  | none => none
  | some rest =>
      match rest.splitOn ":" with
      | name :: valueParts =>
          if valueParts.isEmpty || (trimStr name).isEmpty then none
          else some (trimStr name, stripOneSpace (String.intercalate ":" valueParts))
      | [] => none

structure WireDescriptor where
  provider : String
  operation : String
  path : String
  query : Option String
  headers : List (String × String)

def parseDescriptor (label text : String) : IO WireDescriptor := do
  let lines := (text.splitOn "\n").filter (fun line => !(trimStr line).isEmpty)
  let mut providers : List String := []
  let mut operations : List String := []
  let mut paths : List String := []
  let mut queries : List String := []
  let mut headers : List (String × String) := []
  let mut unparsed : List String := []
  for line in lines do
    match afterPrefix? line "provider: " with
    | some value => providers := providers ++ [value]
    | none =>
      match afterPrefix? line "operation: " with
      | some value => operations := operations ++ [value]
      | none =>
        match afterPrefix? line "path: " with
        | some value => paths := paths ++ [value]
        | none =>
          match afterPrefix? line "query: " with
          | some value => queries := queries ++ [value]
          | none =>
            match parseHeaderLine line with
            | some header => headers := headers ++ [header]
            | none => unparsed := unparsed ++ [line]
  ensure unparsed.isEmpty s!"{label}: unrecognized options line(s) {repr unparsed}"
  ensure (providers.length == 1)
    s!"{label}: expected exactly one provider line, found {providers.length}"
  ensure (operations.length == 1)
    s!"{label}: expected exactly one operation line, found {operations.length}"
  ensure (paths.length == 1)
    s!"{label}: expected exactly one path line, found {paths.length}"
  ensure (queries.length == 1)
    s!"{label}: expected exactly one query line, found {queries.length}"
  let provider := (providers.head?).getD ""
  let operation := (operations.head?).getD ""
  let path := (paths.head?).getD ""
  let queryValue := (queries.head?).getD ""
  let query := if queryValue == "-" then none else some queryValue
  pure {
    provider := provider
    operation := operation
    path := path
    query := query
    headers := headers
  }

structure GroupSpec where
  group : String
  stream : String
  provider : String
  operation : String
  path : String
  query : Option String
  headers : List (String × String)
  extraBodyAbsentTokens : List String
  model : String

def groups : List GroupSpec := [
  {
    group := "openai_chat"
    stream := "stream_final_usage.sse"
    provider := "openai"
    operation := "chat_completions"
    path := "/v1/chat/completions"
    query := none
    headers := [
      ("OpenAI-Organization", "org-syn-placeholder"),
      ("OpenAI-Project", "proj-syn-placeholder")
    ]
    extraBodyAbsentTokens := []
    model := "gpt-syn-chat"
  },
  {
    group := "openai_responses"
    stream := "stream_named_events.sse"
    provider := "openai"
    operation := "responses"
    path := "/v1/responses"
    query := none
    headers := [
      ("OpenAI-Organization", "org-syn-placeholder"),
      ("OpenAI-Beta", "responses-syn-v1")
    ]
    extraBodyAbsentTokens := []
    model := "gpt-syn-responses"
  },
  {
    group := "anthropic_messages"
    stream := "stream_named_events.sse"
    provider := "anthropic"
    operation := "messages"
    path := "/v1/messages"
    query := none
    headers := [
      ("anthropic-version", "2023-syn-06-01"),
      ("x-api-key", "placeholder-syn-anthropic-key")
    ]
    extraBodyAbsentTokens := []
    model := "claude-syn-messages"
  },
  {
    group := "azure"
    stream := "stream_named_events.sse"
    provider := "azure"
    operation := "chat_completions"
    path := "/openai/deployments/deploy-syn-azure/chat/completions"
    query := some "api-version=2024-syn-01"
    headers := [("api-key", "placeholder-syn-azure-key")]
    extraBodyAbsentTokens := ["deploy-syn-azure", "api-version"]
    model := "azure-syn-chat"
  }
]

def groupFixtureNames (spec : GroupSpec) : List String :=
  ["options.txt", "request.json", spec.stream] ++
    (if spec.group == "openai_chat" then
      ["stream_text_tool_deltas.sse", "stream_missing_usage.sse", "stream_usage_zeros.sse"]
    else if spec.group == "openai_responses" then
      ["stream_text_tool_deltas.sse", "stream_missing_usage.sse", "stream_usage_zeros.sse",
       "stream_failed_error.sse", "stream_incomplete.sse", "stream_no_terminal.sse"]
    else if spec.group == "anthropic_messages" then
      ["response_text.json", "response_tool_use.json", "response_missing_usage.json",
       "response_error.json"]
    else [])

def readGroupDescriptor (root : System.FilePath) (spec : GroupSpec) :
    IO (String × String × WireDescriptor) := do
  let optionsText ← readTextFixture root spec.group "options.txt"
  let bodyText ← readTextFixture root spec.group "request.json"
  let desc ← parseDescriptor s!"{spec.group}/options.txt" optionsText
  pure (optionsText, bodyText, desc)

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

def deepSeekBody : String :=
  "{\"model\":\"deepseek-chat\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider counterexample prompt\"}]}"

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16
  let fixturesDir := root / "tests" / "fixtures"
  let providersDir := fixturesDir / "providers"

  -- A1. Fixture directory inventory.
  let fixtureNames ← listNames fixturesDir
  exactSet "tests/fixtures" fixtureNames ["README.md", "providers", "requests", "responses"]
  let providerGroupNames ← listNames providersDir
  exactSet "tests/fixtures/providers" providerGroupNames
    ["anthropic_messages", "azure", "openai_chat", "openai_responses"]
  for spec in groups do
    let groupEntries ← listNames (providersDir / spec.group)
    exactSet s!"tests/fixtures/providers/{spec.group}" groupEntries
      (groupFixtureNames spec)
  let requestEntries ← listNames (fixturesDir / "requests")
  ensure (!requestEntries.isEmpty) "tests/fixtures/requests is empty"
  let responseEntries ← listNames (fixturesDir / "responses")
  ensure (!responseEntries.isEmpty) "tests/fixtures/responses is empty"

  -- A2. Fixture encoding and privacy.
  let forbiddenTokens := [
    "Bearer ", "sk-", "api.deepseek.com", "api.openai.com", "api.anthropic.com",
    "https://", "http://"
  ]
  let detectorControl :=
    "Authorization: Bearer sk-synthetic-probe https://api.openai.com api.anthropic.com api.deepseek.com http://"
  for token in forbiddenTokens do
    ensure (containsSubstr detectorControl token)
      s!"forbidden fixture token detector control failed for {token}"
  for spec in groups do
    for name in groupFixtureNames spec do
      let text ← readTextFixture root spec.group name
      for token in forbiddenTokens do
        ensure (!containsSubstr text token)
          s!"{spec.group}/{name}: contains forbidden fixture token {token}"

  -- A3. Shared scanner partition invariance on each `.sse` fixture stream.
  let ocBytes ← readBytesFixture root "openai_chat" "stream_final_usage.sse"
  let ocText ← readTextFixture root "openai_chat" "stream_final_usage.sse"
  let orBytes ← readBytesFixture root "openai_responses" "stream_named_events.sse"
  let orText ← readTextFixture root "openai_responses" "stream_named_events.sse"
  let amBytes ← readBytesFixture root "anthropic_messages" "stream_named_events.sse"
  let amText ← readTextFixture root "anthropic_messages" "stream_named_events.sse"
  let azBytes ← readBytesFixture root "azure" "stream_named_events.sse"
  let azText ← readTextFixture root "azure" "stream_named_events.sse"

  let (ocEvents, ocSnap) ← ssePartitionCheck "openai_chat/stream_final_usage.sse" ocBytes
  checkFixtureSnapshot "openai_chat/stream_final_usage.sse" ocEvents ocSnap
  let (orEvents, orSnap) ← ssePartitionCheck "openai_responses/stream_named_events.sse" orBytes
  checkFixtureSnapshot "openai_responses/stream_named_events.sse" orEvents orSnap
  let (amEvents, amSnap) ← ssePartitionCheck "anthropic_messages/stream_named_events.sse" amBytes
  checkFixtureSnapshot "anthropic_messages/stream_named_events.sse" amEvents amSnap
  let (azEvents, azSnap) ← ssePartitionCheck "azure/stream_named_events.sse" azBytes
  checkFixtureSnapshot "azure/stream_named_events.sse" azEvents azSnap

  -- A4. Fixture content facts bound through the scanner.
  checkNames "openai_chat/stream_final_usage.sse" ocEvents [none, none, none, none]
  ensure (containsSubstr ocText "[DONE]")
    "openai_chat/stream_final_usage.sse: missing [DONE]"
  ensure (!containsSubstr ocText "event:")
    "openai_chat/stream_final_usage.sse: unexpected event field"
  ensure (!containsSubstr orText "[DONE]")
    "openai_responses/stream_named_events.sse: contains [DONE]"
  ensure (!containsSubstr amText "[DONE]")
    "anthropic_messages/stream_named_events.sse: contains [DONE]"
  ensure (!containsSubstr azText "[DONE]")
    "azure/stream_named_events.sse: contains [DONE]"
  ensure (containsSubstr orText "event:")
    "openai_responses/stream_named_events.sse: missing event field control"
  ensure (containsSubstr amText "event:")
    "anthropic_messages/stream_named_events.sse: missing event field control"
  ensure (containsSubstr azText "event:")
    "azure/stream_named_events.sse: missing event field control"
  ensure (ocEvents.length == 4)
    s!"openai_chat/stream_final_usage.sse: pair count {ocEvents.length}, expected 4"
  let ocPair0 ← eventAt "openai_chat/stream_final_usage.sse" ocEvents 0
  ensure (containsSubstr ocPair0.data "\"model\":\"gpt-syn-chat\"")
    "openai_chat/stream_final_usage.sse: pair 0 lacks model"
  let ocPair1 ← eventAt "openai_chat/stream_final_usage.sse" ocEvents 1
  ensure (containsSubstr ocPair1.data "\"finish_reason\":\"stop\"")
    "openai_chat/stream_final_usage.sse: pair 1 lacks finish_reason stop"
  let ocPair2 ← eventAt "openai_chat/stream_final_usage.sse" ocEvents 2
  ensure (containsSubstr ocPair2.data
      "\"usage\":{\"prompt_tokens\":8,\"completion_tokens\":4,\"total_tokens\":12}")
    "openai_chat/stream_final_usage.sse: pair 2 lacks expected usage object"
  let ocPair3 ← eventAt "openai_chat/stream_final_usage.sse" ocEvents 3
  ensure (ocPair3.data == "[DONE]")
    s!"openai_chat/stream_final_usage.sse: pair 3 data {repr ocPair3.data}, expected [DONE]"

  checkNames "openai_responses/stream_named_events.sse" orEvents
    [some "response.created", some "response.output_text.delta",
     some "response.output_text.done", some "response.completed"]
  for event in orEvents do
    ensure (event.eventName.isSome)
      "openai_responses/stream_named_events.sse: unnamed event present"
  ensure (orEvents.length == 4)
    s!"openai_responses/stream_named_events.sse: pair count {orEvents.length}, expected 4"
  let orPair0 ← eventAt "openai_responses/stream_named_events.sse" orEvents 0
  ensure (containsSubstr orPair0.data "\"usage\":{\"input_tokens\":12,\"output_tokens\":0}")
    "openai_responses/stream_named_events.sse: pair 0 lacks expected usage"
  let orPair1 ← eventAt "openai_responses/stream_named_events.sse" orEvents 1
  ensure (containsSubstr orPair1.data "\"usage\":{\"input_tokens\":12,\"output_tokens\":3}")
    "openai_responses/stream_named_events.sse: pair 1 lacks expected usage"
  let orPair2 ← eventAt "openai_responses/stream_named_events.sse" orEvents 2
  ensure (containsSubstr orPair2.data "\"text\":\"syn-or-ok\"")
    "openai_responses/stream_named_events.sse: pair 2 lacks expected text"
  let orPair3 ← eventAt "openai_responses/stream_named_events.sse" orEvents 3
  ensure (orPair3.eventName == some "response.completed")
    s!"openai_responses/stream_named_events.sse: pair 3 name {repr orPair3.eventName}"
  ensure (containsSubstr orPair3.data "\"status\":\"completed\"")
    "openai_responses/stream_named_events.sse: pair 3 lacks completed status"
  ensure (containsSubstr orPair3.data "\"usage\":{\"input_tokens\":12,\"output_tokens\":8}")
    "openai_responses/stream_named_events.sse: pair 3 lacks expected usage"

  checkNames "anthropic_messages/stream_named_events.sse" amEvents
    [some "message_start", some "content_block_delta",
     some "message_delta", some "message_stop"]
  for event in amEvents do
    ensure (event.eventName.isSome)
      "anthropic_messages/stream_named_events.sse: unnamed event present"
  ensure (amEvents.length == 4)
    s!"anthropic_messages/stream_named_events.sse: pair count {amEvents.length}, expected 4"
  let amPair0 ← eventAt "anthropic_messages/stream_named_events.sse" amEvents 0
  ensure (containsSubstr amPair0.data "\"usage\":{\"input_tokens\":14,\"output_tokens\":0}")
    "anthropic_messages/stream_named_events.sse: pair 0 lacks expected usage"
  let amPair1 ← eventAt "anthropic_messages/stream_named_events.sse" amEvents 1
  ensure (containsSubstr amPair1.data "\"text\":\"syn-am-ok\"")
    "anthropic_messages/stream_named_events.sse: pair 1 lacks expected text"
  let amPair2 ← eventAt "anthropic_messages/stream_named_events.sse" amEvents 2
  ensure (containsSubstr amPair2.data "\"usage\":{\"input_tokens\":14,\"output_tokens\":6}")
    "anthropic_messages/stream_named_events.sse: pair 2 lacks expected usage"
  let amPair3 ← eventAt "anthropic_messages/stream_named_events.sse" amEvents 3
  ensure (amPair3.eventName == some "message_stop")
    s!"anthropic_messages/stream_named_events.sse: pair 3 name {repr amPair3.eventName}"
  ensure (containsSubstr amPair3.data "\"type\":\"message_stop\"")
    "anthropic_messages/stream_named_events.sse: pair 3 lacks message_stop type"

  checkNames "azure/stream_named_events.sse" azEvents
    [some "response.created", some "response.output_text.delta", some "response.completed"]
  for event in azEvents do
    ensure (event.eventName.isSome)
      "azure/stream_named_events.sse: unnamed event present"
  ensure (azEvents.length == 3)
    s!"azure/stream_named_events.sse: pair count {azEvents.length}, expected 3"
  let azPair0 ← eventAt "azure/stream_named_events.sse" azEvents 0
  ensure (containsSubstr azPair0.data "\"usage\":{\"input_tokens\":9,\"output_tokens\":0}")
    "azure/stream_named_events.sse: pair 0 lacks expected usage"
  let azPair1 ← eventAt "azure/stream_named_events.sse" azEvents 1
  ensure (containsSubstr azPair1.data "\"usage\":{\"input_tokens\":9,\"output_tokens\":2}")
    "azure/stream_named_events.sse: pair 1 lacks expected usage"
  let azPair2 ← eventAt "azure/stream_named_events.sse" azEvents 2
  ensure (azPair2.eventName == some "response.completed")
    s!"azure/stream_named_events.sse: pair 2 name {repr azPair2.eventName}"
  ensure (containsSubstr azPair2.data "\"status\":\"completed\"")
    "azure/stream_named_events.sse: pair 2 lacks completed status"
  ensure (containsSubstr azPair2.data "\"usage\":{\"input_tokens\":9,\"output_tokens\":5}")
    "azure/stream_named_events.sse: pair 2 lacks expected usage"

  -- A5. Inline synthetic named-event scanner boundary.
  let s1 := "event: alpha\nevent: beta\ndata: one\n\ndata: two\n\nevent: gamma\ndata: three\n\n"
  let (e1, sn1) ← ssePartitionCheck "inline last-event-wins" s1.toUTF8
  ensure (eventPairs e1 == [(some "beta", "one"), (none, "two"), (some "gamma", "three")])
    s!"inline last-event-wins: pairs {repr (eventPairs e1)}"
  ensure (sn1.eventCount == 3)
    s!"inline last-event-wins: eventCount {sn1.eventCount}, expected 3"

  let s2 := "event: crlf\r\ndata: payload\r\n\r\n"
  let (e2, _) ← ssePartitionCheck "inline crlf named" s2.toUTF8
  ensure (eventPairs e2 == [(some "crlf", "payload")])
    s!"inline crlf named: pairs {repr (eventPairs e2)}"

  let s3 := "data: first\nevent: late\ndata: second\n\n"
  let (e3, _) ← ssePartitionCheck "inline late event name" s3.toUTF8
  ensure (eventPairs e3 == [(some "late", "first\nsecond")])
    s!"inline late event name: pairs {repr (eventPairs e3)}"

  let s4 := "event: ping\n\n"
  let s4Bytes := s4.toUTF8
  let (e4, sn4) ← ssePartitionCheck "inline data-less named record" s4Bytes
  ensure (eventPairs e4 == []) s!"inline data-less named record: pairs {repr (eventPairs e4)}"
  ensure (sn4.eventCount == 0) s!"inline data-less named record: eventCount {sn4.eventCount}"
  ensure (sn4.breach == none) s!"inline data-less named record: breach {repr sn4.breach}"
  ensure (!sn4.pendingEventAtEnd) "inline data-less named record: pending event at end"
  ensure (sn4.framedBytes == sn4.observedBytes && sn4.framedBytes == s4Bytes.size)
    s!"inline data-less named record: framed {sn4.framedBytes}, observed {sn4.observedBytes}, size {s4Bytes.size}"

  let s5 := "event: ping\n\ndata: tail\n\n"
  let (e5, sn5) ← ssePartitionCheck "inline reset after data-less named record" s5.toUTF8
  ensure (eventPairs e5 == [(none, "tail")])
    s!"inline reset after data-less named record: pairs {repr (eventPairs e5)}"
  ensure (sn5.eventCount == 1)
    s!"inline reset after data-less named record: eventCount {sn5.eventCount}, expected 1"

  let s6 := "event: dangling"
  let s6Bytes := s6.toUTF8
  let (e6, sn6) ← ssePartitionCheck "inline dangling event name" s6Bytes
  ensure (eventPairs e6 == []) s!"inline dangling event name: pairs {repr (eventPairs e6)}"
  ensure sn6.pendingEventAtEnd "inline dangling event name: pendingEventAtEnd is false"
  ensure (sn6.eventCount == 0)
    s!"inline dangling event name: eventCount {sn6.eventCount}, expected 0"
  ensure (sn6.breach == none) s!"inline dangling event name: breach {repr sn6.breach}"
  ensure (sn6.framedBytes == sn6.observedBytes && sn6.framedBytes == s6Bytes.size)
    s!"inline dangling event name: framed {sn6.framedBytes}, observed {sn6.observedBytes}, size {s6Bytes.size}"

  -- A6. Inline observer named-terminal boundary.
  let namedTerminal :=
    "event: response.completed\ndata: {\"id\":\"resp_syn_inline\",\"status\":\"completed\"}\n\n"
  let namedSnap ← observePartitionCheck "inline named-terminal" namedTerminal.toUTF8
  ensure (!namedSnap.done) "inline named-terminal: done is true"
  let namedOutcome := Llm.DeepSeek.classifyCleanEnd namedSnap
  ensure (namedOutcome == .truncated)
    s!"inline named-terminal: classification {repr namedOutcome}, expected truncated"
  ensure (namedOutcome != .success) "inline named-terminal: classified success"
  ensure (namedSnap.eventCount == 1)
    s!"inline named-terminal: eventCount {namedSnap.eventCount}, expected 1"
  ensure (namedSnap.jsonEventCount == 1)
    s!"inline named-terminal: jsonEventCount {namedSnap.jsonEventCount}, expected 1"
  ensure (namedSnap.invalidEventCount == 0)
    s!"inline named-terminal: invalidEventCount {namedSnap.invalidEventCount}, expected 0"
  ensure (namedSnap.usage.availability == .unknown)
    s!"inline named-terminal: usage availability {repr namedSnap.usage.availability}, expected unknown"
  ensure (!namedSnap.sawErrorEvent) "inline named-terminal: sawErrorEvent is true"
  ensure (namedSnap.breach == none) s!"inline named-terminal: breach {repr namedSnap.breach}"
  ensure (!namedSnap.pendingEventAtEnd) "inline named-terminal: pending event at end"

  let doneSnap := observeChunks StreamLimits.default ["data: [DONE]\n\n".toUTF8]
  ensure doneSnap.done "inline [DONE] control: done is false"
  let doneOutcome := Llm.DeepSeek.classifyCleanEnd doneSnap
  ensure (doneOutcome == .success)
    s!"inline [DONE] control: classification {repr doneOutcome}, expected success"
  ensure (doneSnap.eventCount == 1)
    s!"inline [DONE] control: eventCount {doneSnap.eventCount}, expected 1"
  ensure (doneSnap.jsonEventCount == 0)
    s!"inline [DONE] control: jsonEventCount {doneSnap.jsonEventCount}, expected 0"
  ensure (doneSnap.usage.availability == .unknown)
    s!"inline [DONE] control: usage availability {repr doneSnap.usage.availability}, expected unknown"
  ensure (namedOutcome != doneOutcome)
    "inline named-terminal: classification matches the [DONE] control classification"

  -- A7. DeepSeek observer on the fixture streams.
  let ocObs ← observePartitionCheck "openai_chat/stream_final_usage.sse observer" ocBytes
  ensure ocObs.done "openai_chat observer: done is false"
  ensure (classifyCleanEnd ocObs == .success)
    s!"openai_chat observer: classification {repr (classifyCleanEnd ocObs)}, expected success"
  ensure (ocObs.eventCount == 4)
    s!"openai_chat observer: eventCount {ocObs.eventCount}, expected 4"
  ensure (ocObs.jsonEventCount == 3)
    s!"openai_chat observer: jsonEventCount {ocObs.jsonEventCount}, expected 3"
  ensure (ocObs.invalidEventCount == 0)
    s!"openai_chat observer: invalidEventCount {ocObs.invalidEventCount}, expected 0"
  ensure (ocObs.usageEventCount == 1)
    s!"openai_chat observer: usageEventCount {ocObs.usageEventCount}, expected 1"
  ensure (ocObs.usage.availability == .complete)
    s!"openai_chat observer: usage availability {repr ocObs.usage.availability}, expected complete"
  ensure (ocObs.usage.input == .known 8)
    s!"openai_chat observer: input {repr ocObs.usage.input}, expected known 8"
  ensure (ocObs.usage.output == .known 4)
    s!"openai_chat observer: output {repr ocObs.usage.output}, expected known 4"
  ensure (ocObs.usage.totalReported == .known 12)
    s!"openai_chat observer: totalReported {repr ocObs.usage.totalReported}, expected known 12"
  ensure ocObs.trailingUsage "openai_chat observer: trailingUsage is false"
  ensure (ocObs.breach == none) s!"openai_chat observer: breach {repr ocObs.breach}"

  let orObs ← observePartitionCheck "openai_responses/stream_named_events.sse observer" orBytes
  ensure (!orObs.done) "openai_responses observer: done is true"
  ensure (classifyCleanEnd orObs == .truncated)
    s!"openai_responses observer: classification {repr (classifyCleanEnd orObs)}, expected truncated"
  ensure (classifyCleanEnd orObs != .success)
    "openai_responses observer: classified success"
  ensure (orObs.eventCount == 4)
    s!"openai_responses observer: eventCount {orObs.eventCount}, expected 4"
  ensure (orObs.jsonEventCount == 4)
    s!"openai_responses observer: jsonEventCount {orObs.jsonEventCount}, expected 4"
  ensure (orObs.invalidEventCount == 0)
    s!"openai_responses observer: invalidEventCount {orObs.invalidEventCount}, expected 0"
  ensure (orObs.usageEventCount == 3)
    s!"openai_responses observer: usageEventCount {orObs.usageEventCount}, expected 3"
  ensure (orObs.usage.availability == .partial)
    s!"openai_responses observer: usage availability {repr orObs.usage.availability}, expected partial"
  ensure (orObs.usage.availability != .complete)
    "openai_responses observer: usage availability is complete"
  ensure (orObs.breach == none) s!"openai_responses observer: breach {repr orObs.breach}"
  ensure (!orObs.pendingEventAtEnd) "openai_responses observer: pending event at end"

  let amObs ← observePartitionCheck "anthropic_messages/stream_named_events.sse observer" amBytes
  ensure (!amObs.done) "anthropic_messages observer: done is true"
  ensure (classifyCleanEnd amObs == .truncated)
    s!"anthropic_messages observer: classification {repr (classifyCleanEnd amObs)}, expected truncated"
  ensure (classifyCleanEnd amObs != .success)
    "anthropic_messages observer: classified success"
  ensure (amObs.eventCount == 4)
    s!"anthropic_messages observer: eventCount {amObs.eventCount}, expected 4"
  ensure (amObs.jsonEventCount == 4)
    s!"anthropic_messages observer: jsonEventCount {amObs.jsonEventCount}, expected 4"
  ensure (amObs.invalidEventCount == 0)
    s!"anthropic_messages observer: invalidEventCount {amObs.invalidEventCount}, expected 0"
  ensure (amObs.usageEventCount == 1)
    s!"anthropic_messages observer: usageEventCount {amObs.usageEventCount}, expected 1"
  ensure (amObs.usage.availability == .partial)
    s!"anthropic_messages observer: usage availability {repr amObs.usage.availability}, expected partial"
  ensure (amObs.usage.availability != .complete)
    "anthropic_messages observer: usage availability is complete"
  ensure (amObs.breach == none) s!"anthropic_messages observer: breach {repr amObs.breach}"
  ensure (!amObs.pendingEventAtEnd) "anthropic_messages observer: pending event at end"

  let azObs ← observePartitionCheck "azure/stream_named_events.sse observer" azBytes
  ensure (!azObs.done) "azure observer: done is true"
  ensure (classifyCleanEnd azObs == .truncated)
    s!"azure observer: classification {repr (classifyCleanEnd azObs)}, expected truncated"
  ensure (classifyCleanEnd azObs != .success)
    "azure observer: classified success"
  ensure (azObs.eventCount == 3)
    s!"azure observer: eventCount {azObs.eventCount}, expected 3"
  ensure (azObs.jsonEventCount == 3)
    s!"azure observer: jsonEventCount {azObs.jsonEventCount}, expected 3"
  ensure (azObs.invalidEventCount == 0)
    s!"azure observer: invalidEventCount {azObs.invalidEventCount}, expected 0"
  ensure (azObs.usageEventCount == 3)
    s!"azure observer: usageEventCount {azObs.usageEventCount}, expected 3"
  ensure (azObs.usage.availability == .partial)
    s!"azure observer: usage availability {repr azObs.usage.availability}, expected partial"
  ensure (azObs.usage.availability != .complete)
    "azure observer: usage availability is complete"
  ensure (azObs.breach == none) s!"azure observer: breach {repr azObs.breach}"
  ensure (!azObs.pendingEventAtEnd) "azure observer: pending event at end"

  -- A8. Wire descriptor and request-body fixture facts.
  for spec in groups do
    let (_, bodyText, desc) ← readGroupDescriptor root spec
    ensure (desc.provider == spec.provider)
      s!"{spec.group}/options.txt: provider {desc.provider}, expected {spec.provider}"
    ensure (desc.operation == spec.operation)
      s!"{spec.group}/options.txt: operation {desc.operation}, expected {spec.operation}"
    ensure (desc.path == spec.path)
      s!"{spec.group}/options.txt: path {desc.path}, expected {spec.path}"
    ensure (desc.query == spec.query)
      s!"{spec.group}/options.txt: query {repr desc.query}, expected {repr spec.query}"
    ensure (desc.headers == spec.headers)
      s!"{spec.group}/options.txt: headers {repr desc.headers}, expected {repr spec.headers}"
    match Llm.Json.parseStrictJson RequestLimits.default bodyText.toUTF8 with
    | .error error =>
        throw <| IO.userError s!"{spec.group}/request.json: parse error {repr error}"
    | .ok node =>
        match node with
        | .object members =>
            match Llm.DeepSeek.findMember "model" members with
            | some (.string model) =>
                ensure (model == spec.model)
                  s!"{spec.group}/request.json: model {repr model}, expected {spec.model}"
            | other =>
                throw <| IO.userError
                  s!"{spec.group}/request.json: model member {repr other}, expected string"
            match Llm.DeepSeek.findMember "stream" members with
            | some (.bool true) => pure ()
            | other =>
                throw <| IO.userError
                  s!"{spec.group}/request.json: stream member {repr other}, expected bool true"
        | _ => throw <| IO.userError s!"{spec.group}/request.json: root is not an object"

  -- A9. Options/deployment/query stay outside the body and travel through generic assembly.
  let admitted ← expectOk "deepseek chatCompletions admission"
    (Llm.Request.admit RequestLimits.default {
      provider := ProviderId.deepSeek
      operation := .chatCompletions
      body := deepSeekBody.toUTF8
      nativeHeaders := []
    })
  -- A10 control: the DeepSeek chatCompletions admission succeeds with the expected summary.
  let reqSummary := Llm.Request.summary admitted
  ensure (reqSummary.provider == ProviderId.deepSeek)
    "deepseek admission: provider changed"
  ensure (reqSummary.operation == .chatCompletions)
    "deepseek admission: operation changed"
  ensure (reqSummary.requestedModel == "deepseek-chat")
    s!"deepseek admission: requestedModel {reqSummary.requestedModel}"
  ensure (reqSummary.mode == .stream) "deepseek admission: mode changed"
  let deploymentId ← expectOk "deployment id"
    (DeploymentId.ofString "deploy-syn-provider-wire")
  let origin ← expectOk "origin" (Origin.ofString "https://upstream.invalid")
  let ref ← expectOk "credential ref"
    (CredentialRef.ofString "env:SYNTHETIC_PROVIDER_WIRE_KEY")
  let deployment : Deployment := {
    id := deploymentId
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := ref
    usageRole := .owner
  }
  let registry ← expectOk "deployment registry"
    (DeploymentRegistry.ofList [deployment])
  let plan ← expectOk "deepseek plan" (Llm.Request.plan registry admitted)
  ensure (Llm.Request.planUpstreamModel plan == "deepseek-chat")
    "deepseek plan: upstream model changed"
  ensure (Llm.Request.planMode plan == .stream)
    "deepseek plan: mode changed"
  let sealedBody := deepSeekBody.toUTF8

  for spec in groups do
    let (optionsText, requestBodyText, desc) ← readGroupDescriptor root spec
    let descriptorTokens := [desc.path] ++
      (match desc.query with | some query => [query] | none => [])
      ++ desc.headers.map (fun header => header.1)
      ++ desc.headers.map (fun header => header.2)
      ++ spec.extraBodyAbsentTokens
    let assembled ← expectOk s!"{spec.group}: assemble upstream"
      (Llm.Request.assembleUpstream plan desc.path desc.query desc.headers)
    ensure (Llm.Request.Generic.method assembled == "POST")
      s!"{spec.group}: assembled method changed"
    ensure (Llm.Request.Generic.origin assembled == Origin.render (Llm.Request.planOrigin plan))
      s!"{spec.group}: assembled origin differs from rendered plan origin"
    ensure (Llm.Request.Generic.origin assembled == "https://upstream.invalid")
      s!"{spec.group}: assembled origin changed"
    ensure (Llm.Request.Generic.path assembled == desc.path)
      s!"{spec.group}: assembled path changed"
    ensure (Llm.Request.Generic.query assembled == desc.query)
      s!"{spec.group}: assembled query changed"
    ensure (Llm.Request.Generic.headers assembled == desc.headers)
      s!"{spec.group}: assembled headers changed"
    ensure (Llm.Request.Generic.bodyBytes assembled == sealedBody)
      s!"{spec.group}: assembled body bytes changed"
    let assembledBodyText ←
      match String.fromUTF8? (Llm.Request.Generic.bodyBytes assembled) with
      | some text => pure text
      | none => throw <| IO.userError s!"{spec.group}: assembled body is not UTF-8"
    for token in descriptorTokens do
      ensure (containsSubstr optionsText token)
        s!"{spec.group}: detector control missing descriptor token {token} in options"
      ensure (!containsSubstr requestBodyText token)
        s!"{spec.group}: option token {token} appears in request body fixture"
      ensure (!containsSubstr deepSeekBody token)
        s!"{spec.group}: option token {token} appears in sealed body"
      ensure (!containsSubstr assembledBodyText token)
        s!"{spec.group}: option token {token} appears in assembled body"

  -- A10. Provider admission boundary: openai chatCompletions is admitted; other providers
  -- and unsupported openai operations are refused before body parsing.
  let openaiProvider ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openaiProvider == "openai")
    "openai provider wire name control failed"
  let openaiBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider wire prompt\"}]}"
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
        "refusal detector control: refused provider did not yield unsupported provider"
      expectRefusal "refusal detector control" refusedControlRes
        .unsupportedParameter (some "provider")
  | .ok _ =>
      throw <| IO.userError "refusal detector control: expected refused provider, got ok"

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
  let anthropicProvider ← expectOk "provider anthropic" (ProviderId.ofString "anthropic")
  ensure (ProviderId.value anthropicProvider == "anthropic")
    "anthropic provider wire name control failed"
  expectRefusal "anthropic chatCompletions unsupported operation"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropicProvider
      operation := .chatCompletions
      body := "not json".toUTF8
      nativeHeaders := []
    }) .unsupportedParameter (some "operation")
  expectRefusal "anthropic responses unsupported operation"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropicProvider
      operation := .responses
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

  -- A11. Provider-neutral `Llm/` module and import surface.
  let llmFiles ← listLeanFiles (root / "Llm") ""
  exactSet "Llm modules" llmFiles expectedLlmFiles
  ensure (llmFiles.contains "DeepSeek/Sse.lean"
      && llmFiles.contains "DeepSeek/Observe.lean"
      && llmFiles.contains "Request.lean")
    "Llm module walker control: listed files lack existing DeepSeek or Request modules"
  let moduleTokens := ["Azure", "azure"]
  ensure (moduleTokens.any (fun token => containsSubstr "Azure/Messages.lean" token))
    "module-name detector control did not match Azure/Messages.lean"
  ensure (!(moduleTokens.any (fun token => containsSubstr "OpenAI/Inspect.lean" token)))
    "module-name detector control false-positive on OpenAI/Inspect.lean"
  ensure (!(moduleTokens.any (fun token => containsSubstr "Anthropic/Inspect.lean" token)))
    "module-name detector control false-positive on Anthropic/Inspect.lean"
  for name in llmFiles do
    for token in moduleTokens do
      ensure (!containsSubstr name token)
        s!"Llm module boundary: unexpected provider module {name}"
  let forbiddenImports := [
    "LeanIn", "Http", "Gateway", "Otel", "Telemetry", "Azure", "azure"
  ]
  ensure (forbiddenImports.any (fun token => containsSubstr "import Llm.Gateway" token))
    "import detector control did not match import Llm.Gateway"
  ensure (containsSubstr "import Llm.Gateway" "Gateway")
    "import detector control did not match Gateway in import Llm.Gateway"
  ensure (forbiddenImports.any (fun token => containsSubstr "import Llm.Azure" token))
    "import detector control did not match Azure in import Llm.Azure"
  ensure (!(forbiddenImports.any (fun token => containsSubstr "import Llm.Anthropic" token)))
    "import detector control false-positive on import Llm.Anthropic"
  ensure (!(forbiddenImports.any (fun token => containsSubstr "import Llm.Anthropic.Inspect" token)))
    "import detector control false-positive on import Llm.Anthropic.Inspect"
  ensure (!(forbiddenImports.any (fun token => containsSubstr "import Llm.Limits" token)))
    "import detector control false-positive on import Llm.Limits"
  for name in llmFiles do
    let source ← IO.FS.readFile (root / "Llm" / name)
    for line in source.splitOn "\n" do
      if line.startsWith "import " then
        for token in forbiddenImports do
          ensure (!containsSubstr line token)
            s!"Llm/{name}: forbidden import line {line}"

  IO.println "C15a: PASS"
