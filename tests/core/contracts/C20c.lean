import Llm

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Lifecycle
open Llm.Snapshot
open Llm.Anthropic

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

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

def readFixtureBytes (root : System.FilePath) (group name : String) : IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / group / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: expected {code.wireName}, got {error.code.wireName}"
      ensure (error.param == param)
        s!"{name}: expected param {repr param}, got {repr error.param}"

def expectFinite (name : String) (status : Nat) (body : ByteArray)
    (outcome : AttemptOutcome) : IO Llm.Anthropic.FiniteResult := do
  let result := Llm.Anthropic.classifyFinite status body
  ensure (result.outcome == outcome)
    s!"{name}: outcome {repr result.outcome}, expected {repr outcome}"
  pure result

def checkParsedCommon (name : String) (snap : ObserveSnapshot) (body : ByteArray) : IO Unit := do
  ensure snap.done s!"{name}: done is false"
  ensure (!snap.trailingUsage) s!"{name}: trailingUsage is true"
  ensure (snap.eventCount == 0) s!"{name}: eventCount {snap.eventCount}, expected 0"
  ensure (snap.jsonEventCount == 1)
    s!"{name}: jsonEventCount {snap.jsonEventCount}, expected 1"
  ensure (snap.invalidEventCount == 0)
    s!"{name}: invalidEventCount {snap.invalidEventCount}, expected 0"
  ensure (snap.observedBytes == body.size)
    s!"{name}: observedBytes {snap.observedBytes}, expected {body.size}"
  ensure (snap.breach == none) s!"{name}: breach {repr snap.breach}, expected none"
  ensure (!snap.pendingEventAtEnd) s!"{name}: pendingEventAtEnd is true"
  ensure (!snap.observationTruncated) s!"{name}: observationTruncated is true"

def checkMalformedFields (name : String) (snap : ObserveSnapshot) (bytes : ByteArray) : IO Unit := do
  ensure (!snap.done) s!"{name}: malformed done is true"
  ensure (snap.usage == UsageReport.empty)
    s!"{name}: malformed usage {repr snap.usage}, expected empty"
  ensure (snap.finishReason == none)
    s!"{name}: malformed finishReason {repr snap.finishReason}, expected none"
  ensure (snap.observedModel == none)
    s!"{name}: malformed observedModel {repr snap.observedModel}, expected none"
  ensure (!snap.trailingUsage) s!"{name}: malformed trailingUsage is true"
  ensure (snap.eventCount == 0) s!"{name}: malformed eventCount {snap.eventCount}"
  ensure (snap.jsonEventCount == 0) s!"{name}: malformed jsonEventCount {snap.jsonEventCount}"
  ensure (snap.invalidEventCount == 0)
    s!"{name}: malformed invalidEventCount {snap.invalidEventCount}"
  ensure (snap.usageEventCount == 0)
    s!"{name}: malformed usageEventCount {snap.usageEventCount}"
  ensure (snap.observedBytes == bytes.size)
    s!"{name}: malformed observedBytes {snap.observedBytes}, expected {bytes.size}"
  ensure (snap.breach == none) s!"{name}: malformed breach {repr snap.breach}"
  ensure (!snap.sawErrorEvent) s!"{name}: malformed sawErrorEvent is true"
  ensure (snap.errorEventType == none)
    s!"{name}: malformed errorEventType {repr snap.errorEventType}"
  ensure (snap.errorEventCode == none)
    s!"{name}: malformed errorEventCode {repr snap.errorEventCode}"
  ensure (!snap.pendingEventAtEnd) s!"{name}: malformed pendingEventAtEnd is true"
  ensure (!snap.observationTruncated) s!"{name}: malformed observationTruncated is true"

def expectSuccessBytes (name : String) (body : ByteArray) :
    IO Llm.Anthropic.FiniteResult := do
  let result ← expectFinite name 200 body .success
  let snap := result.snapshot
  checkParsedCommon name snap body
  ensure (!snap.sawErrorEvent) s!"{name}: success snapshot saw error event"
  ensure (snap.errorEventType == none && snap.errorEventCode == none)
    s!"{name}: success snapshot retained error fields"
  pure result

def expectSuccess (name body : String) : IO Llm.Anthropic.FiniteResult :=
  expectSuccessBytes name body.toUTF8

def expectMalformed (name body : String) : IO Unit := do
  let bytes := body.toUTF8
  let result ← expectFinite name 200 bytes .malformedStream
  ensure (result.snapshot == Llm.Anthropic.malformedSnapshot bytes)
    s!"{name}: malformed snapshot differs: {repr result.snapshot}"
  checkMalformedFields name result.snapshot bytes

def readAnthropicFixture (root : System.FilePath) (name : String) :
    IO (ByteArray × String) := do
  let bytes ← readFixtureBytes root "anthropic_messages" name
  match String.fromUTF8? bytes with
  | some text => return (bytes, text)
  | none => throw (IO.userError s!"anthropic_messages/{name}: fixture is not valid UTF-8")

def parseSnapshotOk (name : String) (body : ByteArray) : IO ObserveSnapshot := do
  match Llm.Anthropic.parseFiniteSnapshot body with
  | .ok snap => return snap
  | .error error =>
      throw (IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}")

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16
  let readFixture := readAnthropicFixture root
  let parseOk := parseSnapshotOk

  -- 1. Fixture success: text, with usage and no retained message text.
  let (textBytes, textText) ← readFixture "response_text.json"
  let textResult ← expectSuccessBytes "response_text.json" textBytes
  let textSnap := textResult.snapshot
  ensure (textSnap.observedModel == some "claude-syn-messages")
    s!"response_text.json: model {repr textSnap.observedModel}"
  ensure (textSnap.finishReason == some "end_turn")
    s!"response_text.json: finishReason {repr textSnap.finishReason}"
  ensure (textSnap.usage.availability == .complete
      && textSnap.usage.input == .known 12
      && textSnap.usage.output == .known 7
      && textSnap.usage.cacheRead == .missing
      && textSnap.usage.cacheWrite == .missing
      && textSnap.usage.totalReported == .missing
      && textSnap.usage.reasoning == .missing
      && textSnap.usage.nativeExtras == []
      && textSnap.usage.derivedTotal == .known 19)
    s!"response_text.json: usage {repr textSnap.usage}"
  ensure (textSnap.usageEventCount == 1 && textSnap.observedBytes == textBytes.size)
    s!"response_text.json: counts {repr textSnap}"
  ensure (containsSubstr textText "\"synthetic response text\"")
    "response_text.json: raw fixture lacks response text control"
  ensure (!containsSubstr s!"{repr textSnap}" "synthetic response text")
    "response_text.json: snapshot retained response text"

  -- 2. Fixture success: tool_use with cache usage and no retained block payload.
  let (toolBytes, toolText) ← readFixture "response_tool_use.json"
  let toolResult ← expectSuccessBytes "response_tool_use.json" toolBytes
  let toolSnap := toolResult.snapshot
  ensure (toolSnap.observedModel == some "claude-syn-messages")
    s!"response_tool_use.json: model {repr toolSnap.observedModel}"
  ensure (toolSnap.finishReason == some "tool_use")
    s!"response_tool_use.json: finishReason {repr toolSnap.finishReason}"
  ensure (toolSnap.usage.availability == .complete
      && toolSnap.usage.input == .known 15
      && toolSnap.usage.output == .known 9
      && toolSnap.usage.cacheRead == .known 4
      && toolSnap.usage.cacheWrite == .known 6
      && toolSnap.usage.totalReported == .missing
      && toolSnap.usage.reasoning == .missing
      && toolSnap.usage.nativeExtras == []
      && toolSnap.usage.derivedTotal == .known 24)
    s!"response_tool_use.json: usage {repr toolSnap.usage}"
  ensure (toolSnap.usageEventCount == 1 && toolSnap.observedBytes == toolBytes.size)
    s!"response_tool_use.json: counts {repr toolSnap}"
  ensure (containsSubstr toolText "synthetic_tool")
    "response_tool_use.json: raw fixture lacks tool name control"
  ensure (containsSubstr toolText "synthetic")
    "response_tool_use.json: raw fixture lacks input token control"
  ensure (!containsSubstr s!"{repr toolSnap}" "synthetic_tool")
    "response_tool_use.json: snapshot retained tool name"
  ensure (!containsSubstr s!"{repr toolSnap}" "synthetic")
    "response_tool_use.json: snapshot retained input token"
  ensure (!containsSubstr s!"{repr toolResult}" "synthetic_tool")
    "response_tool_use.json: result retained tool name"
  ensure (!containsSubstr s!"{repr toolResult}" "synthetic")
    "response_tool_use.json: result retained input token"

  -- 3. Fixture success: missing usage stays unknown and empty.
  let (missingUsageBytes, _) ← readFixture "response_missing_usage.json"
  let missingUsageResult ←
    expectSuccessBytes "response_missing_usage.json" missingUsageBytes
  let missingUsageSnap := missingUsageResult.snapshot
  ensure (missingUsageSnap.observedModel == some "claude-syn-messages")
    s!"response_missing_usage.json: model {repr missingUsageSnap.observedModel}"
  ensure (missingUsageSnap.finishReason == some "max_tokens")
    s!"response_missing_usage.json: finishReason {repr missingUsageSnap.finishReason}"
  ensure (missingUsageSnap.usage == UsageReport.empty
      && missingUsageSnap.usage.availability == .unknown
      && missingUsageSnap.usageEventCount == 0)
    s!"response_missing_usage.json: usage {repr missingUsageSnap.usage}"
  ensure (missingUsageSnap.observedBytes == missingUsageBytes.size)
    "response_missing_usage.json: observed bytes"

  -- 4. Fixture 200 provider error with bounded code and no retained message.
  let (errorBytes, errorText) ← readFixture "response_error.json"
  let errorResult ← expectFinite "response_error.json" 200 errorBytes
    (.providerError none (some "synthetic_error_code"))
  let errorSnap := errorResult.snapshot
  checkParsedCommon "response_error.json" errorSnap errorBytes
  ensure (errorSnap.sawErrorEvent
      && errorSnap.errorEventType == some "invalid_request_error"
      && errorSnap.errorEventCode == some "synthetic_error_code")
    s!"response_error.json: error fields {repr errorSnap}"
  ensure (errorSnap.observedModel == none && errorSnap.finishReason == none
      && errorSnap.usage == UsageReport.empty
      && errorSnap.usageEventCount == 0 && errorSnap.done
      && errorSnap.jsonEventCount == 1 && errorSnap.eventCount == 0
      && errorSnap.invalidEventCount == 0
      && errorSnap.observedBytes == errorBytes.size
      && errorSnap.breach == none && !errorSnap.pendingEventAtEnd
      && !errorSnap.observationTruncated)
    s!"response_error.json: snapshot {repr errorSnap}"
  ensure (containsSubstr errorText "synthetic provider error payload marker")
    "response_error.json: raw fixture lacks payload marker control"
  ensure (!containsSubstr s!"{repr errorSnap}" "synthetic provider error payload marker")
    "response_error.json: snapshot retained provider message marker"
  ensure (!containsSubstr s!"{repr errorResult}" "synthetic provider error payload marker")
    "response_error.json: result retained provider message marker"

  -- 5. Inline success shapes: inert unknown object block beside a recognized block,
  -- tool_use with name, and text plus tool_use arrays.
  let inertTextBody :=
    "{\"type\":\"message\",\"model\":\"claude-syn-inline\",\"stop_reason\":\"end_turn\"," ++
      "\"content\":[{\"type\":\"thinking\",\"thinking\":\"synthetic\"}," ++
      "{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  let inertTextResult ← expectSuccess "inline text with inert block" inertTextBody
  let inertTextSnap := inertTextResult.snapshot
  ensure (inertTextSnap.observedModel == some "claude-syn-inline")
    s!"inline text with inert block: model {repr inertTextSnap.observedModel}"
  ensure (inertTextSnap.finishReason == some "end_turn")
    s!"inline text with inert block: finishReason {repr inertTextSnap.finishReason}"
  let inlineToolBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"tool_use\",\"name\":\"synthetic_tool\"," ++
      "\"input\":{\"secret\":\"synthetic-tool-argument\"}}]}"
  let inlineToolResult ← expectSuccess "inline tool_use" inlineToolBody
  let inlineToolSnap := inlineToolResult.snapshot
  ensure (containsSubstr inlineToolBody "synthetic_tool")
    "inline tool_use: raw body lacks tool name control"
  ensure (containsSubstr inlineToolBody "synthetic-tool-argument")
    "inline tool_use: raw body lacks input argument control"
  ensure (!containsSubstr s!"{repr inlineToolSnap}" "synthetic_tool")
    "inline tool_use: snapshot retained tool name"
  ensure (!containsSubstr s!"{repr inlineToolSnap}" "synthetic-tool-argument")
    "inline tool_use: snapshot retained input argument"
  ensure (!containsSubstr s!"{repr inlineToolResult}" "synthetic_tool")
    "inline tool_use: result retained tool name"
  ensure (!containsSubstr s!"{repr inlineToolResult}" "synthetic-tool-argument")
    "inline tool_use: result retained input argument"
  let multiBlockBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}," ++
      "{\"type\":\"tool_use\",\"name\":\"synthetic_tool\",\"input\":{}}]}"
  let _ ← expectSuccess "inline text and tool_use blocks" multiBlockBody

  -- 6. Success-shape rejection returns malformedStream with the malformed snapshot.
  let malformedBodies : List (String × String) := [
    ("wrong top-level type",
      "{\"type\":\"event\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"),
    ("error type without error object",
      "{\"type\":\"error\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"),
    ("missing top-level type",
      "{\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"),
    ("numeric top-level type",
      "{\"type\":1,\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"),
    ("missing content", "{\"type\":\"message\"}"),
    ("empty content", "{\"type\":\"message\",\"content\":[]}"),
    ("object content",
      "{\"type\":\"message\",\"content\":{\"type\":\"text\",\"text\":\"synthetic\"}}"),
    ("string content", "{\"type\":\"message\",\"content\":\"synthetic\"}"),
    ("null content", "{\"type\":\"message\",\"content\":null}"),
    ("non-object content item beside recognized block",
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"},\"synthetic\"]}"),
    ("only unknown block",
      "{\"type\":\"message\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"synthetic\"}]}"),
    ("text block missing text", "{\"type\":\"message\",\"content\":[{\"type\":\"text\"}]}"),
    ("text block numeric text",
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":1}]}"),
    ("tool_use block missing name",
      "{\"type\":\"message\",\"content\":[{\"type\":\"tool_use\",\"input\":{}}]}"),
    ("tool_use block null name",
      "{\"type\":\"message\",\"content\":[{\"type\":\"tool_use\",\"name\":null}]}"),
    ("non-string block type",
      "{\"type\":\"message\",\"content\":[{\"type\":1,\"text\":\"synthetic\"}]}")
  ]
  for (label, body) in malformedBodies do
    expectMalformed s!"malformed shape: {label}" body

  -- 7. stop_reason maps raw string values; non-string or absent stays none.
  for reason in ["end_turn", "max_tokens", "stop_sequence", "tool_use", "pause_turn",
      "refusal"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"stop_reason\":\"" ++ reason ++ "\"}"
    let result ← expectSuccess ("stop_reason " ++ reason) body
    ensure (result.snapshot.finishReason == some reason)
      s!"stop_reason {reason}: {repr result.snapshot.finishReason}"
  for badStopReason in ["1", "null", "[]", "{}"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"stop_reason\":" ++ badStopReason ++ "}"
    let result ← expectSuccess ("bad stop_reason " ++ badStopReason) body
    ensure (result.snapshot.finishReason == none)
      s!"bad stop_reason {badStopReason}: {repr result.snapshot.finishReason}"
  let noStopResult ← expectSuccess "absent stop_reason"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  ensure (noStopResult.snapshot.finishReason == none)
    "absent stop_reason: finishReason is not none"

  -- 8. Model maps only a string member; non-string or absent stays none.
  for badModel in ["1", "null", "[]", "{}"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"model\":" ++ badModel ++ "}"
    let result ← expectSuccess ("bad model " ++ badModel) body
    ensure (result.snapshot.observedModel == none)
      s!"bad model {badModel}: {repr result.snapshot.observedModel}"
  let noModelResult ← expectSuccess "absent model"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  ensure (noModelResult.snapshot.observedModel == none)
    "absent model: observedModel is not none"

  -- 9. Usage mapping: zero distinct from missing, partial, non-natural and absent usage.
  let zeroUsageBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"usage\":{\"input_tokens\":0,\"output_tokens\":0," ++
      "\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}"
  let zeroResult ← expectSuccess "zero usage" zeroUsageBody
  let zeroSnap := zeroResult.snapshot
  ensure (zeroSnap.usage.availability == .complete
      && zeroSnap.usage.input == .known 0
      && zeroSnap.usage.output == .known 0
      && zeroSnap.usage.cacheRead == .known 0
      && zeroSnap.usage.cacheWrite == .known 0
      && zeroSnap.usage.totalReported == .missing
      && zeroSnap.usage.reasoning == .missing
      && zeroSnap.usage.derivedTotal == .known 0
      && zeroSnap.usageEventCount == 1)
    s!"zero usage: {repr zeroSnap.usage}"
  ensure (zeroSnap.usage.input != .missing)
    "zero usage: known zero compared equal to missing"

  let partialUsageBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"usage\":{\"input_tokens\":5}}"
  let partialResult ← expectSuccess "partial usage" partialUsageBody
  let partialSnap := partialResult.snapshot
  ensure (partialSnap.usage.availability == .complete
      && partialSnap.usage.input == .known 5
      && partialSnap.usage.output == .missing
      && partialSnap.usage.cacheRead == .missing
      && partialSnap.usage.cacheWrite == .missing
      && partialSnap.usage.totalReported == .missing
      && partialSnap.usage.reasoning == .missing
      && partialSnap.usage.derivedTotal == .missing
      && partialSnap.usageEventCount == 1)
    s!"partial usage: {repr partialSnap.usage}"

  for badCount in ["-1", "1.5", "1e2", "\"3\"", "null", "true", "[]", "{}"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"usage\":{\"input_tokens\":" ++ badCount ++ ",\"output_tokens\":2}}"
    let result ← expectSuccess ("bad usage count " ++ badCount) body
    let usage := result.snapshot.usage
    ensure (usage.availability == .complete
        && usage.input == .missing
        && usage.output == .known 2
        && usage.derivedTotal == .missing
        && result.snapshot.usageEventCount == 1)
      s!"bad usage count {badCount}: {repr usage}"

  let emptyUsageBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"usage\":{}}"
  let emptyUsageResult ← expectSuccess "empty usage object" emptyUsageBody
  let emptyUsageSnap := emptyUsageResult.snapshot
  ensure (emptyUsageSnap.usage.availability == .complete
      && emptyUsageSnap.usage.input == .missing
      && emptyUsageSnap.usage.output == .missing
      && emptyUsageSnap.usage.totalReported == .missing
      && emptyUsageSnap.usage.cacheRead == .missing
      && emptyUsageSnap.usage.cacheWrite == .missing
      && emptyUsageSnap.usage.reasoning == .missing
      && emptyUsageSnap.usage.derivedTotal == .missing
      && emptyUsageSnap.usageEventCount == 1)
    s!"empty usage object: {repr emptyUsageSnap.usage}"

  let absentUsageBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  for usageLabel in ["absent", "null", "[]", "42", "\"synthetic\"", "true"] do
    let body :=
      if usageLabel == "absent" then absentUsageBody
      else
        "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
          "\"usage\":" ++ usageLabel ++ "}"
    let result ← expectSuccess ("non-object usage " ++ usageLabel) body
    let snap := result.snapshot
    ensure (snap.usage == UsageReport.empty
        && snap.usage.availability == .unknown
        && snap.usageEventCount == 0)
      s!"non-object usage {usageLabel}: {repr snap.usage}"

  -- 10. Provider error object extraction, precedence, fallback and 256-character bound.
  let expectMarkerError (label : String) (body : String)
      (outcomeCode : Option String) : IO Llm.Anthropic.FiniteResult := do
    ensure (containsSubstr body "synthetic-message-marker")
      s!"{label}: raw body lacks provider message marker control"
    let result ← expectFinite label 200 body.toUTF8 (.providerError none outcomeCode)
    checkParsedCommon label result.snapshot body.toUTF8
    ensure (result.snapshot.sawErrorEvent) s!"{label}: sawErrorEvent is false"
    ensure (!containsSubstr s!"{repr result.snapshot}" "synthetic-message-marker")
      s!"{label}: snapshot retained provider message marker"
    ensure (!containsSubstr s!"{repr result}" "synthetic-message-marker")
      s!"{label}: result retained provider message marker"
    pure result

  let precedenceBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"error\":{\"type\":\"api_error\",\"code\":\"synthetic_precedence\"," ++
      "\"message\":\"synthetic-message-marker\"}}"
  let precedenceResult ←
    expectMarkerError "error precedence" precedenceBody (some "synthetic_precedence")
  ensure (precedenceResult.snapshot.sawErrorEvent
      && precedenceResult.snapshot.errorEventType == some "api_error"
      && precedenceResult.snapshot.errorEventCode == some "synthetic_precedence")
    s!"error precedence: {repr precedenceResult.snapshot}"

  let typeFallbackResult ← expectMarkerError "error type fallback"
    "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"synthetic-message-marker\"}}"
    (some "overloaded_error")
  ensure (typeFallbackResult.snapshot.errorEventType == some "overloaded_error"
      && typeFallbackResult.snapshot.errorEventCode == none)
    s!"error type fallback: {repr typeFallbackResult.snapshot}"

  let codeOnlyResult ← expectMarkerError "error code only"
    "{\"type\":\"error\",\"error\":{\"code\":\"synthetic_only_code\",\"message\":\"synthetic-message-marker\"}}"
    (some "synthetic_only_code")
  ensure (codeOnlyResult.snapshot.errorEventCode == some "synthetic_only_code"
      && codeOnlyResult.snapshot.errorEventType == none)
    s!"error code only: {repr codeOnlyResult.snapshot}"

  let nonStringCodeResult ← expectMarkerError "error non-string code"
    "{\"type\":\"error\",\"error\":{\"type\":\"fallback_type\",\"code\":7,\"message\":\"synthetic-message-marker\"}}"
    (some "fallback_type")
  ensure (nonStringCodeResult.snapshot.errorEventCode == none
      && nonStringCodeResult.snapshot.errorEventType == some "fallback_type")
    s!"error non-string code: {repr nonStringCodeResult.snapshot}"

  let messageOnlyResult ← expectMarkerError "error message only"
    "{\"type\":\"error\",\"error\":{\"message\":\"synthetic-message-marker\"}}" none
  ensure (messageOnlyResult.snapshot.sawErrorEvent
      && messageOnlyResult.snapshot.errorEventType == none
      && messageOnlyResult.snapshot.errorEventCode == none)
    s!"error message only: {repr messageOnlyResult.snapshot}"

  let longCode := String.ofList (List.replicate 300 'c')
  let boundedCode := String.ofList (longCode.toList.take 256)
  ensure (boundedCode.length == 256)
    s!"bounded error code control length {boundedCode.length}"
  let longCodeBody :=
    "{\"type\":\"error\",\"error\":{\"code\":\"" ++ longCode ++ "\",\"type\":\"synthetic_type\"}}"
  let longCodeResult ← expectFinite "error code bound" 200 longCodeBody.toUTF8
    (.providerError none (some boundedCode))
  checkParsedCommon "error code bound" longCodeResult.snapshot longCodeBody.toUTF8
  ensure (longCodeResult.snapshot.sawErrorEvent
      && longCodeResult.snapshot.errorEventCode == some boundedCode
      && longCodeResult.snapshot.errorEventType == some "synthetic_type")
    s!"error code bound: {repr longCodeResult.snapshot}"

  let longType := String.ofList (List.replicate 300 't')
  let boundedType := String.ofList (longType.toList.take 256)
  ensure (boundedType.length == 256)
    s!"bounded error type control length {boundedType.length}"
  let longTypeBody :=
    "{\"type\":\"error\",\"error\":{\"type\":\"" ++ longType ++ "\"}}"
  let longTypeResult ← expectFinite "error type bound" 200 longTypeBody.toUTF8
    (.providerError none (some boundedType))
  checkParsedCommon "error type bound" longTypeResult.snapshot longTypeBody.toUTF8
  ensure (longTypeResult.snapshot.sawErrorEvent
      && longTypeResult.snapshot.errorEventType == some boundedType
      && longTypeResult.snapshot.errorEventCode == none)
    s!"error type bound: {repr longTypeResult.snapshot}"

  let nonObjectErrorBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"error\":\"synthetic-not-an-object\"}"
  let nonObjectErrorResult ← expectSuccess "non-object error member" nonObjectErrorBody
  ensure (!nonObjectErrorResult.snapshot.sawErrorEvent
      && nonObjectErrorResult.snapshot.errorEventType == none
      && nonObjectErrorResult.snapshot.errorEventCode == none)
    s!"non-object error member: {repr nonObjectErrorResult.snapshot}"

  -- 11. Non-200 status-only provider error: no parse or code extraction.
  let status400 ← expectFinite "non-200 error fixture" 400 errorBytes
    (.providerError (some 400) none)
  ensure (status400.snapshot == Llm.Anthropic.malformedSnapshot errorBytes
      && !status400.snapshot.done
      && !status400.snapshot.sawErrorEvent
      && status400.snapshot.errorEventCode == none
      && status400.snapshot.observedBytes == errorBytes.size)
    s!"non-200 error fixture: snapshot {repr status400.snapshot}"
  checkMalformedFields "non-200 error fixture" status400.snapshot errorBytes

  let status500Body := "not json".toUTF8
  let status500 ← expectFinite "non-200 malformed body" 500 status500Body
    (.providerError (some 500) none)
  ensure (status500.snapshot == Llm.Anthropic.malformedSnapshot status500Body)
    s!"non-200 malformed body: snapshot {repr status500.snapshot}"
  checkMalformedFields "non-200 malformed body" status500.snapshot status500Body

  let status201 ← expectFinite "non-200 success body" 201 textBytes
    (.providerError (some 201) none)
  ensure (status201.snapshot == Llm.Anthropic.malformedSnapshot textBytes)
    s!"non-200 success body: snapshot {repr status201.snapshot}"
  checkMalformedFields "non-200 success body" status201.snapshot textBytes

  -- 12. 200 empty, malformed, invalid and non-object bodies.
  let validInlineTextBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  let malformed200Bodies : List (String × String) := [
    ("empty body", ""),
    ("invalid json", "not json"),
    ("truncated object", "{"),
    ("trailing value", validInlineTextBody ++ " {}"),
    ("array root", "[]"),
    ("string root", "\"synthetic\""),
    ("null root", "null"),
    ("duplicate key",
      "{\"type\":\"message\",\"\\u0074ype\":\"message\"," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}")
  ]
  for (label, body) in malformed200Bodies do
    expectMalformed s!"200 malformed body: {label}" body
  let empty200 ← expectFinite "200 empty body observed bytes" 200 "".toUTF8
    .malformedStream
  ensure (empty200.snapshot == Llm.Anthropic.malformedSnapshot "".toUTF8
      && empty200.snapshot.observedBytes == 0)
    s!"200 empty body: snapshot {repr empty200.snapshot}"

  -- 13. parseFiniteSnapshot returns strict JSON errors on parse/root failure and a
  -- snapshot regardless of success-shape validity on valid objects.
  expectRefusal "parseFiniteSnapshot invalid json"
    (Llm.Anthropic.parseFiniteSnapshot "{".toUTF8) .invalidJson none
  expectRefusal "parseFiniteSnapshot duplicate key"
    (Llm.Anthropic.parseFiniteSnapshot
      "{\"type\":\"message\",\"\\u0074ype\":\"message\"}".toUTF8)
    .duplicateJsonKey none
  expectRefusal "parseFiniteSnapshot non-object root"
    (Llm.Anthropic.parseFiniteSnapshot "[]".toUTF8) .invalidBody none

  let errorSnapshot ← parseOk "parseFiniteSnapshot error fixture" errorBytes
  ensure (errorSnapshot == errorResult.snapshot)
    s!"parseFiniteSnapshot error fixture differs: {repr errorSnapshot}"

  let shapeInvalidBody :=
    "{\"model\":\"claude-syn-snapshot\",\"stop_reason\":\"end_turn\"," ++
      "\"usage\":{\"input_tokens\":3,\"output_tokens\":4}}"
  let shapeInvalidSnapshot ←
    parseOk "parseFiniteSnapshot shape-invalid body" shapeInvalidBody.toUTF8
  checkParsedCommon "parseFiniteSnapshot shape-invalid body" shapeInvalidSnapshot
    shapeInvalidBody.toUTF8
  ensure (shapeInvalidSnapshot.done && shapeInvalidSnapshot.jsonEventCount == 1
      && shapeInvalidSnapshot.observedModel == some "claude-syn-snapshot"
      && shapeInvalidSnapshot.finishReason == some "end_turn"
      && shapeInvalidSnapshot.usage.availability == .complete
      && shapeInvalidSnapshot.usage.input == .known 3
      && shapeInvalidSnapshot.usage.output == .known 4
      && shapeInvalidSnapshot.usage.derivedTotal == .known 7
      && shapeInvalidSnapshot.usage.totalReported == .missing
      && shapeInvalidSnapshot.usageEventCount == 1
      && !shapeInvalidSnapshot.sawErrorEvent
      && shapeInvalidSnapshot.errorEventType == none
      && shapeInvalidSnapshot.errorEventCode == none)
    s!"parseFiniteSnapshot shape-invalid snapshot: {repr shapeInvalidSnapshot}"
  expectMalformed "shape-invalid classify" shapeInvalidBody

  -- 14. Unchanged DeepSeek and OpenAI finite classification controls.
  let openAIFiniteBody :=
    "{\"model\":\"gpt-syn-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
      "\"content\":\"synthetic\"},\"finish_reason\":\"stop\"}]," ++
      "\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":1,\"total_tokens\":3}}"
  let openAIFinite := Llm.OpenAI.classifyFinite 200 openAIFiniteBody.toUTF8
  ensure (openAIFinite.outcome == .success
      && openAIFinite.snapshot.observedModel == some "gpt-syn-chat"
      && openAIFinite.snapshot.finishReason == some "stop"
      && openAIFinite.snapshot.usage.input == .known 2
      && openAIFinite.snapshot.usage.output == .known 1
      && openAIFinite.snapshot.usage.totalReported == .known 3)
    s!"openai finite control changed: {repr openAIFinite}"
  let openAIStatus := Llm.OpenAI.classifyFinite 503 openAIFiniteBody.toUTF8
  ensure (openAIStatus.outcome == .providerError (some 503) none
      && !openAIStatus.snapshot.done)
    s!"openai finite status control changed: {repr openAIStatus}"

  let deepSeekFiniteBody :=
    "{\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
      "\"content\":\"synthetic\"},\"finish_reason\":\"length\"}]," ++
      "\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}"
  let deepSeekFinite := Llm.DeepSeek.classifyFinite 200 deepSeekFiniteBody.toUTF8
  ensure (deepSeekFinite.outcome == .success
      && deepSeekFinite.snapshot.observedModel == some "deepseek-chat"
      && deepSeekFinite.snapshot.finishReason == some "length"
      && deepSeekFinite.snapshot.usage.input == .known 5
      && deepSeekFinite.snapshot.usage.output == .known 2
      && deepSeekFinite.snapshot.usage.totalReported == .known 7)
    s!"deepseek finite control changed: {repr deepSeekFinite}"
  let deepSeekStatus := Llm.DeepSeek.classifyFinite 500 deepSeekFiniteBody.toUTF8
  ensure (deepSeekStatus.outcome == .providerError (some 500) none
      && !deepSeekStatus.snapshot.done)
    s!"deepseek finite status control changed: {repr deepSeekStatus}"

  IO.println "C20c: PASS"
