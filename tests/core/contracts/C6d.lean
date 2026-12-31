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
  let emptyReport : UsageReport := UsageReport.empty
  ensure (emptyReport.availability == .unknown)
    s!"empty availability: {repr emptyReport.availability}"
  ensure (emptyReport.input == .missing) "empty input missing"
  ensure (emptyReport.output == .missing) "empty output missing"
  ensure (emptyReport.totalReported == .missing) "empty totalReported missing"
  ensure (emptyReport.cacheRead == .missing) "empty cacheRead missing"
  ensure (emptyReport.cacheWrite == .missing) "empty cacheWrite missing"
  ensure (emptyReport.reasoning == .missing) "empty reasoning missing"
  ensure (emptyReport.nativeExtras == []) s!"empty nativeExtras: {repr emptyReport.nativeExtras}"
  ensure (emptyReport.derivedTotal == .missing) "empty derivedTotal missing"

  let zeroReport : UsageReport := {
    availability := .complete
    input := .known 0
    output := .known 0
    totalReported := .known 0
    reasoning := .known 0
  }
  ensure (zeroReport.input == .known 0 && zeroReport.input != .missing) "zero input"
  ensure (zeroReport.output == .known 0 && zeroReport.output != .missing) "zero output"
  ensure (zeroReport.totalReported == .known 0 && zeroReport.totalReported != .missing)
    "zero totalReported"
  ensure (zeroReport.reasoning == .known 0 && zeroReport.reasoning != .missing)
    "zero reasoning"
  ensure (zeroReport.derivedTotal == .known 0)
    s!"zero derivedTotal: {repr zeroReport.derivedTotal}"
  ensure (zeroReport.cacheRead == .missing) "zero cacheRead missing"

  let reportedOnly : UsageReport := {
    availability := .complete
    input := .known 3
    output := .known 4
    totalReported := .known 100
  }
  ensure (reportedOnly.derivedTotal == .known 7)
    s!"reportedOnly derivedTotal: {repr reportedOnly.derivedTotal}"
  ensure (reportedOnly.totalReported == .known 100)
    s!"reportedOnly totalReported: {repr reportedOnly.totalReported}"

  let partialTotal : UsageReport := { availability := .partial, input := .known 3 }
  ensure (partialTotal.derivedTotal == .missing)
    s!"partialTotal derivedTotal: {repr partialTotal.derivedTotal}"

  let zeroStream :=
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0,\"completion_tokens_details\":{\"reasoning_tokens\":0}}}\n\ndata: [DONE]\n\n"
  let zeroSnap := observeStream zeroStream
  ensure (zeroSnap.usage.availability == .complete)
    s!"zero stream availability: {repr zeroSnap.usage.availability}"
  ensure (zeroSnap.usage.input == .known 0) s!"zero stream input: {repr zeroSnap.usage.input}"
  ensure (zeroSnap.usage.output == .known 0)
    s!"zero stream output: {repr zeroSnap.usage.output}"
  ensure (zeroSnap.usage.totalReported == .known 0)
    s!"zero stream totalReported: {repr zeroSnap.usage.totalReported}"
  ensure (zeroSnap.usage.reasoning == .known 0)
    s!"zero stream reasoning: {repr zeroSnap.usage.reasoning}"
  ensure (zeroSnap.usage.cacheRead == .missing)
    s!"zero stream cacheRead: {repr zeroSnap.usage.cacheRead}"
  ensure (zeroSnap.usage.cacheWrite == .missing)
    s!"zero stream cacheWrite: {repr zeroSnap.usage.cacheWrite}"
  ensure (zeroSnap.usage.nativeExtras == [])
    s!"zero stream nativeExtras: {repr zeroSnap.usage.nativeExtras}"
  ensure (zeroSnap.usage.derivedTotal == .known 0)
    s!"zero stream derivedTotal: {repr zeroSnap.usage.derivedTotal}"
  ensure (zeroSnap.usageEventCount == 1)
    s!"zero stream usageEventCount: {zeroSnap.usageEventCount}"
  ensure zeroSnap.trailingUsage "zero stream trailingUsage"
  ensure (zeroSnap.invalidEventCount == 0)
    s!"zero stream invalidEventCount: {zeroSnap.invalidEventCount}"

  let wrongTypedStream :=
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":\"10\",\"completion_tokens\":true,\"total_tokens\":null,\"prompt_cache_hit_tokens\":-1,\"prompt_cache_miss_tokens\":1.5,\"completion_tokens_details\":{\"reasoning_tokens\":\"2\"}}}\n\ndata: [DONE]\n\n"
  let wrongSnap := observeStream wrongTypedStream
  ensure (wrongSnap.usage.availability == .complete)
    s!"wrong typed availability: {repr wrongSnap.usage.availability}"
  ensure (wrongSnap.usage.input == .missing)
    s!"wrong typed input: {repr wrongSnap.usage.input}"
  ensure (wrongSnap.usage.output == .missing)
    s!"wrong typed output: {repr wrongSnap.usage.output}"
  ensure (wrongSnap.usage.totalReported == .missing)
    s!"wrong typed totalReported: {repr wrongSnap.usage.totalReported}"
  ensure (wrongSnap.usage.cacheRead == .missing)
    s!"wrong typed cacheRead: {repr wrongSnap.usage.cacheRead}"
  ensure (wrongSnap.usage.cacheWrite == .missing)
    s!"wrong typed cacheWrite: {repr wrongSnap.usage.cacheWrite}"
  ensure (wrongSnap.usage.reasoning == .missing)
    s!"wrong typed reasoning: {repr wrongSnap.usage.reasoning}"
  ensure (wrongSnap.usage.nativeExtras == [])
    s!"wrong typed nativeExtras: {repr wrongSnap.usage.nativeExtras}"
  ensure (wrongSnap.usage.derivedTotal == .missing)
    s!"wrong typed derivedTotal: {repr wrongSnap.usage.derivedTotal}"
  ensure (wrongSnap.usageEventCount == 1)
    s!"wrong typed usageEventCount: {wrongSnap.usageEventCount}"
  ensure (!wrongSnap.trailingUsage) "wrong typed trailingUsage"
  ensure (wrongSnap.finishReason == some "stop")
    s!"wrong typed finishReason: {repr wrongSnap.finishReason}"
  ensure (wrongSnap.invalidEventCount == 0)
    s!"wrong typed invalidEventCount: {wrongSnap.invalidEventCount}"

  IO.println "C6d: PASS"
