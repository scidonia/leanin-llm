import Llm

open Llm
open Llm.Error
open Llm.Usage
open Llm.Pricing

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectInvalidTariff {α : Type} (res : Except Error α) (param : String)
    (label : String) : IO Unit := do
  match res with
  | .error e =>
      ensure (e.code == .invalidTariff) s!"{label}: code {repr e.code} != invalidTariff"
      ensure (e.param == some param) s!"{label}: param {repr e.param} != some {param}"
  | .ok _ => throw <| IO.userError s!"{label}: expected error, got ok"

def expectUnknown (est : PriceEstimate) (reason : CostUnknownReason)
    (label : String) : IO Unit := do
  match est with
  | .unknown r => ensure (r == reason) s!"{label}: reason {repr r} != {repr reason}"
  | .known .. => throw <| IO.userError s!"{label}: expected unknown {repr reason}, got known"

def currencyOk (code : String) : IO Currency := do
  match Currency.ofString code with
  | .ok c => pure c
  | .error e => throw <| IO.userError s!"currency {code} unexpectedly rejected: {repr e}"

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let eur ← currencyOk "EUR"
  ensure (Currency.render usd == "USD") s!"USD render: {Currency.render usd}"
  ensure (Currency.render eur == "EUR") s!"EUR render: {Currency.render eur}"

  for code in ["usd", "Usd", "US", "USDT", "", "U5D", "US ", "ÜSD"] do
    expectInvalidTariff (Currency.ofString code) "currency" s!"currency {code}"

  let valid : RateTable := {
    version := "v-valid", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }
  match RateTable.validate valid with
  | .ok () => pure ()
  | .error e => throw <| IO.userError s!"valid table rejected: {repr e}"

  let emptyVersion : RateTable := {
    version := "", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }
  expectInvalidTariff (RateTable.validate emptyVersion) "version" "empty version"

  let omittedDefault : RateTable := {
    version := "v-default", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := none }
  ensure (omittedDefault.outputIncludesReasoning == true)
    s!"omitted outputIncludesReasoning default: {omittedDefault.outputIncludesReasoning}"

  let nested : RateTable := {
    version := "v-nested", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := some 100, outputIncludesReasoning := true }
  expectInvalidTariff (RateTable.validate nested) "reasoning" "nested reasoning rate"

  let completeUsage : UsageReport := {
    availability := .complete, input := .known 1, output := .known 2,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .known 5, nativeExtras := [] }
  expectUnknown (estimate nested completeUsage) .invalidTariff "nested complete"
  expectUnknown (estimate nested UsageReport.empty) .invalidTariff "nested empty"

  let separate : RateTable := {
    version := "v-separate", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := some 100, outputIncludesReasoning := false }
  match RateTable.validate separate with
  | .ok () => pure ()
  | .error e => throw <| IO.userError s!"separate reasoning table rejected: {repr e}"

  IO.println "C7a: PASS"
