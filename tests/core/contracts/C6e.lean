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
  let repeatStream :=
    "data: {\"choices\":[{\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"prompt_cache_miss_tokens\":6,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"total_tokens\":27}}\n\n" ++
    "data: [DONE]\n\n"
  let repeatSnap := observeStream repeatStream
  ensure (repeatSnap.usageEventCount == 2)
    s!"repeat usageEventCount: {repeatSnap.usageEventCount}"
  ensure (repeatSnap.usage.input == .known 20)
    s!"repeat input: {repr repeatSnap.usage.input}"
  ensure (repeatSnap.usage.output == .missing)
    s!"repeat output: {repr repeatSnap.usage.output}"
  ensure (repeatSnap.usage.totalReported == .known 27)
    s!"repeat totalReported: {repr repeatSnap.usage.totalReported}"
  ensure (repeatSnap.usage.cacheRead == .missing)
    s!"repeat cacheRead: {repr repeatSnap.usage.cacheRead}"
  ensure (repeatSnap.usage.cacheWrite == .missing)
    s!"repeat cacheWrite: {repr repeatSnap.usage.cacheWrite}"
  ensure (repeatSnap.usage.reasoning == .missing)
    s!"repeat reasoning: {repr repeatSnap.usage.reasoning}"
  ensure (repeatSnap.usage.nativeExtras == [])
    s!"repeat nativeExtras: {repr repeatSnap.usage.nativeExtras}"
  ensure (repeatSnap.usage.derivedTotal == .missing)
    s!"repeat derivedTotal: {repr repeatSnap.usage.derivedTotal}"
  ensure (repeatSnap.usage.availability == .complete)
    s!"repeat availability: {repr repeatSnap.usage.availability}"
  ensure repeatSnap.trailingUsage "repeat trailingUsage"
  ensure (repeatSnap.finishReason == some "length")
    s!"repeat finishReason: {repr repeatSnap.finishReason}"

  let nestedStream :=
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"prompt_cache_miss_tokens\":6,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: [DONE]\n\n"
  let nestedSnap := observeStream nestedStream
  ensure (nestedSnap.usage.input == .known 10)
    s!"nested input: {repr nestedSnap.usage.input}"
  ensure (nestedSnap.usage.output == .known 5)
    s!"nested output: {repr nestedSnap.usage.output}"
  ensure (nestedSnap.usage.totalReported == .known 15)
    s!"nested totalReported: {repr nestedSnap.usage.totalReported}"
  ensure (nestedSnap.usage.cacheRead == .known 4)
    s!"nested cacheRead: {repr nestedSnap.usage.cacheRead}"
  ensure (nestedSnap.usage.cacheWrite == .missing)
    s!"nested cacheWrite: {repr nestedSnap.usage.cacheWrite}"
  ensure (nestedSnap.usage.reasoning == .known 2)
    s!"nested reasoning: {repr nestedSnap.usage.reasoning}"
  ensure (nestedSnap.usage.nativeExtras == [("prompt_cache_miss_tokens", 6)])
    s!"nested nativeExtras: {repr nestedSnap.usage.nativeExtras}"
  ensure (nestedSnap.usage.derivedTotal == .known 15)
    s!"nested derivedTotal: {repr nestedSnap.usage.derivedTotal}"
  ensure (!nestedSnap.trailingUsage) "nested trailingUsage"

  let nonTrailing :=
    "data: {\"choices\":[{\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n"
  let nonTrailingSnap := observeStream nonTrailing
  ensure (nonTrailingSnap.usage.input == .known 1)
    s!"nonTrailing input: {repr nonTrailingSnap.usage.input}"
  ensure (nonTrailingSnap.usage.output == .known 1)
    s!"nonTrailing output: {repr nonTrailingSnap.usage.output}"
  ensure (!nonTrailingSnap.trailingUsage) "nonTrailing trailingUsage"
  ensure (nonTrailingSnap.usage.availability == .complete)
    s!"nonTrailing availability: {repr nonTrailingSnap.usage.availability}"

  IO.println "C6e: PASS"
