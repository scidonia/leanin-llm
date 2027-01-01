import Llm

open Llm
open Llm.Limits
open Llm.Usage
open Llm.DeepSeek

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def observeStreamWith (limits : StreamLimits) (stream : String) : ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def observeStream (stream : String) : ObserveSnapshot :=
  observeStreamWith StreamLimits.default stream

def main : IO Unit := do
  let truncatedUsage :=
    "data: {\"model\":\"m\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\n"
  let truncatedUsageSnap := observeStream truncatedUsage
  ensure (!truncatedUsageSnap.done)
    s!"truncated usage done: {truncatedUsageSnap.done}"
  ensure (truncatedUsageSnap.observedModel == some "m")
    s!"truncated usage model: {repr truncatedUsageSnap.observedModel}"
  ensure (truncatedUsageSnap.finishReason == some "stop")
    s!"truncated usage finishReason: {repr truncatedUsageSnap.finishReason}"
  ensure (truncatedUsageSnap.usage.availability == .partial)
    s!"truncated usage availability: {repr truncatedUsageSnap.usage.availability}"
  ensure (truncatedUsageSnap.usage.input == .known 7)
    s!"truncated usage input: {repr truncatedUsageSnap.usage.input}"
  ensure (truncatedUsageSnap.usage.output == .known 3)
    s!"truncated usage output: {repr truncatedUsageSnap.usage.output}"
  ensure (truncatedUsageSnap.usageEventCount == 1)
    s!"truncated usage usageEventCount: {truncatedUsageSnap.usageEventCount}"
  ensure (!truncatedUsageSnap.pendingEventAtEnd)
    "truncated usage pendingEventAtEnd"
  ensure (Llm.DeepSeek.classifyCleanEnd truncatedUsageSnap == .truncated)
    s!"truncated usage classify: {repr (Llm.DeepSeek.classifyCleanEnd truncatedUsageSnap)}"

  let truncatedPending :=
    "data: {\"model\":\"m\"}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9}}\n"
  let truncatedPendingSnap := observeStream truncatedPending
  ensure (!truncatedPendingSnap.done)
    s!"truncated pending done: {truncatedPendingSnap.done}"
  ensure truncatedPendingSnap.pendingEventAtEnd "truncated pending flag"
  ensure (truncatedPendingSnap.observedModel == some "m")
    s!"truncated pending model: {repr truncatedPendingSnap.observedModel}"
  ensure (truncatedPendingSnap.jsonEventCount == 1)
    s!"truncated pending jsonEventCount: {truncatedPendingSnap.jsonEventCount}"
  ensure (truncatedPendingSnap.eventCount == 1)
    s!"truncated pending eventCount: {truncatedPendingSnap.eventCount}"
  ensure (truncatedPendingSnap.usage.availability == .unknown)
    s!"truncated pending availability: {repr truncatedPendingSnap.usage.availability}"
  ensure (truncatedPendingSnap.observedBytes == truncatedPending.toUTF8.size)
    s!"truncated pending observedBytes: {truncatedPendingSnap.observedBytes}, expected {truncatedPending.toUTF8.size}"
  ensure (Llm.DeepSeek.classifyCleanEnd truncatedPendingSnap == .truncated)
    s!"truncated pending classify: {repr (Llm.DeepSeek.classifyCleanEnd truncatedPendingSnap)}"

  let firstModelRecord := "data: {\"model\":\"m\"}\n\n"
  let breachPendingStream := firstModelRecord ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":40}}\n\n"
  let smallPending : StreamLimits :=
    { maxResponseBytes := none, maxPendingEventBytes := 20 }
  let breachPendingSnap := observeStreamWith smallPending breachPendingStream
  ensure (breachPendingSnap.observedModel == some "m")
    s!"breach pending model: {repr breachPendingSnap.observedModel}"
  ensure (breachPendingSnap.jsonEventCount == 1)
    s!"breach pending jsonEventCount: {breachPendingSnap.jsonEventCount}"
  ensure (breachPendingSnap.usage.availability == .unknown)
    s!"breach pending availability: {repr breachPendingSnap.usage.availability}"
  ensure (breachPendingSnap.breach == some (.pendingEventBytes 21 20))
    s!"breach pending breach: {repr breachPendingSnap.breach}"
  ensure (breachPendingSnap.observedBytes == firstModelRecord.toUTF8.size + 20)
    s!"breach pending observedBytes: {breachPendingSnap.observedBytes}"
  ensure (Llm.DeepSeek.classifyCleanEnd breachPendingSnap ==
      .limitBreach (.pendingEventBytes 21 20))
    s!"breach pending classify: {repr (Llm.DeepSeek.classifyCleanEnd breachPendingSnap)}"

  let usageEvent :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\n"
  let afterUsage := "data: {\"error\":{\"code\":\"x\"}}\n\n"
  let usageBytes := usageEvent.toUTF8.size
  let observationLimits : StreamLimits :=
    { maxResponseBytes := some (usageBytes + 1), maxPendingEventBytes := 1000 }
  let observationSnap := observeStreamWith observationLimits (usageEvent ++ afterUsage)
  ensure (observationSnap.usage.availability == .partial)
    s!"observation truncation availability: {repr observationSnap.usage.availability}"
  ensure (observationSnap.usage.input == .known 7)
    s!"observation truncation input: {repr observationSnap.usage.input}"
  ensure (observationSnap.usage.output == .known 3)
    s!"observation truncation output: {repr observationSnap.usage.output}"
  ensure (observationSnap.observedBytes == usageBytes + 1)
    s!"observation truncation observedBytes: {observationSnap.observedBytes}"
  ensure (observationSnap.breach == none)
    s!"observation truncation breach: {repr observationSnap.breach}"
  ensure observationSnap.observationTruncated
    "observation truncation flag is false"
  ensure (observationSnap.usageEventCount == 1)
    s!"observation truncation usageEventCount: {observationSnap.usageEventCount}"
  ensure (observationSnap.eventCount == 1)
    s!"observation truncation eventCount: {observationSnap.eventCount}"
  ensure (observationSnap.jsonEventCount == 1)
    s!"observation truncation jsonEventCount: {observationSnap.jsonEventCount}"
  ensure (observationSnap.invalidEventCount == 0)
    s!"observation truncation invalidEventCount: {observationSnap.invalidEventCount}"
  ensure (!observationSnap.sawErrorEvent)
    "observation truncation parsed event after truncation"
  ensure (!observationSnap.done)
    "observation truncation done is true without [DONE]"
  ensure (Llm.DeepSeek.classifyCleanEnd observationSnap == .truncated)
    s!"observation truncation classify: {repr (Llm.DeepSeek.classifyCleanEnd observationSnap)}"

  let cleanUsage :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n"
  let cleanUsageSnap := observeStream cleanUsage
  ensure (cleanUsageSnap.usage.availability == .complete)
    s!"clean usage availability: {repr cleanUsageSnap.usage.availability}"

  let cleanNoUsage :=
    "data: {\"model\":\"m\"}\n\ndata: [DONE]\n\n"
  let cleanNoUsageSnap := observeStream cleanNoUsage
  ensure (cleanNoUsageSnap.usage.availability == .unknown)
    s!"clean no-usage availability: {repr cleanNoUsageSnap.usage.availability}"

  IO.println "C6i: PASS"
