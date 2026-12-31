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

def basis (inputTotal cacheRead cacheWrite uncachedInput output : Nat)
    (reasoning : Option Nat) : PriceBasis :=
  { inputTotal := inputTotal, cacheRead := cacheRead, cacheWrite := cacheWrite,
    uncachedInput := uncachedInput, output := output, reasoning := reasoning }

def roundedByFormula (rounding : Rounding) (n d : Nat) : Nat :=
  match rounding with
  | .floor => n / d
  | .ceil => (n + d - 1) / d
  | .halfUp => (2 * n + d) / (2 * d)

def recompute (table : RateTable) (b : PriceBasis) (rounding : Rounding) : Nat :=
  let numerator :=
    b.uncachedInput * table.input.getD 0
      + b.cacheRead * table.cacheRead.getD 0
      + b.cacheWrite * table.cacheWrite.getD 0
      + b.output * table.output.getD 0
      + (b.reasoning.getD 0) * table.reasoning.getD 0
  let denominator := table.unit.scale
  roundedByFormula rounding numerator denominator

def checkEstimate (table : RateTable) (usage : UsageReport) (inp out : Nat)
    (expectedAmount : Nat) (expectedBasis : PriceBasis) (label : String) : IO Unit := do
  match estimate table usage with
  | .known amount currency version unit rounding b =>
      ensure (amount == expectedAmount) s!"{label}: amountMinor {amount} != {expectedAmount}"
      ensure (currency == table.currency) s!"{label}: currency mismatch"
      ensure (version == table.version) s!"{label}: tableVersion {version} != {table.version}"
      ensure (unit == table.unit) s!"{label}: unit mismatch"
      ensure (rounding == table.rounding) s!"{label}: rounding mismatch"
      ensure (b.inputTotal == inp) s!"{label}: basis inputTotal {b.inputTotal} != {inp}"
      ensure (b.cacheRead == 0) s!"{label}: basis cacheRead {b.cacheRead} != 0"
      ensure (b.cacheWrite == 0) s!"{label}: basis cacheWrite {b.cacheWrite} != 0"
      ensure (b.uncachedInput == inp - 0 - 0)
        s!"{label}: basis uncachedInput {b.uncachedInput} != {inp - 0 - 0}"
      ensure (b.output == out) s!"{label}: basis output {b.output} != {out}"
      ensure (b.reasoning == none) s!"{label}: basis reasoning {repr b.reasoning} != none"
      ensure (b == expectedBasis) s!"{label}: basis {repr b} != {repr expectedBasis}"
      ensure (amount == recompute table b rounding)
        s!"{label}: amount {amount} != recomputed {recompute table b rounding}"
  | .unknown reason =>
      throw <| IO.userError s!"{label}: expected known, got unknown {repr reason}"

def usageCounts (inp out : Nat) : UsageReport :=
  { availability := .complete, input := .known inp, output := .known out,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }

def main : IO Unit := do
  ensure (RateUnit.perMillionTokens.scale == 1000000)
    s!"perMillionTokens scale: {RateUnit.perMillionTokens.scale}"
  ensure (RateUnit.perThousandTokens.scale == 1000)
    s!"perThousandTokens scale: {RateUnit.perThousandTokens.scale}"
  ensure (RateUnit.perToken.scale == 1)
    s!"perToken scale: {RateUnit.perToken.scale}"

  let usd ← currencyOk "USD"
  let eur ← currencyOk "EUR"

  let unitTable : RateTable := {
    version := "v-unit", currency := eur, unit := .perThousandTokens, rounding := .floor,
    input := some 3, output := some 4, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }
  checkEstimate unitTable (usageCounts 1000 2000) 1000 2000 11
    (basis 1000 0 0 1000 2000 none) "v-unit"

  let tokenTable : RateTable := {
    version := "v-token", currency := usd, unit := .perToken, rounding := .ceil,
    input := some 7, output := some 3, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }
  checkEstimate tokenTable (usageCounts 5 2) 5 2 41
    (basis 5 0 0 5 2 none) "v-token"

  let metaTable : RateTable := {
    version := "v-meta-1", currency := eur, unit := .perThousandTokens, rounding := .ceil,
    input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }
  checkEstimate metaTable (usageCounts 1000 1) 1000 1 2
    (basis 1000 0 0 1000 1 none) "v-meta-1"

  IO.println "C7c: PASS"
