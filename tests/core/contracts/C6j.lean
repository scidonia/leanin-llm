import Llm

open Llm
open Llm.Limits
open Llm.DeepSeek
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def observeStreamWith (limits : StreamLimits) (stream : String) : ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def observeStream (stream : String) : ObserveSnapshot :=
  observeStreamWith StreamLimits.default stream

def classifyOf (stream : String) : AttemptOutcome :=
  Llm.DeepSeek.classifyCleanEnd (observeStream stream)

def main : IO Unit := do
  let cleanStream :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}\n\n" ++
    "data: [DONE]\n\n"
  ensure (classifyOf cleanStream == .success)
    s!"clean classify: {repr (classifyOf cleanStream)}"

  let noDoneStream := "data: {\"model\":\"m\"}\n\n"
  ensure (classifyOf noDoneStream == .truncated)
    s!"no-done classify: {repr (classifyOf noDoneStream)}"

  let malformedStream := "data: not json\n\ndata: [DONE]\n\n"
  ensure (classifyOf malformedStream == .malformedStream)
    s!"malformed classify: {repr (classifyOf malformedStream)}"

  let codeErrorStream := "data: {\"error\":{\"code\":\"e\"}}\n\ndata: [DONE]\n\n"
  ensure (classifyOf codeErrorStream == .providerError none (some "e"))
    s!"code error classify: {repr (classifyOf codeErrorStream)}"

  let typeOnlyStream := "data: {\"error\":{\"type\":\"bad_type\"}}\n\ndata: [DONE]\n\n"
  ensure (classifyOf typeOnlyStream == .providerError none (some "bad_type"))
    s!"type-only error classify: {repr (classifyOf typeOnlyStream)}"

  let malformedPlusError :=
    "data: not json\n\n" ++
    "data: {\"error\":{\"code\":\"e\"}}\n\n" ++
    "data: [DONE]\n\n"
  ensure (classifyOf malformedPlusError == .providerError none (some "e"))
    s!"malformed+error classify: {repr (classifyOf malformedPlusError)}"

  let breachStream :=
    "data: not json\n\n" ++
    "data: {\"error\":{\"code\":\"e\"}}\n\n" ++
    "data: " ++ String.ofList (List.replicate 100 'q')
  let smallPending : StreamLimits :=
    { maxResponseBytes := none, maxPendingEventBytes := 40 }
  let breachSnap := observeStreamWith smallPending breachStream
  ensure (breachSnap.sawErrorEvent == true)
    s!"breach stream sawErrorEvent: {repr breachSnap.sawErrorEvent}"
  ensure (breachSnap.errorEventCode == some "e")
    s!"breach stream errorEventCode: {repr breachSnap.errorEventCode}"
  ensure (breachSnap.breach == some (.pendingEventBytes 41 40))
    s!"breach stream breach: {repr breachSnap.breach}"
  ensure (Llm.DeepSeek.classifyCleanEnd breachSnap ==
      .limitBreach (.pendingEventBytes 41 40))
    s!"breach classify: {repr (Llm.DeepSeek.classifyCleanEnd breachSnap)}"

  IO.println "C6j: PASS"
