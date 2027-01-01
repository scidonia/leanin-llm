import Llm

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Deployment
open Llm.Lifecycle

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
  let result := Llm.OpenAI.classifyFinite status body.toUTF8
  ensure (result.outcome == expectedOutcome)
    s!"{name}: outcome {repr result.outcome}, expected {repr expectedOutcome}"
  checkSnapshot name result.snapshot none none UsageReport.empty false 0 0
    body.toUTF8.size false none none

def checkOkSnapshot (name : String) (body : String) (result : Llm.OpenAI.FiniteResult)
    (expectedModel : Option String) (expectedFinish : Option String)
    (expectedUsage : UsageReport) (expectedUsageEvents : Nat)
    (expectedSawError : Bool) (expectedErrorType expectedErrorCode : Option String) : IO Unit := do
  checkSnapshot name result.snapshot expectedModel expectedFinish expectedUsage true 1
    expectedUsageEvents body.toUTF8.size expectedSawError expectedErrorType expectedErrorCode

def expectParseOk (name : String) (body : String)
    (expected : Llm.Snapshot.ObserveSnapshot) : IO Unit := do
  match Llm.OpenAI.parseFiniteSnapshot body.toUTF8 with
  | .ok snap =>
      ensure (snap == expected)
        s!"{name}: parseFiniteSnapshot snapshot {repr snap}, expected {repr expected}"
  | .error error =>
      throw <| IO.userError
        s!"{name}: parseFiniteSnapshot expected ok, got {error.code.wireName} param {repr error.param}"

def expectParseError (name : String) (body : String) (code : ErrorCode) : IO Unit := do
  match Llm.OpenAI.parseFiniteSnapshot body.toUTF8 with
  | .ok _ => throw <| IO.userError s!"{name}: parseFiniteSnapshot expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: parseFiniteSnapshot expected {code.wireName}, got {error.code.wireName}"

def main : IO Unit := do
  -- Control: a known zero count is distinct from a missing count.
  ensure (Count.known 0 != Count.missing)
    "count control: known zero and missing must be distinct"

  let modelName := "gpt-syn-chat"

  -- 1. 200 success text with usage: model, latest finish_reason, usage facts and bytes.
  let finishStop := "stop"
  let promptTokens := 11
  let completionTokens := 7
  let totalTokens := 18
  let cachedTokens := 3
  let reasoningTokens := 2
  let textBody :=
    "{\"id\":\"chatcmpl-syn-1\",\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"synthetic reply\"},\"finish_reason\":\"" ++
    finishStop ++
    "\"}],\"usage\":{\"prompt_tokens\":" ++ toString promptTokens ++
    ",\"completion_tokens\":" ++ toString completionTokens ++
    ",\"total_tokens\":" ++ toString totalTokens ++
    ",\"prompt_tokens_details\":{\"cached_tokens\":" ++ toString cachedTokens ++
    "},\"completion_tokens_details\":{\"reasoning_tokens\":" ++ toString reasoningTokens ++ "}}}"
  let expectedTextUsage : UsageReport := {
    availability := .complete
    input := .known promptTokens
    output := .known completionTokens
    totalReported := .known totalTokens
    cacheRead := .known cachedTokens
    cacheWrite := .missing
    reasoning := .known reasoningTokens
    nativeExtras := []
  }
  let textResult := Llm.OpenAI.classifyFinite 200 textBody.toUTF8
  ensure (textResult.outcome == .success)
    s!"success text usage: outcome {repr textResult.outcome}, expected success"
  checkOkSnapshot "success text usage" textBody textResult (some modelName) (some finishStop)
    expectedTextUsage 1 false none none
  expectParseOk "success text usage" textBody textResult.snapshot

  -- 2. Finish reasons stop, tool_calls and length are bound to the parsed choices.
  for reason in ["stop", "tool_calls", "length"] do
    let body :=
      "{\"model\":\"" ++ modelName ++
      "\",\"choices\":[{\"message\":{\"role\":\"assistant\"},\"finish_reason\":\"" ++ reason ++ "\"}]}"
    let result := Llm.OpenAI.classifyFinite 200 body.toUTF8
    ensure (result.outcome == .success)
      s!"finish reason {reason}: outcome {repr result.outcome}, expected success"
    ensure (result.snapshot.finishReason == some reason)
      s!"finish reason {reason}: finishReason {repr result.snapshot.finishReason}, expected some {repr reason}"
    ensure (result.snapshot.observedModel == some modelName)
      s!"finish reason {reason}: observedModel {repr result.snapshot.observedModel}"
    ensure (result.snapshot.usage == UsageReport.empty
        && result.snapshot.usage.availability == .unknown)
      s!"finish reason {reason}: usage {repr result.snapshot.usage}, expected empty"

  -- Latest finish_reason across choices wins.
  let multiBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\"},\"finish_reason\":\"length\"},{\"message\":{\"role\":\"assistant\"},\"finish_reason\":\"stop\"}]}"
  let multiResult := Llm.OpenAI.classifyFinite 200 multiBody.toUTF8
  ensure (multiResult.outcome == .success)
    s!"latest finish reason: outcome {repr multiResult.outcome}, expected success"
  ensure (multiResult.snapshot.finishReason == some "stop")
    s!"latest finish reason: finishReason {repr multiResult.snapshot.finishReason}, expected some stop"

  -- 3. 200 tool-call message without text content succeeds.
  let toolBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"call_syn_1\",\"type\":\"function\",\"function\":{\"name\":\"synthetic_tool\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}"
  ensure (containsSubstr toolBody "\"tool_calls\"")
    "tool-call body control: raw body lacks tool_calls"
  ensure (!containsSubstr toolBody "\"content\"")
    "tool-call body control: raw body unexpectedly contains content"
  let toolResult := Llm.OpenAI.classifyFinite 200 toolBody.toUTF8
  ensure (toolResult.outcome == .success)
    s!"tool-call message: outcome {repr toolResult.outcome}, expected success"
  checkOkSnapshot "tool-call message" toolBody toolResult (some modelName) (some "tool_calls")
    UsageReport.empty 0 false none none

  -- 4. Missing usage: availability unknown and every count missing.
  let noUsageBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"synthetic\"},\"finish_reason\":\"stop\"}]}"
  ensure (!containsSubstr noUsageBody "\"usage\"")
    "missing usage body control: raw body unexpectedly contains usage"
  let noUsageResult := Llm.OpenAI.classifyFinite 200 noUsageBody.toUTF8
  ensure (noUsageResult.outcome == .success)
    s!"missing usage: outcome {repr noUsageResult.outcome}, expected success"
  checkOkSnapshot "missing usage" noUsageBody noUsageResult (some modelName) (some "stop")
    UsageReport.empty 0 false none none
  ensure (noUsageResult.snapshot.usage.availability == .unknown
      && noUsageResult.snapshot.usage.input == .missing
      && noUsageResult.snapshot.usage.output == .missing
      && noUsageResult.snapshot.usage.totalReported == .missing
      && noUsageResult.snapshot.usage.cacheRead == .missing
      && noUsageResult.snapshot.usage.reasoning == .missing)
    s!"missing usage: counts not missing: {repr noUsageResult.snapshot.usage}"

  -- 5. Explicit zero usage: known zero counts distinct from missing.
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
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"synthetic\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens_details\":{\"reasoning_tokens\":0}}}"
  let zeroResult := Llm.OpenAI.classifyFinite 200 zeroBody.toUTF8
  ensure (zeroResult.outcome == .success)
    s!"zero usage: outcome {repr zeroResult.outcome}, expected success"
  checkOkSnapshot "zero usage" zeroBody zeroResult (some modelName) (some "stop")
    zeroUsage 1 false none none
  ensure (zeroResult.snapshot.usage.input == .known 0
      && zeroResult.snapshot.usage.input != .missing
      && zeroResult.snapshot.usage.output == .known 0
      && zeroResult.snapshot.usage.output != .missing
      && zeroResult.snapshot.usage.totalReported == .known 0
      && zeroResult.snapshot.usage.cacheRead == .known 0
      && zeroResult.snapshot.usage.reasoning == .known 0)
    s!"zero usage: known zero counts differ: {repr zeroResult.snapshot.usage}"

  -- 6-9. 200 malformed shapes: malformed JSON, array root, empty body and bad choices.
  let malformedBody := "{\"model\":\"" ++ modelName ++ "\",\"choices\":["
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

  let noMessageBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"finish_reason\":\"stop\"}]}"
  ensure (!containsSubstr noMessageBody "\"message\"")
    "no message body control: raw body unexpectedly contains message"
  expectMalformed "choices without message" 200 noMessageBody .malformedStream

  let stringMessageBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"message\":\"synthetic\",\"finish_reason\":\"stop\"}]}"
  ensure (containsSubstr stringMessageBody "\"message\":\"synthetic\"")
    "string message body control: raw body lacks string message"
  expectMalformed "choices with non-object message" 200 stringMessageBody .malformedStream

  let emptyChoicesBody :=
    "{\"model\":\"" ++ modelName ++ "\",\"choices\":[]}"
  ensure (containsSubstr emptyChoicesBody "\"choices\":[]")
    "empty choices body control: raw body lacks empty choices"
  expectMalformed "empty choices" 200 emptyChoicesBody .malformedStream

  -- 10. 200 top-level error object with bounded code/type and no provider message leak.
  let marker := "synthetic-provider-message-marker-9f3"
  let errorCodeValue := "synthetic_invalid_request"
  let errorTypeValue := "synthetic_invalid_request_error"
  let errorBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2,\"total_tokens\":6},\"error\":{\"message\":\"" ++
    marker ++ "\",\"type\":\"" ++ errorTypeValue ++ "\",\"code\":\"" ++ errorCodeValue ++ "\"}}"
  ensure (containsSubstr errorBody marker)
    "error marker control: raw body lacks synthetic provider message marker"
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
  let errorResult := Llm.OpenAI.classifyFinite 200 errorBody.toUTF8
  ensure (errorResult.outcome == .providerError none (some errorCodeValue))
    s!"top-level error: outcome {repr errorResult.outcome}, expected providerError none (some {repr errorCodeValue})"
  checkOkSnapshot "top-level error" errorBody errorResult (some modelName) (some "stop")
    errorUsage 1 true (some errorTypeValue) (some errorCodeValue)
  let errorRendered := reprStr errorResult.snapshot
  ensure (containsSubstr ("probe " ++ marker ++ " end") marker)
    "error marker detector control: detector did not match synthetic marker"
  ensure (!containsSubstr errorRendered marker)
    "top-level error: snapshot rendering leaks the synthetic provider message marker"
  expectParseOk "top-level error" errorBody errorResult.snapshot

  -- Error type only (no code): code-or-type prefers the bounded type.
  let typeOnlyBody :=
    "{\"model\":\"" ++ modelName ++
    "\",\"error\":{\"message\":\"" ++ marker ++ "\",\"type\":\"" ++ errorTypeValue ++ "\"}}"
  let typeOnlyResult := Llm.OpenAI.classifyFinite 200 typeOnlyBody.toUTF8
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
  let longCodeResult := Llm.OpenAI.classifyFinite 200 longCodeBody.toUTF8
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
  let longTypeResult := Llm.OpenAI.classifyFinite 200 longTypeBody.toUTF8
  ensure (longTypeResult.outcome == .providerError none (some boundedType))
    s!"long type: outcome {repr longTypeResult.outcome}, expected bounded 256-character type"
  ensure (longTypeResult.snapshot.errorEventType == some boundedType
      && longTypeResult.snapshot.errorEventCode == none)
    s!"long type: snapshot error fields {repr (longTypeResult.snapshot.errorEventType, longTypeResult.snapshot.errorEventCode)}"

  -- 11. Non-200 statuses are providerError with status only and no code extraction.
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

  IO.println "C16d: PASS"
