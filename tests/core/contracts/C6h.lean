import Llm

open Llm
open Llm.Limits
open Llm.Usage
open Llm.DeepSeek

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def observeStream (stream : String) : ObserveSnapshot :=
  let limits := StreamLimits.default
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def main : IO Unit := do
  let malformedStream :=
    "data: not json\n\n" ++
    "data: {\"a\":1,\"a\":2}\n\n" ++
    "data: [1,2]\n\n" ++
    "data: {\"model\":\"kept\"}\n\n" ++
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n"
  let snap := observeStream malformedStream
  ensure (snap.eventCount == 6) s!"eventCount: {snap.eventCount}"
  ensure (snap.jsonEventCount == 2) s!"jsonEventCount: {snap.jsonEventCount}"
  ensure (snap.invalidEventCount == 3) s!"invalidEventCount: {snap.invalidEventCount}"
  ensure (snap.observedModel == some "kept")
    s!"observedModel: {repr snap.observedModel}"
  ensure (snap.finishReason == some "stop")
    s!"finishReason: {repr snap.finishReason}"
  ensure snap.done s!"done: {snap.done}"
  ensure (snap.breach == none) s!"breach: {repr snap.breach}"
  ensure (snap.usage.availability == .unknown)
    s!"usage availability: {repr snap.usage.availability}"
  ensure (snap.usageEventCount == 0) s!"usageEventCount: {snap.usageEventCount}"
  ensure (Llm.DeepSeek.classifyCleanEnd snap == .malformedStream)
    s!"classify: {repr (Llm.DeepSeek.classifyCleanEnd snap)}"

  IO.println "C6h: PASS"
