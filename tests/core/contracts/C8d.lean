import Llm

open Llm.Error
open Llm.Limits
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def observeStream (limits : StreamLimits) (stream : String) : Llm.DeepSeek.ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def checkClassified (label : String) (snapshot : Llm.DeepSeek.ObserveSnapshot)
    (expected : AttemptOutcome) : IO Unit := do
  let outcome : AttemptOutcome := Llm.DeepSeek.classifyCleanEnd snapshot
  ensure (outcome == expected)
    s!"{label}: classified {repr outcome}, expected {repr expected}"
  let admitted : AttemptState := { phase := .admitted, cleanedUp := false }
  let settled := admitted.finish outcome
  ensure settled.accepted s!"{label}: finish accepted was false"
  ensure (settled.outcome == outcome)
    s!"{label}: finish outcome {repr settled.outcome} differs from classified outcome"
  ensure (settled.outcome == expected)
    s!"{label}: finish outcome {repr settled.outcome} differs from expected outcome"
  ensure (settled.state.phase == .terminal outcome)
    s!"{label}: terminal phase {repr settled.state.phase} differs from the classified outcome"
  ensure (settled.state.phase == .terminal expected)
    s!"{label}: terminal phase {repr settled.state.phase} differs from the expected outcome"

def main : IO Unit := do
  let cleanStream :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: [DONE]\n\n"
  let cleanSnapshot := observeStream StreamLimits.default cleanStream
  ensure cleanSnapshot.done "clean: snapshot.done is false"
  ensure (cleanSnapshot.breach == none) "clean: snapshot.breach is not none"
  ensure (!cleanSnapshot.sawErrorEvent) "clean: snapshot.sawErrorEvent is true"
  ensure (cleanSnapshot.invalidEventCount == 0)
    s!"clean: invalidEventCount {cleanSnapshot.invalidEventCount} is not 0"
  checkClassified "clean" cleanSnapshot .success

  let truncatedStream := "data: {\"model\":\"deepseek-chat\"}\n\n"
  let truncatedSnapshot := observeStream StreamLimits.default truncatedStream
  ensure (!truncatedSnapshot.done) "truncated: snapshot.done is true"
  ensure (truncatedSnapshot.breach == none) "truncated: snapshot.breach is not none"
  ensure (!truncatedSnapshot.sawErrorEvent) "truncated: snapshot.sawErrorEvent is true"
  ensure (truncatedSnapshot.invalidEventCount == 0)
    s!"truncated: invalidEventCount {truncatedSnapshot.invalidEventCount} is not 0"
  checkClassified "truncated" truncatedSnapshot .truncated

  let malformedStream := "data: not json\n\ndata: [DONE]\n\n"
  let malformedSnapshot := observeStream StreamLimits.default malformedStream
  ensure (malformedSnapshot.breach == none) "malformed: snapshot.breach is not none"
  ensure (!malformedSnapshot.sawErrorEvent) "malformed: snapshot.sawErrorEvent is true"
  ensure (malformedSnapshot.invalidEventCount > 0)
    s!"malformed: invalidEventCount {malformedSnapshot.invalidEventCount} is not positive"
  ensure malformedSnapshot.done "malformed: snapshot.done is false"
  checkClassified "malformed then [DONE]" malformedSnapshot .malformedStream

  let nonObjectMalformedStream := "data: [1,2]\n\ndata: [DONE]\n\n"
  let nonObjectMalformedSnapshot := observeStream StreamLimits.default nonObjectMalformedStream
  ensure (nonObjectMalformedSnapshot.breach == none)
    "non-object malformed: snapshot.breach is not none"
  ensure (!nonObjectMalformedSnapshot.sawErrorEvent)
    "non-object malformed: snapshot.sawErrorEvent is true"
  ensure (nonObjectMalformedSnapshot.invalidEventCount > 0)
    s!"non-object malformed: invalidEventCount {nonObjectMalformedSnapshot.invalidEventCount} is not positive"
  ensure nonObjectMalformedSnapshot.done "non-object malformed: snapshot.done is false"
  checkClassified "non-object malformed then [DONE]" nonObjectMalformedSnapshot .malformedStream

  let codedErrorStream :=
    "data: {\"error\":{\"code\":\"overloaded\",\"message\":\"SECRET_PROVIDER_BODY\"}}\n\n"
  let codedErrorSnapshot := observeStream StreamLimits.default codedErrorStream
  ensure codedErrorSnapshot.sawErrorEvent "coded error: snapshot.sawErrorEvent is false"
  ensure (codedErrorSnapshot.errorEventCode == some "overloaded")
    s!"coded error: errorEventCode {repr codedErrorSnapshot.errorEventCode} differs"
  ensure (codedErrorSnapshot.errorEventType == none)
    s!"coded error: errorEventType {repr codedErrorSnapshot.errorEventType} is not none"
  checkClassified "coded provider error" codedErrorSnapshot
    (.providerError none (some "overloaded"))

  let typeOnlyErrorStream :=
    "data: {\"error\":{\"type\":\"server_error\",\"message\":\"SECRET_PROVIDER_BODY\"}}\n\n"
  let typeOnlyErrorSnapshot := observeStream StreamLimits.default typeOnlyErrorStream
  ensure typeOnlyErrorSnapshot.sawErrorEvent "type-only error: snapshot.sawErrorEvent is false"
  ensure (typeOnlyErrorSnapshot.errorEventCode == none)
    s!"type-only error: errorEventCode {repr typeOnlyErrorSnapshot.errorEventCode} is not none"
  ensure (typeOnlyErrorSnapshot.errorEventType == some "server_error")
    s!"type-only error: errorEventType {repr typeOnlyErrorSnapshot.errorEventType} differs"
  checkClassified "type-only provider error" typeOnlyErrorSnapshot
    (.providerError none (some "server_error"))

  let errorAndMalformedStream :=
    "data: {\"error\":{\"code\":\"overloaded\"}}\n\ndata: not json\n\ndata: [DONE]\n\n"
  let errorAndMalformedSnapshot := observeStream StreamLimits.default errorAndMalformedStream
  ensure errorAndMalformedSnapshot.sawErrorEvent
    "error+malformed: snapshot.sawErrorEvent is false"
  ensure (errorAndMalformedSnapshot.errorEventCode == some "overloaded")
    s!"error+malformed: errorEventCode {repr errorAndMalformedSnapshot.errorEventCode} differs"
  ensure (errorAndMalformedSnapshot.invalidEventCount > 0)
    s!"error+malformed: invalidEventCount {errorAndMalformedSnapshot.invalidEventCount} is not positive"
  ensure errorAndMalformedSnapshot.done "error+malformed: snapshot.done is false"
  checkClassified "error then malformed then [DONE]" errorAndMalformedSnapshot
    (.providerError none (some "overloaded"))

  let breachLimits : StreamLimits :=
    { StreamLimits.default with maxResponseBytes := some 3 }
  let breachSnapshot := observeStream breachLimits "data: ok\n\n"
  ensure (breachSnapshot.breach == some (.responseBytes 4 3))
    s!"breach: snapshot.breach {repr breachSnapshot.breach} differs"
  checkClassified "breach" breachSnapshot (.limitBreach (.responseBytes 4 3))

  -- The error event is folded before the breaching limit is applied to the [DONE] chunk so
  -- that the snapshot carries both an in-band error and a response-byte breach; the breach
  -- outcome must dominate the provider error.
  let breachingErrorStream :=
    "data: {\"error\":{\"code\":\"overloaded\"}}\n\ndata: [DONE]\n\n"
  let errorEventChunk := "data: {\"error\":{\"code\":\"overloaded\"}}\n\n"
  let doneChunk := "data: [DONE]\n\n"
  ensure (breachingErrorStream == errorEventChunk ++ doneChunk)
    "breaching error fixture is not the error event plus [DONE]"
  let breachingErrorState :=
    Llm.DeepSeek.observeChunk breachLimits
      (Llm.DeepSeek.observeChunk StreamLimits.default Llm.DeepSeek.observeStart
        errorEventChunk.toUTF8)
      doneChunk.toUTF8
  let breachingErrorSnapshot := Llm.DeepSeek.observeEnd breachingErrorState
  ensure breachingErrorSnapshot.sawErrorEvent
    "breaching error: snapshot.sawErrorEvent is false"
  ensure (breachingErrorSnapshot.breach == some (.responseBytes 4 3))
    s!"breaching error: snapshot.breach {repr breachingErrorSnapshot.breach} differs"
  checkClassified "breaching error" breachingErrorSnapshot
    (.limitBreach (.responseBytes 4 3))

  IO.println "C8d: PASS"
