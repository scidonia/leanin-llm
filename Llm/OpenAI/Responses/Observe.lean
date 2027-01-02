import Llm.Limits
import Llm.Json
import Llm.Usage
import Llm.Lifecycle
import Llm.Snapshot
import Llm.DeepSeek.Sse
import Llm.OpenAI.Finite

/-!
# `Llm.OpenAI.Responses.Observe`

OpenAI Responses SSE stream observation over the shared bounded scanner. The SSE `event:` name
is authoritative for Responses event semantics: named terminal/error events
(`response.completed`, `response.failed`, `response.incomplete`, `error`) stop consumption at
their event boundary, text deltas accumulate
(`response.output_text.delta`), and tool item deltas merge by `output_index`
(`response.output_item.added`, `response.function_call_arguments.delta`,
`response.custom_tool_call_input.delta`, `response.tool_call_arguments.delta`). The `event:`
name and `data:` payload bytes are consumed as delivered and never rewritten; `[DONE]` is not a
success sentinel and clean EOF is not completion.

For every valid JSON object, generic response facts are read from the nested `response` object
when present, otherwise from the event object itself: latest string `model`, latest string
`status` (or `finish_reason` fallback), and the latest `usage` object, mapped exactly like
`Llm.OpenAI.Responses.Finite` and replaced rather than summed. Missing usage stays all-missing
and explicit zeros stay `known 0`. Error events retain only bounded `type`/`code` fields and
never the provider message or raw payload. Every observed fact and the accumulated content are
retained on truncation, breach or malformed events.

Bound semantics match the shared scanner: the hard pending-event breach
(`StreamLimits.maxPendingEventBytes`) excludes the offending byte and stops consumption. The
optional `StreamLimits.maxResponseBytes` bound limits observation only: once exceeded it stops
JSON, usage and content accumulation while lightweight framing and the hard pending-event limit
continue, recognizing later named terminal/error events without parsing. Earlier facts and
content survive, `observationTruncated` is exposed separately from `breach`, and truncation
alone does not change the terminal outcome.
-/

namespace Llm.OpenAI.Responses

open Llm.Limits
open Llm.Usage
open Llm.Json
open Llm.DeepSeek.Sse
open Llm.OpenAI

/-- One accumulated OpenAI Responses tool item, keyed by its `output_index`. -/
structure AccumulatedResponseToolCall where
  outputIndex : Nat
  itemId : String
  itemType : String
  callId : String
  name : String
  arguments : String
deriving DecidableEq, Repr

/-- The accumulated Responses stream content: concatenated text and merged tool items ordered
by ascending `outputIndex`. -/
structure ResponseStreamContent where
  text : String
  toolCalls : List AccumulatedResponseToolCall
deriving DecidableEq, Repr

private structure ObserveFacts where
  usage : UsageReport := UsageReport.empty
  finishReason : Option String := none
  observedModel : Option String := none
  done : Bool := false
  trailingUsage : Bool := false
  eventCount : Nat := 0
  jsonEventCount : Nat := 0
  invalidEventCount : Nat := 0
  usageEventCount : Nat := 0
  sawErrorEvent : Bool := false
  errorEventType : Option String := none
  errorEventCode : Option String := none
  usageObserved : Bool := false
  text : String := ""
  toolCalls : List AccumulatedResponseToolCall := []
  terminated : Bool := false

private structure ObserveStateImpl where
  sse : SseState := Llm.DeepSeek.Sse.empty
  facts : ObserveFacts := {}

/-- Opaque observer state: a bounded SSE scanner plus accumulated OpenAI Responses facts and
content. It exposes no pending-buffer projection. -/
@[irreducible] def ObserveState : Type := ObserveStateImpl

private def mkObserveState (state : ObserveStateImpl) : ObserveState := by
  unfold ObserveState
  exact state

private def observeStateImpl (state : ObserveState) : ObserveStateImpl := by
  unfold ObserveState at state
  exact state

/-- The empty observer state. -/
def observeStart : ObserveState :=
  mkObserveState {}

private def isTerminalEventName : Option String → Bool
  | some "response.completed" => true
  | some "response.failed" => true
  | some "response.incomplete" => true
  | some "error" => true
  | _ => false

private def isToolDeltaEventName : Option String → Bool
  | some "response.function_call_arguments.delta" => true
  | some "response.custom_tool_call_input.delta" => true
  | some "response.tool_call_arguments.delta" => true
  | _ => false

private def isToolItemType (itemType : String) : Bool :=
  itemType == "function_call" || itemType == "custom_tool_call" || itemType == "tool_call"

/-- Map a Responses usage object's members into a `UsageReport` with `unknown` availability;
the caller decides terminal availability. -/
private def responsesUsageOf (members : List (String × JsonNode)) : UsageReport :=
  let input := countOfJson? (findMember "input_tokens" members)
  let output := countOfJson? (findMember "output_tokens" members)
  let totalReported := countOfJson? (findMember "total_tokens" members)
  let cacheRead :=
    match findMember "input_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "cached_tokens" details)
    | _ => .missing
  let reasoning :=
    match findMember "output_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "reasoning_tokens" details)
    | _ => .missing
  {
    availability := .unknown
    input := input
    output := output
    totalReported := totalReported
    cacheRead := cacheRead
    cacheWrite := .missing
    reasoning := reasoning
    nativeExtras := []
  }

private def statusOfMembers (members : List (String × JsonNode)) : Option String :=
  match findMember "status" members with
  | some (.string value) => some value
  | _ =>
      match findMember "finish_reason" members with
      | some (.string value) => some value
      | _ => none

private def hasObjectError (members : List (String × JsonNode)) : Bool :=
  match findMember "error" members with
  | some (.object _) => true
  | _ => false

private def applyObjectError (fields : ErrorFields)
    (members : List (String × JsonNode)) : ErrorFields :=
  match findMember "error" members with
  | some (.object errorMembers) =>
      extractErrorFields errorMembers fields.errorType fields.errorCode
  | _ => fields

private def stringMember? (name : String)
    (members : List (String × JsonNode)) : Option String :=
  match findMember name members with
  | some (.string value) => some value
  | _ => none

private def outputIndexMember? (members : List (String × JsonNode)) : Option Nat :=
  match findMember "output_index" members with
  | some node => natOfJson? node
  | none => none

private def findToolIndexByItemId (calls : List AccumulatedResponseToolCall)
    (itemId : String) : Option Nat :=
  if itemId.isEmpty then
    none
  else
    (calls.find? (fun call => call.itemId == itemId)).map (fun call => call.outputIndex)

private def insertOrMergeToolCall (calls : List AccumulatedResponseToolCall)
    (outputIndex : Nat) (itemId itemType callId name arguments : String) :
    List AccumulatedResponseToolCall :=
  let rec go : List AccumulatedResponseToolCall → List AccumulatedResponseToolCall
    | [] =>
        [{
          outputIndex := outputIndex
          itemId := itemId
          itemType := itemType
          callId := callId
          name := name
          arguments := arguments
        }]
    | call :: rest =>
        if call.outputIndex == outputIndex then
          {
            call with
            itemId := if call.itemId.isEmpty then itemId else call.itemId
            itemType := if call.itemType.isEmpty then itemType else call.itemType
            callId := if call.callId.isEmpty then callId else call.callId
            name := if call.name.isEmpty then name else call.name
            arguments := call.arguments ++ arguments
          } :: rest
        else if outputIndex < call.outputIndex then
          {
            outputIndex := outputIndex
            itemId := itemId
            itemType := itemType
            callId := callId
            name := name
            arguments := arguments
          } :: call :: rest
        else
          call :: go rest
  go calls

private def processOutputItemAdded (facts : ObserveFacts)
    (members : List (String × JsonNode)) : ObserveFacts :=
  match findMember "item" members with
  | some (.object item) =>
      let itemType := (stringMember? "type" item).getD ""
      if !isToolItemType itemType then
        facts
      else
        let itemId := (stringMember? "id" item).getD ""
        let callId := (stringMember? "call_id" item).getD ""
        let name := (stringMember? "name" item).getD ""
        let initialArguments :=
          match stringMember? "arguments" item with
          | some value => value
          | none =>
              if itemType == "custom_tool_call" then
                (stringMember? "input" item).getD ""
              else
                ""
        let outputIndex :=
          match outputIndexMember? members with
          | some value => value
          | none =>
              match findToolIndexByItemId facts.toolCalls itemId with
              | some value => value
              | none => facts.toolCalls.length
        {
          facts with
          toolCalls := insertOrMergeToolCall facts.toolCalls outputIndex itemId itemType
            callId name initialArguments
        }
  | _ => facts

private def processToolDelta (facts : ObserveFacts)
    (members : List (String × JsonNode)) : ObserveFacts :=
  match stringMember? "delta" members with
  | some fragment =>
      let itemId := (stringMember? "item_id" members).getD ""
      let outputIndex :=
        match outputIndexMember? members with
        | some value => value
        | none =>
            match findToolIndexByItemId facts.toolCalls itemId with
            | some value => value
            | none => facts.toolCalls.length
      {
        facts with
        toolCalls := insertOrMergeToolCall facts.toolCalls outputIndex itemId "" "" ""
          fragment
      }
  | none => facts

private def processContent (facts : ObserveFacts) (eventName : Option String)
    (members : List (String × JsonNode)) : ObserveFacts :=
  if eventName == some "response.output_text.delta" then
    match stringMember? "delta" members with
    | some fragment => { facts with text := facts.text ++ fragment }
    | none => facts
  else if eventName == some "response.output_item.added" then
    processOutputItemAdded facts members
  else if isToolDeltaEventName eventName then
    processToolDelta facts members
  else
    facts

private def processEventObject (facts : ObserveFacts) (eventName : Option String)
    (members : List (String × JsonNode)) : ObserveFacts :=
  let facts1 := { facts with jsonEventCount := facts.jsonEventCount + 1 }
  let payload :=
    match findMember "response" members with
    | some (.object responseMembers) => responseMembers
    | _ => members
  let facts2 :=
    match observedModelOf payload with
    | some model => { facts1 with observedModel := some model }
    | none => facts1
  let status := statusOfMembers payload
  let facts3 :=
    match status with
    | some value => { facts2 with finishReason := some value }
    | none => facts2
  let hasErrorObject := hasObjectError payload || hasObjectError members
  let fields0 : ErrorFields :=
    { errorType := facts3.errorEventType, errorCode := facts3.errorEventCode }
  let fields1 := applyObjectError fields0 payload
  let fields2 := applyObjectError fields1 members
  let namedError := eventName == some "error" || eventName == some "response.failed"
  let facts4 := {
    facts3 with
    sawErrorEvent := facts3.sawErrorEvent || hasErrorObject || namedError
    errorEventType := fields2.errorType
    errorEventCode := fields2.errorCode
  }
  let facts5 := processContent facts4 eventName members
  let isTerminal := isTerminalEventName eventName
  let facts6 :=
    match findMember "usage" payload with
    | some (.object usageMembers) =>
        {
          facts5 with
          usage := responsesUsageOf usageMembers
          usageObserved := true
          usageEventCount := facts5.usageEventCount + 1
          trailingUsage := facts5.trailingUsage || isTerminal
        }
    | _ => facts5
  match eventName with
  | some "response.completed" =>
      let statusCompleted := status.isNone || status == some "completed"
      if statusCompleted then
        if hasErrorObject then
          { facts6 with terminated := true, done := false }
        else
          { facts6 with terminated := true, done := true }
      else if status == some "failed" then
        { facts6 with terminated := true, done := false, sawErrorEvent := true }
      else
        { facts6 with terminated := true, done := false }
  | some "response.failed" =>
      { facts6 with terminated := true, done := false, sawErrorEvent := true }
  | some "response.incomplete" =>
      { facts6 with terminated := true, done := false }
  | some "error" =>
      { facts6 with terminated := true, done := false, sawErrorEvent := true }
  | _ => facts6

private def terminateMalformedEvent (facts : ObserveFacts)
    (eventName : Option String) : ObserveFacts :=
  match eventName with
  | some "response.completed" => { facts with terminated := true }
  | some "response.failed" => { facts with terminated := true, sawErrorEvent := true }
  | some "response.incomplete" => { facts with terminated := true }
  | some "error" => { facts with terminated := true, sawErrorEvent := true }
  | _ => facts

private def handleEvent (facts : ObserveFacts) (event : SseEvent) : ObserveFacts :=
  if facts.terminated then
    facts
  else
    let facts1 := { facts with eventCount := facts.eventCount + 1 }
    let eventName := event.eventName
    match parseStrictJson RequestLimits.default event.data.toUTF8 with
    | .error _ =>
        terminateMalformedEvent
          { facts1 with invalidEventCount := facts1.invalidEventCount + 1 } eventName
    | .ok (.object members) =>
        processEventObject facts1 eventName members
    | .ok _ =>
        terminateMalformedEvent
          { facts1 with invalidEventCount := facts1.invalidEventCount + 1 } eventName

/-- Lightweight event handling once observation is truncated: recognize only the named
terminal/error events without JSON parsing, fact accumulation or event counts. -/
private def handleFramedEvent (facts : ObserveFacts) (event : SseEvent) : ObserveFacts :=
  if facts.terminated then
    facts
  else
    match event.eventName with
    | some "response.completed" => { facts with done := true, terminated := true }
    | some "response.failed" => { facts with sawErrorEvent := true, terminated := true }
    | some "error" => { facts with sawErrorEvent := true, terminated := true }
    | some "response.incomplete" => { facts with terminated := true }
    | _ => facts

private def foldOneChunk (limits : StreamLimits) (impl : ObserveStateImpl)
    (chunk : ByteArray) : ObserveStateImpl :=
  let (sse', facts') :=
    Llm.DeepSeek.Sse.foldChunkFramed limits impl.sse impl.facts chunk
      (fun facts event => handleEvent facts event)
      (fun facts event => handleFramedEvent facts event)
  { sse := sse', facts := facts' }

/-- Replay a chunk byte by byte, stopping immediately after the byte that dispatches a named
terminal/error event, so no trailing event or byte in the chunk is consumed. -/
private partial def foldUntilTerminal (limits : StreamLimits) (impl : ObserveStateImpl)
    (bytes : List UInt8) : ObserveStateImpl :=
  match bytes with
  | [] => impl
  | b :: rest =>
      if impl.facts.terminated ||
          (Llm.DeepSeek.Sse.snapshot impl.sse).breach.isSome then
        impl
      else
        let next := foldOneChunk limits impl (ByteArray.mk #[b])
        foldUntilTerminal limits next rest

private def nextChunkState (limits : StreamLimits) (impl : ObserveStateImpl)
    (chunk : ByteArray) : ObserveStateImpl :=
  if impl.facts.terminated then
    impl
  else
    let whole := foldOneChunk limits impl chunk
    if whole.facts.terminated then
      foldUntilTerminal limits impl chunk.toList
    else
      whole

/-- Fold one response chunk into the observer. While observation is active, events are parsed
and dispatched through the bounded SSE scanner; after observation truncation only lightweight
framing continues, recognizing named terminal/error events without parsing. A named
terminal/error event stops consuming further events or bytes, and a hard pending-event breach
also stops consumption. -/
def observeChunk (limits : StreamLimits) (state : ObserveState) (chunk : ByteArray) :
    ObserveState :=
  let impl := observeStateImpl state
  if impl.facts.terminated then
    state
  else
    mkObserveState (nextChunkState limits impl chunk)

/-- The result of folding one chunk into the observer: the updated observer state, the accepted
leading byte count of the chunk and any hard limit breach now recorded. On a hard breach the
accepted count is the number of bytes strictly before the first offending byte, equal to the
increase in the scanner's `framedBytes`; the offending byte and every later byte are excluded.
With no hard breach the accepted count is the chunk length (or zero when observation was already
finished). -/
structure ObserveProgress where
  state : ObserveState
  acceptedBytes : Nat
  breach : Option LimitBreach

/-- Fold one chunk into the observer and report how many leading bytes of the chunk were
accepted, together with any hard limit breach reached during the fold. This is the pure progress
projection of `observeChunk`: the returned state equals `observeChunk limits state chunk`, the
accepted prefix is the framed bytes strictly before the first offending byte on a hard breach,
and earlier usage facts remain retained on the returned state. Observation-only truncation sets
`observationTruncated` on the returned state without recording a breach. -/
def observeChunkProgress (limits : StreamLimits) (state : ObserveState)
    (chunk : ByteArray) : ObserveProgress :=
  let impl := observeStateImpl state
  let before := Llm.DeepSeek.Sse.snapshot impl.sse
  if impl.facts.terminated then
    { state := state, acceptedBytes := 0, breach := before.breach }
  else
    let nextImpl := nextChunkState limits impl chunk
    let after := Llm.DeepSeek.Sse.snapshot nextImpl.sse
    {
      state := mkObserveState nextImpl
      acceptedBytes :=
        match after.breach with
        | some _ => after.framedBytes - before.framedBytes
        | none => chunk.size
      breach := after.breach
    }

/-- End the stream observation: finish the SSE scanner and return every observed fact, with
usage availability derived from whether usage was observed and the stream ended cleanly with a
completed response, no hard breach and no observation truncation. Usage observed before
truncation or breach keeps its counts at `.partial` availability, and truncation is exposed
separately from `breach` and the terminal outcome. -/
def observeEnd (state : ObserveState) : Llm.Snapshot.ObserveSnapshot :=
  let impl := observeStateImpl state
  let sseFinished := Llm.DeepSeek.Sse.finish impl.sse
  let sseSnapshot := Llm.DeepSeek.Sse.snapshot sseFinished
  let facts := impl.facts
  let availability : UsageAvailability :=
    if !facts.usageObserved then
      .unknown
    else if facts.done && sseSnapshot.breach.isNone &&
        !sseSnapshot.observationTruncated then
      .complete
    else
      .partial
  {
    usage := { facts.usage with availability := availability }
    finishReason := facts.finishReason
    observedModel := facts.observedModel
    done := facts.done
    trailingUsage := facts.trailingUsage
    eventCount := facts.eventCount
    jsonEventCount := facts.jsonEventCount
    invalidEventCount := facts.invalidEventCount
    usageEventCount := facts.usageEventCount
    observedBytes := sseSnapshot.observedBytes
    breach := sseSnapshot.breach
    sawErrorEvent := facts.sawErrorEvent
    errorEventType := facts.errorEventType
    errorEventCode := facts.errorEventCode
    pendingEventAtEnd := sseSnapshot.pendingEventAtEnd
    observationTruncated := sseSnapshot.observationTruncated
  }

/-- The accumulated text and tool-item content observed so far. -/
def observeContent (state : ObserveState) : ResponseStreamContent :=
  let facts := (observeStateImpl state).facts
  { text := facts.text, toolCalls := facts.toolCalls }

/-- Deterministically classify a clean transport end from the observed facts: a hard limit
breach wins, then an error (`sawErrorEvent`), then malformed events, then success only when a
clean `response.completed` was observed (including through lightweight framing after
observation truncation), otherwise truncation. Truncation alone does not produce a limit breach
or alter the terminal outcome. -/
def classifyCleanEnd (snapshot : Llm.Snapshot.ObserveSnapshot) :
    Llm.Lifecycle.AttemptOutcome :=
  match snapshot.breach with
  | some breach => .limitBreach breach
  | none =>
      if snapshot.sawErrorEvent then
        let code :=
          match snapshot.errorEventCode with
          | some code => some code
          | none => snapshot.errorEventType
        .providerError none code
      else if snapshot.invalidEventCount > 0 then
        .malformedStream
      else if snapshot.done then
        .success
      else
        .truncated

end Llm.OpenAI.Responses
