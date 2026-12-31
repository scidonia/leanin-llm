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

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let table : RateTable := {
    version := "v-d", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }

  expectUnknown (estimate table UsageReport.empty) .usageUnknown "empty usage"

  let unknownKnown : UsageReport := {
    availability := .unknown, input := .known 1, output := .known 1,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate table unknownKnown) .usageUnknown "unknown availability known counts"

  let partialKnown : UsageReport := {
    availability := .partial, input := .known 1, output := .known 1,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate table partialKnown) .usagePartial "partial availability known counts"

  let missingInput : UsageReport := {
    availability := .complete, input := .missing, output := .known 1,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate table missingInput) (.missingRequiredCount .input)
    "complete missing input"

  let missingOutput : UsageReport := {
    availability := .complete, input := .known 1, output := .missing,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate table missingOutput) (.missingRequiredCount .output)
    "complete missing output"

  let missingBoth : UsageReport := {
    availability := .complete, input := .missing, output := .missing,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }
  expectUnknown (estimate table missingBoth) (.missingRequiredCount .input)
    "complete missing both"

  IO.println "C7d: PASS"
