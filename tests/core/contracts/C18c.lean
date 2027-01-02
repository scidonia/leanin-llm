import Llm

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def checkSnapshot (name : String) (snap : Llm.Snapshot.ObserveSnapshot)
    (expectedModel : Option String) (expectedFinish : Option String)
    (expectedUsage : UsageReport) (expectedDone : Bool)
    (expectedJsonEvents expectedUsageEvents : Nat) (expectedBytes : Nat)
    (expectedSawError : Bool) (expectedErrorType expectedErrorCode : Option String) : IO Unit := do
  ensure (snap.observedModel == expectedModel)
    s!"{name}: observedModel {repr snap.observedModel}, expected {repr expectedModel}"
  ensure (snap.finishReason == expectedFinish)
    s!"{name}: finishReason {repr snap.finishReason}, expected {repr expectedFinish}"
  ensure (snap.usage == expectedUsage)
    s!"{name}: usage {repr snap.usage}, expected {repr expectedUsage}"
  ensure (snap.done == expectedDone)
    s!"{name}: done {snap.done}, expected {expectedDone}"
  ensure (snap.jsonEventCount == expectedJsonEvents)
    s!"{name}: jsonEventCount {snap.jsonEventCount}, expected {expectedJsonEvents}"
  ensure (snap.usageEventCount == expectedUsageEvents)
    s!"{name}: usageEventCount {snap.usageEventCount}, expected {expectedUsageEvents}"
  ensure (snap.observedBytes == expectedBytes)
    s!"{name}: observedBytes {snap.observedBytes}, expected {expectedBytes}"
  ensure (snap.sawErrorEvent == expectedSawError)
    s!"{name}: sawErrorEvent {snap.sawErrorEvent}, expected {expectedSawError}"
  ensure (snap.errorEventType == expectedErrorType)
    s!"{name}: errorEventType {repr snap.errorEventType}, expected {repr expectedErrorType}"
  ensure (snap.errorEventCode == expectedErrorCode)
    s!"{name}: errorEventCode {repr snap.errorEventCode}, expected {repr expectedErrorCode}"
  ensure (snap.eventCount == 0 && snap.invalidEventCount == 0 && !snap.trailingUsage
      && snap.breach == none && !snap.pendingEventAtEnd && !snap.observationTruncated)
    s!"{name}: stream-only snapshot fields nonzero: {repr snap}"

def expectMalformed (name : String) (status : Nat) (body : String)
    (expectedOutcome : Llm.Lifecycle.AttemptOutcome) : IO Unit := do
  let result := Llm.OpenAI.Responses.classifyFinite status body.toUTF8
  ensure (result.outcome == expectedOutcome)
    s!"{name}: outcome {repr result.outcome}, expected {repr expectedOutcome}"
  checkSnapshot name result.snapshot none none UsageReport.empty false 0 0
    body.toUTF8.size false none none

def checkOkSnapshot (name : String) (body : String)
    (result : Llm.OpenAI.FiniteResult)
    (expectedModel : Option String) (expectedFinish : Option String)
    (expectedUsage : UsageReport) (expectedUsageEvents : Nat)
    (expectedSawError : Bool) (expectedErrorType expectedErrorCode : Option String) : IO Unit := do
  checkSnapshot name result.snapshot expectedModel expectedFinish expectedUsage true 1
    expectedUsageEvents body.toUTF8.size expectedSawError expectedErrorType expectedErrorCode

def expectParseOk (name : String) (body : String)
    (expected : Llm.Snapshot.ObserveSnapshot) : IO Unit := do
  match Llm.OpenAI.Responses.parseFiniteSnapshot body.toUTF8 with
  | .ok snap =>
      ensure (snap == expected)
        s!"{name}: parseFiniteSnapshot snapshot {repr snap}, expected {repr expected}"
  | .error error =>
      throw <| IO.userError
        s!"{name}: parseFiniteSnapshot expected ok, got {error.code.wireName} param {repr error.param}"

def expectParseError (name : String) (body : String) (code : ErrorCode) : IO Unit := do
  match Llm.OpenAI.Responses.parseFiniteSnapshot body.toUTF8 with
  | .ok _ => throw <| IO.userError s!"{name}: parseFiniteSnapshot expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: parseFiniteSnapshot expected {code.wireName}, got {error.code.wireName}"

def main : IO Unit := do
  -- Control: a known zero count is distinct from a missing count.
  ensure (Count.known 0 != Count.missing)
    "count control: known zero and missing must be distinct"

  let modelName := "gpt-syn-responses"

  -- 1. 200 success text body: model, status, usage mapping and snapshot fields.
  let inputTokens := 12
  let outputTokens := 8
  let totalTokens := 20
  let cachedTokens := 4
  let reasoningTokens := 3
  let textBody :=
    "{\"id\":\"resp_syn_1\",\"model\":\"" ++ modelName ++
    "\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"synthetic responses reply\"}]}],\"usage\":{\"input_tokens\":" ++
    toString inputTokens ++ ",\"output_tokens\":" ++ toString outputTokens ++
    ",\"total_tokens\":" ++ toString totalTokens ++
    ",\"input_tokens_details\":{\"cached_tokens\":" ++ toString cachedTokens ++
    "},\"output_tokens_details\":{\"reasoning_tokens\":" ++ toString reasoningTokens ++ "}}}"
  ensure (containsSubstr textBody "\"type\":\"output_text\"")
    "success text body control: raw body lacks output_text item"
  let expectedTextUsage : UsageReport := {
    availability := .complete
    input := .known inputTokens
    output := .known outputTokens
    totalReported := .known totalTokens
    cacheRead := .known cachedTokens
    cacheWrite := .missing
    reasoning := .known reasoningTokens
    nativeExtras := []
  }
  let textResult := Llm.OpenAI.Responses.classifyFinite 200 textBody.toUTF8
  ensure (textResult.outcome == .success)
    s!"success text usage: outcome {repr textResult.outcome}, expected success"
  checkOkSnapshot "success text usage" textBody textResult (some modelName)
    (some "completed") expectedTextUsage 1 false none none
  expectParseOk "success text usage" textBody textResult.snapshot

  -- Chat classifier control: the Chat classifier still requires choices and marks this body
  -- malformed.
  let chatResult := Llm.OpenAI.classifyFinite 200 textBody.toUTF8
  ensure (chatResult.outcome == .malformedStream)
    s!"chat control: outcome {repr chatResult.outcome}, expected malformedStream"

  -- 2. 200 tool-only output: function_call with call_id, name and arguments and no text message.
  let toolBody :=
    "{\"id\":\"resp_syn_2\",\"model\":\"" ++ modelName ++
    "\",\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_syn_1\",\"name\":\"synthetic_tool\",\"arguments\":\"{}\"}]}"
  ensure (containsSubstr toolBody "\"call_id\":\"call_syn_1\"")
    "tool body control: raw body lacks call id"
  ensure (containsSubstr toolBody "\"name\":\"synthetic_tool\"")
    "tool body control: raw body lacks string tool name"
  ensure (containsSubstr toolBody "\"arguments\":\"{}\"")
    "tool body control: raw body lacks arguments"
  ensure (!containsSubstr toolBody "\"message\"")
    "tool body control: raw body unexpectedly contains message"
  ensure (!containsSubstr toolBody "\"content\"")
    "tool body control: raw body unexpectedly contains content"
  let toolResult := Llm.OpenAI.Responses.classifyFinite 200 toolBody.toUTF8
  ensure (toolResult.outcome == .success)
    s!"tool-only output: outcome {repr toolResult.outcome}, expected success"
  checkOkSnapshot "tool-only output" toolBody toolResult (some modelName)
    (some "completed") UsageReport.empty 0 false none none

  -- 3. custom_tool_call and tool_call items with a string name are also accepted.
  for kind in ["custom_tool_call", "tool_call"] do
    let body :=
      "{\"model\":\"" ++ modelName ++
      "\",\"output\":[{\"type\":\"" ++ kind ++
      "\",\"name\":\"synthetic_tool\"}]}"
    ensure (containsSubstr body ("\"type\":\"" ++ kind ++ "\""))
      s!"{kind} body control: raw body lacks item type"
    let result := Llm.OpenAI.Responses.classifyFinite 200 body.toUTF8
    ensure (result.outcome == .success)
      s!"{kind} item: outcome {repr result.outcome}, expected success"
    checkOkSnapshot s!"{kind} item" body result (some modelName) none
      UsageReport.empty 0 false none none

  -- 4. Status and finish_reason retention on valid output shapes.
  let validOutput :=
    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"synthetic\"}]}]"
  for status in ["incomplete", "failed"] do
    let body :=
      "{\"model\":\"" ++ modelName ++ "\",\"status\":\"" ++ status ++ "\"," ++
      validOutput ++ "}"
    ensure (containsSubstr body ("\"status\":\"" ++ status ++ "\""))
      s!"status {status} control: raw body lacks status"
    let result := Llm.OpenAI.Responses.classifyFinite 200 body.toUTF8
    ensure (result.outcome == .success)
      s!"status {status}: outcome {repr result.outcome}, expected success"
    ensure (result.snapshot.finishReason == some status)
      s!"status {status}: finishReason {repr result.snapshot.finishReason}, expected some {repr status}"
    checkOkSnapshot s!"status {status}" body result (some modelName) (some status)
      UsageReport.empty 0 false none none

  let finishReasonBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"finish_reason\":\"stop\"," ++
    validOutput ++ "}"
  ensure (containsSubstr finishReasonBody "\"finish_reason\":\"stop\"")
    "finish reason control: raw body lacks finish_reason spelling"
  ensure (!containsSubstr finishReasonBody "\"status\"")
    "finish reason control: raw body unexpectedly contains status"
  let finishReasonResult := Llm.OpenAI.Responses.classifyFinite 200 finishReasonBody.toUTF8
  ensure (finishReasonResult.outcome == .success)
    s!"finish_reason retention: outcome {repr finishReasonResult.outcome}, expected success"
  ensure (finishReasonResult.snapshot.finishReason == some "stop")
    s!"finish_reason retention: finishReason {repr finishReasonResult.snapshot.finishReason}, expected some stop"

  for statusToken in ["\"status\":123", "\"status\":null", "\"status\":true"] do
    let body :=
      "{\"model\":\"" ++ modelName ++ "\"," ++ statusToken ++ "," ++
      validOutput ++ "}"
    ensure (containsSubstr body statusToken)
      s!"non-string status {statusToken} control: raw body lacks token"
    let result := Llm.OpenAI.Responses.classifyFinite 200 body.toUTF8
    ensure (result.outcome == .success)
      s!"non-string status {statusToken}: outcome {repr result.outcome}, expected success"
    ensure (result.snapshot.finishReason == none)
      s!"non-string status {statusToken}: finishReason {repr result.snapshot.finishReason}, expected none"

  -- 5. Missing usage: availability unknown and every count missing.
  let noUsageBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"status\":\"completed\"," ++
    validOutput ++ "}"
  ensure (!containsSubstr noUsageBody "\"usage\"")
    "missing usage body control: raw body unexpectedly contains usage"
  let noUsageResult := Llm.OpenAI.Responses.classifyFinite 200 noUsageBody.toUTF8
  ensure (noUsageResult.outcome == .success)
    s!"missing usage: outcome {repr noUsageResult.outcome}, expected success"
  checkOkSnapshot "missing usage" noUsageBody noUsageResult (some modelName)
    (some "completed") UsageReport.empty 0 false none none
  ensure (noUsageResult.snapshot.usage.availability == .unknown
      && noUsageResult.snapshot.usage.input == .missing
      && noUsageResult.snapshot.usage.output == .missing
      && noUsageResult.snapshot.usage.totalReported == .missing
      && noUsageResult.snapshot.usage.cacheRead == .missing
      && noUsageResult.snapshot.usage.reasoning == .missing)
    s!"missing usage: counts not missing: {repr noUsageResult.snapshot.usage}"

  -- 6. Explicit zero usage: known zero counts distinct from missing.
  let zeroUsage : UsageReport := {
    availability := .complete
    input := .known 0
    output := .known 0
    totalReported := .known 0
    cacheRead := .known 0
    cacheWrite := .missing
    reasoning := .known 0
    nativeExtras := []
  }
  let zeroBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"status\":\"completed\"," ++ validOutput ++
    ",\"usage\":{\"input_tokens\":0,\"output_tokens\":0,\"total_tokens\":0,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0}}}"
  ensure (containsSubstr zeroBody "\"input_tokens\":0")
    "zero usage body control: raw body lacks zero input token"
  let zeroResult := Llm.OpenAI.Responses.classifyFinite 200 zeroBody.toUTF8
  ensure (zeroResult.outcome == .success)
    s!"zero usage: outcome {repr zeroResult.outcome}, expected success"
  checkOkSnapshot "zero usage" zeroBody zeroResult (some modelName)
    (some "completed") zeroUsage 1 false none none
  ensure (zeroResult.snapshot.usage.input == .known 0
      && zeroResult.snapshot.usage.input != .missing
      && zeroResult.snapshot.usage.output == .known 0
      && zeroResult.snapshot.usage.output != .missing
      && zeroResult.snapshot.usage.totalReported == .known 0
      && zeroResult.snapshot.usage.cacheRead == .known 0
      && zeroResult.snapshot.usage.reasoning == .known 0)
    s!"zero usage: known zero counts differ: {repr zeroResult.snapshot.usage}"

  -- 7. Malformed and non-natural usage count lexemes stay missing while usage availability is
  -- complete.
  let malformedUsage : UsageReport := {
    availability := .complete
    input := .missing
    output := .missing
    totalReported := .missing
    cacheRead := .missing
    cacheWrite := .missing
    reasoning := .missing
    nativeExtras := []
  }
  let malformedCountBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"status\":\"completed\"," ++ validOutput ++
    ",\"usage\":{\"input_tokens\":-1,\"output_tokens\":1.5,\"total_tokens\":1e2,\"input_tokens_details\":{\"cached_tokens\":\"7\"},\"output_tokens_details\":{\"reasoning_tokens\":true}}}"
  ensure (containsSubstr malformedCountBody "\"input_tokens\":-1")
    "malformed usage body control: raw body lacks negative input_tokens lexeme"
  ensure (containsSubstr malformedCountBody "\"output_tokens\":1.5")
    "malformed usage body control: raw body lacks fractional output_tokens lexeme"
  ensure (containsSubstr malformedCountBody "\"total_tokens\":1e2")
    "malformed usage body control: raw body lacks exponent total_tokens lexeme"
  ensure (containsSubstr malformedCountBody "\"cached_tokens\":\"7\"")
    "malformed usage body control: raw body lacks string cached_tokens lexeme"
  ensure (containsSubstr malformedCountBody "\"reasoning_tokens\":true")
    "malformed usage body control: raw body lacks boolean reasoning_tokens lexeme"
  let malformedCountResult := Llm.OpenAI.Responses.classifyFinite 200 malformedCountBody.toUTF8
  ensure (malformedCountResult.outcome == .success)
    s!"malformed usage counts: outcome {repr malformedCountResult.outcome}, expected success"
  checkOkSnapshot "malformed usage counts" malformedCountBody malformedCountResult
    (some modelName) (some "completed") malformedUsage 1 false none none
  ensure (malformedCountResult.snapshot.usage.input == .missing
      && malformedCountResult.snapshot.usage.input != .known 0
      && malformedCountResult.snapshot.usage.output == .missing
      && malformedCountResult.snapshot.usage.output != .known 0
      && malformedCountResult.snapshot.usage.totalReported == .missing
      && malformedCountResult.snapshot.usage.totalReported != .known 0
      && malformedCountResult.snapshot.usage.cacheRead == .missing
      && malformedCountResult.snapshot.usage.cacheRead != .known 0
      && malformedCountResult.snapshot.usage.reasoning == .missing
      && malformedCountResult.snapshot.usage.reasoning != .known 0)
    s!"malformed usage counts: counts not missing: {repr malformedCountResult.snapshot.usage}"
  expectParseOk "malformed usage counts" malformedCountBody malformedCountResult.snapshot

  let mixedUsage : UsageReport := {
    availability := .complete
    input := .known 12
    output := .missing
    totalReported := .missing
    cacheRead := .missing
    cacheWrite := .missing
    reasoning := .missing
    nativeExtras := []
  }
  let mixedUsageBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"status\":\"completed\"," ++ validOutput ++
    ",\"usage\":{\"input_tokens\":12,\"output_tokens\":-1,\"total_tokens\":\"7\",\"input_tokens_details\":{\"cached_tokens\":1.5},\"output_tokens_details\":{\"reasoning_tokens\":1e2}}}"
  ensure (containsSubstr mixedUsageBody "\"input_tokens\":12")
    "mixed usage body control: raw body lacks valid input_tokens lexeme"
  ensure (containsSubstr mixedUsageBody "\"output_tokens\":-1")
    "mixed usage body control: raw body lacks negative output_tokens lexeme"
  ensure (containsSubstr mixedUsageBody "\"total_tokens\":\"7\"")
    "mixed usage body control: raw body lacks string total_tokens lexeme"
  ensure (containsSubstr mixedUsageBody "\"cached_tokens\":1.5")
    "mixed usage body control: raw body lacks fractional cached_tokens lexeme"
  ensure (containsSubstr mixedUsageBody "\"reasoning_tokens\":1e2")
    "mixed usage body control: raw body lacks exponent reasoning_tokens lexeme"
  let mixedUsageResult := Llm.OpenAI.Responses.classifyFinite 200 mixedUsageBody.toUTF8
  ensure (mixedUsageResult.outcome == .success)
    s!"mixed usage counts: outcome {repr mixedUsageResult.outcome}, expected success"
  checkOkSnapshot "mixed usage counts" mixedUsageBody mixedUsageResult
    (some modelName) (some "completed") mixedUsage 1 false none none
  ensure (mixedUsageResult.snapshot.usage.input == .known 12
      && mixedUsageResult.snapshot.usage.output == .missing
      && mixedUsageResult.snapshot.usage.output != .known 0
      && mixedUsageResult.snapshot.usage.totalReported == .missing
      && mixedUsageResult.snapshot.usage.totalReported != .known 0
      && mixedUsageResult.snapshot.usage.cacheRead == .missing
      && mixedUsageResult.snapshot.usage.cacheRead != .known 0
      && mixedUsageResult.snapshot.usage.reasoning == .missing
      && mixedUsageResult.snapshot.usage.reasoning != .known 0)
    s!"mixed usage counts: usage fields differ: {repr mixedUsageResult.snapshot.usage}"
  expectParseOk "mixed usage counts" mixedUsageBody mixedUsageResult.snapshot

  -- 8. 200 malformed shapes: malformed JSON, array root, empty body and invalid output shapes.
  let malformedBody := "{\"model\":\"" ++ modelName ++ "\",\"output\":["
  ensure (containsSubstr malformedBody "\"output\":[")
    "malformed JSON body control: raw body lacks truncated output"
  expectMalformed "malformed JSON" 200 malformedBody .malformedStream
  expectParseError "malformed JSON" malformedBody .invalidJson

  let arrayBody := "[{\"model\":\"" ++ modelName ++ "\"}]"
  ensure (arrayBody.startsWith "[")
    "array root control: raw body lacks array root"
  expectMalformed "non-object root" 200 arrayBody .malformedStream
  expectParseError "non-object root" arrayBody .invalidBody

  let emptyBody := ""
  ensure (emptyBody.toUTF8.size == 0)
    "empty body control: raw body is not empty"
  expectMalformed "empty body" 200 emptyBody .malformedStream
  expectParseError "empty body" emptyBody .invalidJson

  let missingOutputBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"status\":\"completed\"}"
  ensure (!containsSubstr missingOutputBody "\"output\"")
    "missing output body control: raw body unexpectedly contains output"
  expectMalformed "missing output" 200 missingOutputBody .malformedStream

  let nonArrayOutputBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"output\":{}}"
  ensure (containsSubstr nonArrayOutputBody "\"output\":{}")
    "non-array output body control: raw body lacks object output"
  expectMalformed "non-array output" 200 nonArrayOutputBody .malformedStream

  let emptyOutputBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"output\":[]}"
  ensure (containsSubstr emptyOutputBody "\"output\":[]")
    "empty output body control: raw body lacks empty output"
  expectMalformed "empty output" 200 emptyOutputBody .malformedStream

  let nonObjectItemBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"output\":[\"synthetic\"]}"
  ensure (containsSubstr nonObjectItemBody "\"output\":[\"synthetic\"]")
    "non-object output item control: raw body lacks string item"
  expectMalformed "non-object output item" 200 nonObjectItemBody .malformedStream

  let reasoningOnlyBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"output\":[{\"type\":\"reasoning\"}]}"
  ensure (containsSubstr reasoningOnlyBody "\"type\":\"reasoning\"")
    "reasoning-only output control: raw body lacks reasoning item"
  expectMalformed "unrecognized reasoning item" 200 reasoningOnlyBody .malformedStream

  let stringContentBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"output\":[{\"type\":\"message\",\"content\":\"synthetic\"}]}"
  ensure (containsSubstr stringContentBody "\"content\":\"synthetic\"")
    "message non-array content control: raw body lacks string content"
  expectMalformed "message with non-array content" 200 stringContentBody .malformedStream

  let missingNameCallBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_syn_1\"}]}"
  ensure (!containsSubstr missingNameCallBody "\"name\"")
    "function_call missing name control: raw body unexpectedly contains name"
  expectMalformed "function_call without name" 200 missingNameCallBody .malformedStream

  let numericNameCallBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"output\":[{\"type\":\"function_call\",\"name\":123}]}"
  ensure (containsSubstr numericNameCallBody "\"name\":123")
    "function_call numeric name control: raw body lacks numeric name"
  expectMalformed "function_call with non-string name" 200 numericNameCallBody .malformedStream

  -- 8. 200 top-level error object takes precedence over a valid success shape and usage.
  let marker := "synthetic-provider-message-marker-c18"
  let errorCodeValue := "synthetic_invalid_request"
  let errorTypeValue := "synthetic_invalid_request_error"
  let errorBody :=
    "{\"id\":\"resp_syn_err\",\"model\":\"" ++ modelName ++
    "\",\"status\":\"completed\"," ++ validOutput ++
    ",\"usage\":{\"input_tokens\":4,\"output_tokens\":2,\"total_tokens\":6},\"error\":{\"message\":\"" ++
    marker ++ "\",\"type\":\"" ++ errorTypeValue ++ "\",\"code\":\"" ++
    errorCodeValue ++ "\"}}"
  ensure (containsSubstr errorBody marker)
    "error marker control: raw body lacks synthetic provider message marker"
  ensure (containsSubstr errorBody errorCodeValue)
    "error code control: raw body lacks code spelling"
  let errorUsage : UsageReport := {
    availability := .complete
    input := .known 4
    output := .known 2
    totalReported := .known 6
    cacheRead := .missing
    cacheWrite := .missing
    reasoning := .missing
    nativeExtras := []
  }
  let errorResult := Llm.OpenAI.Responses.classifyFinite 200 errorBody.toUTF8
  ensure (errorResult.outcome == .providerError none (some errorCodeValue))
    s!"top-level error: outcome {repr errorResult.outcome}, expected providerError none (some {repr errorCodeValue})"
  checkOkSnapshot "top-level error" errorBody errorResult (some modelName)
    (some "completed") errorUsage 1 true (some errorTypeValue) (some errorCodeValue)
  ensure (containsSubstr ("probe " ++ marker ++ " end") marker)
    "error marker detector control: detector did not match synthetic marker"
  ensure (!containsSubstr (reprStr errorResult.snapshot) marker)
    "top-level error: snapshot rendering leaks the synthetic provider message marker"
  expectParseOk "top-level error" errorBody errorResult.snapshot

  -- Error type only (no code): code-or-type prefers the bounded type.
  let typeOnlyBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"error\":{\"message\":\"" ++ marker ++ "\",\"type\":\"" ++ errorTypeValue ++ "\"}}"
  ensure (containsSubstr typeOnlyBody errorTypeValue)
    "type-only error control: raw body lacks type spelling"
  ensure (!containsSubstr typeOnlyBody "\"code\"")
    "type-only error control: raw body unexpectedly contains code"
  let typeOnlyResult := Llm.OpenAI.Responses.classifyFinite 200 typeOnlyBody.toUTF8
  ensure (typeOnlyResult.outcome == .providerError none (some errorTypeValue))
    s!"type-only error: outcome {repr typeOnlyResult.outcome}, expected providerError none (some {repr errorTypeValue})"
  checkOkSnapshot "type-only error" typeOnlyBody typeOnlyResult (some modelName) none
    UsageReport.empty 0 true (some errorTypeValue) none
  ensure (!containsSubstr (reprStr typeOnlyResult.snapshot) marker)
    "type-only error: snapshot rendering leaks the synthetic provider message marker"

  -- Over-256 error code and type fields are truncated to 256 characters.
  let longCode := String.ofList (List.replicate 300 'c')
  let boundedCode := String.ofList (List.replicate 256 'c')
  ensure (longCode.length == 300 && boundedCode.length == 256)
    s!"long code control: lengths {longCode.length} and {boundedCode.length}"
  let longCodeBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"error\":{\"message\":\"" ++ marker ++
    "\",\"type\":\"" ++ errorTypeValue ++ "\",\"code\":\"" ++ longCode ++ "\"}}"
  ensure (containsSubstr longCodeBody longCode)
    "long code control: raw body lacks the long code spelling"
  let longCodeResult := Llm.OpenAI.Responses.classifyFinite 200 longCodeBody.toUTF8
  ensure (longCodeResult.outcome == .providerError none (some boundedCode))
    s!"long code: outcome {repr longCodeResult.outcome}, expected bounded 256-character code"
  ensure (longCodeResult.snapshot.errorEventCode == some boundedCode
      && longCodeResult.snapshot.errorEventType == some errorTypeValue)
    s!"long code: snapshot error fields {repr (longCodeResult.snapshot.errorEventType, longCodeResult.snapshot.errorEventCode)}"
  ensure (!containsSubstr (reprStr longCodeResult.snapshot) longCode)
    "long code: snapshot rendering retains the over-limit code spelling"

  let longType := String.ofList (List.replicate 300 't')
  let boundedType := String.ofList (List.replicate 256 't')
  ensure (longType.length == 300 && boundedType.length == 256)
    s!"long type control: lengths {longType.length} and {boundedType.length}"
  let longTypeBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"error\":{\"message\":\"" ++ marker ++
    "\",\"type\":\"" ++ longType ++ "\"}}"
  ensure (containsSubstr longTypeBody longType)
    "long type control: raw body lacks the long type spelling"
  let longTypeResult := Llm.OpenAI.Responses.classifyFinite 200 longTypeBody.toUTF8
  ensure (longTypeResult.outcome == .providerError none (some boundedType))
    s!"long type: outcome {repr longTypeResult.outcome}, expected bounded 256-character type"
  ensure (longTypeResult.snapshot.errorEventType == some boundedType
      && longTypeResult.snapshot.errorEventCode == none)
    s!"long type: snapshot error fields {repr (longTypeResult.snapshot.errorEventType, longTypeResult.snapshot.errorEventCode)}"
  ensure (!containsSubstr (reprStr longTypeResult.snapshot) longType)
    "long type: snapshot rendering retains the over-limit type spelling"

  -- 9. Non-200 statuses are providerError with status only, malformed snapshot and no code
  -- extraction.
  for status in [400, 503] do
    let non200WithBody :=
      "{\"error\":{\"message\":\"synthetic non-200 marker\",\"type\":\"synthetic_error_type\",\"code\":\"synthetic_error_code\"}}"
    ensure (containsSubstr non200WithBody "synthetic_error_code")
      "non-200 error body control: raw body lacks code spelling"
    expectMalformed s!"non-200 {status} with error body" status non200WithBody
      (.providerError (some status) none)
    let non200NoBody := "synthetic non-json status body"
    ensure (!containsSubstr non200NoBody "synthetic_error_code")
      "non-200 bare body control: raw body unexpectedly contains error code"
    expectMalformed s!"non-200 {status} without error body" status non200NoBody
      (.providerError (some status) none)
    expectMalformed s!"non-200 {status} empty body" status ""
      (.providerError (some status) none)

  IO.println "C18c: PASS"
