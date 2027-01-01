import Llm

open Llm.Limits
open Llm.Lifecycle
open Llm.Usage
open Llm.Json
open Llm.DeepSeek

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def synthetic (text : String) : ByteArray :=
  text.toUTF8

def utf8Of (name : String) (bytes : ByteArray) : IO String := do
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{name}: synthetic input is not valid UTF-8"

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def expectSnapshotOk (name : String) (bytes : ByteArray) :
    IO Llm.DeepSeek.ObserveSnapshot := do
  match parseFiniteSnapshot bytes with
  | .ok snapshot => pure snapshot
  | .error _ => throw <| IO.userError s!"{name}: parseFiniteSnapshot returned error"

def expectSnapshotError (name : String) (bytes : ByteArray) : IO Unit := do
  match parseFiniteSnapshot bytes with
  | .error _ => pure ()
  | .ok _ => throw <| IO.userError s!"{name}: parseFiniteSnapshot unexpectedly succeeded"

def expectMalformed (name : String) (body : ByteArray) : IO Unit := do
  let result := classifyFinite 200 body
  ensure (result.outcome == .malformedStream)
    s!"{name}: outcome {repr result.outcome}, expected .malformedStream"
  let expected := malformedSnapshot body
  ensure (result.snapshot == expected)
    s!"{name}: snapshot differs from malformedSnapshot"
  ensure (result.snapshot.observedBytes == body.size)
    s!"{name}: observedBytes {result.snapshot.observedBytes}, expected {body.size}"
  ensure (result.snapshot.done == false)
    s!"{name}: done is true"
  ensure (result.snapshot.eventCount == 0)
    s!"{name}: eventCount {result.snapshot.eventCount}, expected 0"
  ensure (result.snapshot.jsonEventCount == 0)
    s!"{name}: jsonEventCount {result.snapshot.jsonEventCount}, expected 0"
  ensure (result.snapshot.usage == UsageReport.empty)
    s!"{name}: usage {repr result.snapshot.usage}, expected empty"
  ensure (result.snapshot.usage.availability == .unknown)
    s!"{name}: availability {repr result.snapshot.usage.availability}, expected .unknown"
  ensure (result.snapshot.breach == none)
    s!"{name}: breach {repr result.snapshot.breach}, expected none"
  ensure (result.snapshot.sawErrorEvent == false)
    s!"{name}: sawErrorEvent is true"

def expectUsage (name : String) (usage : UsageReport)
    (input output totalReported cacheRead cacheWrite reasoning : Count)
    (nativeExtras : List (String × Nat)) : IO Unit := do
  ensure (usage.input == input)
    s!"{name}: input {repr usage.input}, expected {repr input}"
  ensure (usage.output == output)
    s!"{name}: output {repr usage.output}, expected {repr output}"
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

def observeWhole (bytes : ByteArray) : ObserveSnapshot :=
  observeEnd (observeChunk StreamLimits.default observeStart bytes)

def main : IO Unit := do
  -- Count vs availability distinction is checked in the same run as the bindings below.
  ensure (Count.known 0 != Count.missing)
    "control: known zero and missing must be distinct count values"

  -- 1. 200 valid completion with no usage: success, unknown usage, retained model/finish.
  let noUsageText :=
    "{\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"hello\"},\"finish_reason\":\"stop\"}]}"
  let noUsageBytes := synthetic noUsageText
  let noUsageBefore := noUsageBytes.toList
  let noUsageResult := classifyFinite 200 noUsageBytes
  ensure (noUsageResult.outcome == .success)
    s!"no-usage: outcome {repr noUsageResult.outcome}, expected .success"
  ensure (noUsageResult.snapshot.usage.availability == .unknown)
    s!"no-usage: availability {repr noUsageResult.snapshot.usage.availability}, expected .unknown"
  ensure (noUsageResult.snapshot.usage == UsageReport.empty)
    s!"no-usage: usage {repr noUsageResult.snapshot.usage}, expected empty"
  expectUsage "no-usage" noUsageResult.snapshot.usage
    .missing .missing .missing .missing .missing .missing []
  ensure (noUsageResult.snapshot.observedModel == some "deepseek-chat")
    s!"no-usage: observedModel {repr noUsageResult.snapshot.observedModel}"
  ensure (noUsageResult.snapshot.finishReason == some "stop")
    s!"no-usage: finishReason {repr noUsageResult.snapshot.finishReason}"
  ensure (noUsageResult.snapshot.observedBytes == noUsageBytes.size)
    s!"no-usage: observedBytes {noUsageResult.snapshot.observedBytes}, expected {noUsageBytes.size}"
  ensure (noUsageResult.snapshot.done == true)
    "no-usage: done is false"
  ensure (noUsageResult.snapshot.eventCount == 0)
    s!"no-usage: eventCount {noUsageResult.snapshot.eventCount}, expected 0"
  ensure (noUsageResult.snapshot.jsonEventCount == 1)
    s!"no-usage: jsonEventCount {noUsageResult.snapshot.jsonEventCount}, expected 1"
  ensure (noUsageResult.snapshot.invalidEventCount == 0)
    s!"no-usage: invalidEventCount {noUsageResult.snapshot.invalidEventCount}"
  ensure (noUsageResult.snapshot.usageEventCount == 0)
    s!"no-usage: usageEventCount {noUsageResult.snapshot.usageEventCount}, expected 0"
  ensure (noUsageResult.snapshot.breach == none)
    s!"no-usage: breach {repr noUsageResult.snapshot.breach}"
  ensure (noUsageResult.snapshot.trailingUsage == false)
    "no-usage: trailingUsage is true"
  ensure (noUsageResult.snapshot.sawErrorEvent == false)
    "no-usage: sawErrorEvent is true"
  ensure (noUsageResult.snapshot.errorEventType == none &&
      noUsageResult.snapshot.errorEventCode == none)
    "no-usage: unexpected error fields"
  ensure (noUsageResult.snapshot.pendingEventAtEnd == false)
    "no-usage: pendingEventAtEnd is true"
  let noUsageAfter := noUsageBytes.toList
  ensure (noUsageAfter == noUsageBefore)
    "no-usage: input ByteArray changed after classifyFinite"
  ensure (noUsageAfter == (synthetic noUsageText).toList)
    "no-usage: input bytes differ from synthetic original"

  -- 2. 200 tool-call completion with no text content (content absent, and content null).
  let toolCallText :=
    "{\"model\":\"deepseek-chat\"," ++
    "\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"tool_calls\":[{\"id\":\"call_syn_1\",\"type\":\"function\"," ++
    "\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}," ++
    "\"finish_reason\":\"tool_calls\"}]}"
  let toolCallNullText :=
    toolCallText.replace "\"role\":\"assistant\"" "\"role\":\"assistant\",\"content\":null"
  ensure (!containsSubstr toolCallText "\"content\"")
    "tool-call: absent-content input unexpectedly contains content"
  ensure (containsSubstr toolCallText "\"tool_calls\"")
    "tool-call: absent-content input lacks tool_calls control"
  ensure (containsSubstr toolCallNullText "\"content\":null")
    "tool-call: null-content input lacks content:null control"
  for (name, text) in [("tool-call-absent", toolCallText),
      ("tool-call-null", toolCallNullText)] do
    let body := synthetic text
    let result := classifyFinite 200 body
    ensure (result.outcome == .success)
      s!"{name}: outcome {repr result.outcome}, expected .success"
    ensure (result.snapshot.observedModel == some "deepseek-chat")
      s!"{name}: observedModel {repr result.snapshot.observedModel}"
    ensure (result.snapshot.finishReason == some "tool_calls")
      s!"{name}: finishReason {repr result.snapshot.finishReason}"
    ensure (result.snapshot.usage.availability == .unknown)
      s!"{name}: availability {repr result.snapshot.usage.availability}"
    ensure (result.snapshot.usage == UsageReport.empty)
      s!"{name}: usage {repr result.snapshot.usage}, expected empty"
    ensure (result.snapshot.observedBytes == body.size)
      s!"{name}: observedBytes {result.snapshot.observedBytes}, expected {body.size}"
    ensure (result.snapshot.done == true)
      s!"{name}: done is false"

  -- 3. 200 error object: provider error carrying code, bounded fields, message absent.
  let errorMarker := "synthetic-provider-message-marker-7f3a"
  let errorText :=
    "{\"error\":{\"message\":\"" ++ errorMarker ++
    "\",\"type\":\"server_error\",\"code\":\"overloaded_synthetic\"}}"
  let errorBytes := synthetic errorText
  let errorRaw ← utf8Of "error-object" errorBytes
  ensure (containsSubstr errorRaw errorMarker)
    "error-object: raw bytes lack provider message marker control"
  let errorResult := classifyFinite 200 errorBytes
  ensure (errorResult.outcome == .providerError none (some "overloaded_synthetic"))
    s!"error-object: outcome {repr errorResult.outcome}, expected code-preferred provider error"
  ensure (errorResult.snapshot.sawErrorEvent == true)
    "error-object: sawErrorEvent is false"
  ensure (errorResult.snapshot.errorEventType == some "server_error")
    s!"error-object: errorEventType {repr errorResult.snapshot.errorEventType}"
  ensure (errorResult.snapshot.errorEventCode == some "overloaded_synthetic")
    s!"error-object: errorEventCode {repr errorResult.snapshot.errorEventCode}"
  ensure (errorResult.snapshot.observedBytes == errorBytes.size)
    s!"error-object: observedBytes {errorResult.snapshot.observedBytes}, expected {errorBytes.size}"
  ensure (!containsSubstr s!"{repr errorResult.outcome}" errorMarker)
    "error-object: outcome rendering exposes provider message marker"
  ensure (!containsSubstr s!"{repr errorResult.snapshot}" errorMarker)
    "error-object: snapshot rendering exposes provider message marker"
  ensure (!containsSubstr s!"{repr errorResult}" errorMarker)
    "error-object: result rendering exposes provider message marker"

  -- Long code is bounded to maxErrorFieldChars (exact value 256) in both snapshot and outcome.
  ensure (maxErrorFieldChars == 256)
    s!"error-field: maxErrorFieldChars {maxErrorFieldChars}, expected 256"
  let longCode := String.ofList (List.replicate 300 'c')
  ensure (longCode.length == 300)
    s!"long-code: control length {longCode.length}, expected 300"
  let boundedLongCode := boundedErrorField longCode
  ensure (boundedLongCode.length == maxErrorFieldChars)
    s!"long-code: bounded length {boundedLongCode.length}, expected {maxErrorFieldChars}"
  ensure (boundedLongCode != longCode)
    "long-code: long code was not bounded"
  let longCodeText :=
    "{\"error\":{\"type\":\"server_error\",\"code\":\"" ++ longCode ++ "\"}}"
  let longCodeResult := classifyFinite 200 (synthetic longCodeText)
  ensure (longCodeResult.outcome == .providerError none (some boundedLongCode))
    s!"long-code: outcome {repr longCodeResult.outcome}, expected bounded code"
  ensure (longCodeResult.snapshot.errorEventCode == some boundedLongCode)
    s!"long-code: errorEventCode {repr longCodeResult.snapshot.errorEventCode}"
  ensure (longCodeResult.snapshot.errorEventType == some "server_error")
    s!"long-code: errorEventType {repr longCodeResult.snapshot.errorEventType}"
  ensure (longCodeResult.snapshot.sawErrorEvent == true)
    "long-code: sawErrorEvent is false"

  -- Long type with no code falls back to bounded type in outcome and snapshot.
  let longType := String.ofList (List.replicate 300 't')
  let boundedLongType := boundedErrorField longType
  ensure (boundedLongType.length == maxErrorFieldChars)
    s!"long-type: bounded length {boundedLongType.length}, expected {maxErrorFieldChars}"
  let longTypeText := "{\"error\":{\"type\":\"" ++ longType ++ "\"}}"
  let longTypeResult := classifyFinite 200 (synthetic longTypeText)
  ensure (longTypeResult.outcome == .providerError none (some boundedLongType))
    s!"long-type: outcome {repr longTypeResult.outcome}, expected bounded type"
  ensure (longTypeResult.snapshot.errorEventType == some boundedLongType)
    s!"long-type: errorEventType {repr longTypeResult.snapshot.errorEventType}"
  ensure (longTypeResult.snapshot.errorEventCode == none)
    s!"long-type: errorEventCode {repr longTypeResult.snapshot.errorEventCode}, expected none"
  ensure (longTypeResult.snapshot.sawErrorEvent == true)
    "long-type: sawErrorEvent is false"

  -- 3b. 200 body carrying both a top-level error object and a valid completion shape:
  -- the error object takes precedence over the completion shape.
  let precedenceMarker := "synthetic-precedence-message-marker-b61d"
  let precedenceText :=
    "{\"model\":\"deepseek-chat\",\"error\":{\"message\":\"" ++ precedenceMarker ++
    "\",\"type\":\"server_error\",\"code\":\"precedence_synthetic\"}," ++
    "\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"hello\"}," ++
    "\"finish_reason\":\"stop\"}]}"
  ensure (containsSubstr precedenceText ("\"error\":{\"message\":\"" ++ precedenceMarker ++ "\""))
    "precedence: synthetic input lacks top-level error object control"
  ensure (containsSubstr precedenceText "\"choices\":[{\"message\":{")
    "precedence: synthetic input lacks valid completion shape control"
  let precedenceBytes := synthetic precedenceText
  let precedenceRaw ← utf8Of "precedence" precedenceBytes
  ensure (containsSubstr precedenceRaw precedenceMarker)
    "precedence: raw bytes lack provider message marker control"
  let precedenceResult := classifyFinite 200 precedenceBytes
  ensure (precedenceResult.outcome != .success)
    s!"precedence: outcome {repr precedenceResult.outcome} is .success"
  ensure (precedenceResult.outcome == .providerError none (some "precedence_synthetic"))
    s!"precedence: outcome {repr precedenceResult.outcome}, expected providerError code"
  ensure (precedenceResult.snapshot.sawErrorEvent == true)
    "precedence: sawErrorEvent is false"
  ensure (precedenceResult.snapshot.errorEventType == some "server_error")
    s!"precedence: errorEventType {repr precedenceResult.snapshot.errorEventType}"
  ensure (precedenceResult.snapshot.errorEventCode == some "precedence_synthetic")
    s!"precedence: errorEventCode {repr precedenceResult.snapshot.errorEventCode}"
  ensure (precedenceResult.snapshot.observedBytes == precedenceBytes.size)
    s!"precedence: observedBytes {precedenceResult.snapshot.observedBytes}, expected {precedenceBytes.size}"
  ensure (!containsSubstr s!"{repr precedenceResult.outcome}" precedenceMarker)
    "precedence: outcome rendering exposes provider message marker"
  ensure (!containsSubstr s!"{repr precedenceResult.snapshot}" precedenceMarker)
    "precedence: snapshot rendering exposes provider message marker"
  ensure (!containsSubstr s!"{repr precedenceResult}" precedenceMarker)
    "precedence: result rendering exposes provider message marker"

  -- 4. 200 empty object, invalid JSON, and non-object root are malformed.
  expectMalformed "empty-object" (synthetic "{}")
  let invalidText := "{\"choices\":"
  let invalidBytes := synthetic invalidText
  expectMalformed "invalid-json" invalidBytes
  expectMalformed "root-array" (synthetic "[1,2,3]")

  -- parseFiniteSnapshot directly: error on invalid JSON / non-object root, ok on objects.
  expectSnapshotError "invalid-json" invalidBytes
  expectSnapshotError "root-array" (synthetic "[1,2,3]")
  let noUsageParsed ← expectSnapshotOk "no-usage-parse" noUsageBytes
  ensure (noUsageParsed == noUsageResult.snapshot)
    "no-usage-parse: parseFiniteSnapshot snapshot differs from classifyFinite snapshot"
  ensure (noUsageParsed.observedBytes == noUsageBytes.size)
    s!"no-usage-parse: observedBytes {noUsageParsed.observedBytes}, expected {noUsageBytes.size}"
  ensure (noUsageParsed.usage.availability == .unknown)
    s!"no-usage-parse: availability {repr noUsageParsed.usage.availability}"
  ensure (noUsageParsed.usageEventCount == 0)
    s!"no-usage-parse: usageEventCount {noUsageParsed.usageEventCount}, expected 0"

  -- malformedSnapshot retains bytes.size and the malformed facts.
  let malformedDirect := malformedSnapshot invalidBytes
  ensure (malformedDirect.observedBytes == invalidBytes.size)
    s!"malformedSnapshot: observedBytes {malformedDirect.observedBytes}, expected {invalidBytes.size}"
  ensure (malformedDirect.done == false && malformedDirect.eventCount == 0 &&
      malformedDirect.jsonEventCount == 0)
    "malformedSnapshot: unexpected event or done facts"
  ensure (malformedDirect.usage == UsageReport.empty)
    s!"malformedSnapshot: usage {repr malformedDirect.usage}, expected empty"

  -- 5. Non-200 JSON error body: status retained, no code extraction, marker absent.
  let non200Marker := "synthetic-non200-marker-c4e1"
  let non200Text :=
    "{\"error\":{\"message\":\"" ++ non200Marker ++
    "\",\"type\":\"server_error\",\"code\":\"backend_unavailable\"}}"
  let non200Bytes := synthetic non200Text
  let non200Raw ← utf8Of "non-200" non200Bytes
  ensure (containsSubstr non200Raw non200Marker)
    "non-200: raw bytes lack provider message marker control"
  let non200Result := classifyFinite 503 non200Bytes
  ensure (non200Result.outcome == .providerError (some 503) none)
    s!"non-200: outcome {repr non200Result.outcome}, expected providerError (some 503) none"
  ensure (non200Result.snapshot.observedBytes == non200Bytes.size)
    s!"non-200: observedBytes {non200Result.snapshot.observedBytes}, expected {non200Bytes.size}"
  ensure (non200Result.snapshot == malformedSnapshot non200Bytes)
    "non-200: snapshot differs from malformedSnapshot"
  ensure (non200Result.snapshot.sawErrorEvent == false)
    "non-200: sawErrorEvent is true"
  ensure (non200Result.snapshot.errorEventType == none &&
      non200Result.snapshot.errorEventCode == none)
    "non-200: error fields were extracted"
  ensure (non200Result.snapshot.done == false && non200Result.snapshot.eventCount == 0 &&
      non200Result.snapshot.jsonEventCount == 0)
    "non-200: unexpected snapshot event facts"
  ensure (!containsSubstr s!"{repr non200Result.outcome}" non200Marker)
    "non-200: outcome rendering exposes provider message marker"
  ensure (!containsSubstr s!"{repr non200Result.snapshot}" non200Marker)
    "non-200: snapshot rendering exposes provider message marker"
  ensure (!containsSubstr s!"{repr non200Result}" non200Marker)
    "non-200: result rendering exposes provider message marker"

  -- 6. Shared usage extraction: finite and clean streaming agree on counts/extras.
  let cacheUsageText :=
    "{\"prompt_tokens\":100,\"completion_tokens\":25,\"total_tokens\":125," ++
    "\"prompt_cache_hit_tokens\":60,\"prompt_cache_miss_tokens\":40," ++
    "\"completion_tokens_details\":{\"reasoning_tokens\":7}}"
  let cacheResponseText :=
    "{\"model\":\"deepseek-reasoner\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":" ++ cacheUsageText ++ "}"
  let cacheBody := synthetic cacheResponseText
  let cacheBefore := cacheBody.toList
  let cacheResult := classifyFinite 200 cacheBody
  ensure (cacheResult.outcome == .success)
    s!"cache-usage: outcome {repr cacheResult.outcome}, expected .success"
  ensure (cacheResult.snapshot.usage.availability == .complete)
    s!"cache-usage: availability {repr cacheResult.snapshot.usage.availability}, expected .complete"
  ensure (cacheResult.snapshot.usageEventCount == 1)
    s!"cache-usage: usageEventCount {cacheResult.snapshot.usageEventCount}, expected 1"
  expectUsage "cache-usage-finite" cacheResult.snapshot.usage
    (.known 100) (.known 25) (.known 125) (.known 60) .missing (.known 7)
    [("prompt_cache_miss_tokens", 40)]
  ensure (cacheBody.toList == cacheBefore)
    "cache-usage: input ByteArray changed after classifyFinite"

  -- parseUsageObject directly maps the usage object with unknown availability.
  let usageLimits : RequestLimits :=
    { RequestLimits.default with maxBodyBytes := (synthetic cacheUsageText).size }
  let usageMembers ←
    match parseStrictObject usageLimits (synthetic cacheUsageText) with
    | .ok members => pure members
    | .error _ => throw <| IO.userError "cache-usage: failed to parse usage object"
  let directUsage := parseUsageObject usageMembers
  ensure (directUsage.availability == .unknown)
    s!"cache-usage-direct: availability {repr directUsage.availability}, expected .unknown"
  expectUsage "cache-usage-direct" directUsage
    (.known 100) (.known 25) (.known 125) (.known 60) .missing (.known 7)
    [("prompt_cache_miss_tokens", 40)]
  let directCompleted := { directUsage with availability := .complete }
  ensure (directCompleted == cacheResult.snapshot.usage)
    "cache-usage-direct: completed direct report differs from finite snapshot usage"

  -- Same response through the streaming observer with clean [DONE].
  let streamText := "data: " ++ cacheResponseText ++ "\n\ndata: [DONE]\n\n"
  let streamSnap := observeWhole (synthetic streamText)
  ensure (streamSnap.done == true)
    "cache-usage-stream: done is false"
  ensure (streamSnap.breach == none)
    s!"cache-usage-stream: breach {repr streamSnap.breach}"
  ensure (streamSnap.usage.availability == .complete)
    s!"cache-usage-stream: availability {repr streamSnap.usage.availability}, expected .complete"
  ensure (streamSnap.usageEventCount == 1)
    s!"cache-usage-stream: usageEventCount {streamSnap.usageEventCount}, expected 1"
  ensure (streamSnap.usage == cacheResult.snapshot.usage)
    s!"cache-usage-stream: usage {repr streamSnap.usage} differs from finite {repr cacheResult.snapshot.usage}"

  -- Known zeros stay distinct from missing counts in both finite and streaming paths.
  let zeroUsageText :=
    "{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0," ++
    "\"prompt_cache_hit_tokens\":0,\"completion_tokens_details\":{\"reasoning_tokens\":0}}"
  let zeroResponseText :=
    "{\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
    "\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":" ++ zeroUsageText ++ "}"
  let zeroResult := classifyFinite 200 (synthetic zeroResponseText)
  ensure (zeroResult.outcome == .success)
    s!"zero-usage: outcome {repr zeroResult.outcome}, expected .success"
  ensure (zeroResult.snapshot.usage.availability == .complete)
    s!"zero-usage: availability {repr zeroResult.snapshot.usage.availability}"
  ensure (zeroResult.snapshot.usageEventCount == 1)
    s!"zero-usage: usageEventCount {zeroResult.snapshot.usageEventCount}, expected 1"
  expectUsage "zero-usage-finite" zeroResult.snapshot.usage
    (.known 0) (.known 0) (.known 0) (.known 0) .missing (.known 0) []
  ensure (zeroResult.snapshot.usage.cacheWrite == .missing)
    "zero-usage: absent cacheWrite is not missing"
  ensure (zeroResult.snapshot.usage.input == .known 0)
    "zero-usage: reported zero input is not known zero"
  let zeroStreamSnap :=
    observeWhole (synthetic ("data: " ++ zeroResponseText ++ "\n\ndata: [DONE]\n\n"))
  -- parseUsageObject directly on the zero/omitted object keeps known zeros distinct from missing.
  let zeroUsageLimits : RequestLimits :=
    { RequestLimits.default with maxBodyBytes := (synthetic zeroUsageText).size }
  let zeroUsageMembers ←
    match parseStrictObject zeroUsageLimits (synthetic zeroUsageText) with
    | .ok members => pure members
    | .error _ => throw <| IO.userError "zero-usage-direct: failed to parse usage object"
  let zeroDirect := parseUsageObject zeroUsageMembers
  ensure (zeroDirect.availability == .unknown)
    s!"zero-usage-direct: availability {repr zeroDirect.availability}, expected .unknown"
  expectUsage "zero-usage-direct" zeroDirect
    (.known 0) (.known 0) (.known 0) (.known 0) .missing (.known 0) []
  ensure (zeroDirect.cacheWrite == .missing)
    "zero-usage-direct: absent cacheWrite is not missing"
  ensure (zeroDirect.input == .known 0)
    "zero-usage-direct: reported zero input is not known zero"
  let zeroDirectCompleted := { zeroDirect with availability := .complete }
  ensure (zeroDirectCompleted == zeroResult.snapshot.usage)
    "zero-usage-direct: completed direct report differs from finite snapshot usage"
  ensure (zeroStreamSnap.usage.availability == .complete)
    s!"zero-usage-stream: availability {repr zeroStreamSnap.usage.availability}"
  ensure (zeroStreamSnap.usageEventCount == 1)
    s!"zero-usage-stream: usageEventCount {zeroStreamSnap.usageEventCount}, expected 1"
  ensure (zeroStreamSnap.usage == zeroResult.snapshot.usage)
    s!"zero-usage-stream: usage {repr zeroStreamSnap.usage} differs from finite {repr zeroResult.snapshot.usage}"

  IO.println "C10a: PASS"
