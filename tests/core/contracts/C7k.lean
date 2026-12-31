import Llm

open Llm
open Llm.Usage
open Llm.Pricing

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def currencyOk (code : String) : IO Currency := do
  match Currency.ofString code with
  | .ok c => pure c
  | .error e => throw <| IO.userError s!"currency {code} unexpectedly rejected: {repr e}"

def expectUnknown (est : PriceEstimate) (reason : CostUnknownReason)
    (label : String) : IO Unit := do
  match est with
  | .unknown r => ensure (r == reason) s!"{label}: reason {repr r} != {repr reason}"
  | .known .. => throw <| IO.userError s!"{label}: expected unknown {repr reason}, got known"

def table (cur : Currency) (version : String) (inp out cr cw rsn : Option Nat)
    (oir : Bool := true) : RateTable :=
  { version := version, currency := cur, unit := .perToken, rounding := .floor,
    input := inp, output := out, cacheRead := cr, cacheWrite := cw,
    reasoning := rsn, outputIncludesReasoning := oir }

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let base := table usd "v-k" (some 1) (some 1) none none none

  let invalid := table usd "" (some 1) (some 1) none none none
  expectUnknown (estimate invalid UsageReport.empty) .invalidTariff
    "1a invalid tariff with empty usage"
  let complete1 : UsageReport := {
    availability := .complete, input := .known 1, output := .known 1,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate invalid complete1) .invalidTariff
    "1b invalid tariff with complete usage"

  let unknownUsage : UsageReport := {
    availability := .unknown, input := .missing, output := .missing,
    totalReported := .missing, cacheRead := .known 5, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate base unknownUsage) .usageUnknown
    "2 availability unknown before cache rate"

  let partialUsage : UsageReport := {
    availability := .partial, input := .missing, output := .known 1,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate base partialUsage) .usagePartial
    "3 availability partial before missing input"

  let bothMissing : UsageReport := {
    availability := .complete, input := .missing, output := .missing,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate base bothMissing) (.missingRequiredCount .input)
    "4 input before output"

  let missingInputCache : UsageReport := {
    availability := .complete, input := .missing, output := .known 1,
    totalReported := .missing, cacheRead := .known 5, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate base missingInputCache) (.missingRequiredCount .input)
    "5 input before cache rate"

  let inputOnly := table usd "v-k-6" (some 1) none none none none
  let cacheOverflow : UsageReport := {
    availability := .complete, input := .known 10, output := .known 0,
    totalReported := .missing, cacheRead := .known 11, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate inputOnly cacheOverflow) (.missingRate .cacheRead)
    "6 missing cache rate before inconsistency"

  let cacheReadRate := table usd "v-k-7" (some 1) none (some 5) none none
  let writeKnownReadMissing : UsageReport := {
    availability := .complete, input := .known 10, output := .known 0,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .known 2,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate cacheReadRate writeKnownReadMissing)
    (.missingRequiredCount .cacheRead) "7 missing required cacheRead count"

  let fullSep := table usd "v-k-8" (some 10) (some 20) (some 20) (some 30) (some 100) false
  let overlapReasoningMissing : UsageReport := {
    availability := .complete, input := .known 10, output := .known 2,
    totalReported := .missing, cacheRead := .known 6, cacheWrite := .known 5,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate fullSep overlapReasoningMissing) .inconsistentUsage
    "8 inconsistency before reasoning"

  let reasoningOnly := table usd "v-k-9" none none none none (some 100) false
  let reasoningMissing : UsageReport := {
    availability := .complete, input := .known 1, output := .known 2,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate reasoningOnly reasoningMissing)
    (.missingRequiredCount .reasoning) "9 reasoning before input rate"

  let noRates := table usd "v-k-10" none none none none none
  let inputOutputRatesMissing : UsageReport := {
    availability := .complete, input := .known 1, output := .known 2,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate noRates inputOutputRatesMissing) (.missingRate .input)
    "10 input rate before output rate"

  IO.println "C7k: PASS"
