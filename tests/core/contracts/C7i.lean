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

def expectKnown (est : PriceEstimate) (table : RateTable) (amount : Nat)
    (b : PriceBasis) (label : String) : IO Unit := do
  match est with
  | .known a c v u r b' =>
      ensure (a == amount) s!"{label}: amountMinor {a} != {amount}"
      ensure (c == table.currency) s!"{label}: currency mismatch"
      ensure (v == table.version) s!"{label}: tableVersion mismatch"
      ensure (u == table.unit) s!"{label}: unit mismatch"
      ensure (r == table.rounding) s!"{label}: rounding mismatch"
      ensure (b' == b) s!"{label}: basis {repr b'} != {repr b}"
  | .unknown reason =>
      throw <| IO.userError s!"{label}: expected known {amount}, got unknown {repr reason}"

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let table : RateTable := {
    version := "v-opt", currency := usd, unit := .perToken, rounding := .floor,
    input := some 1, output := some 2, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }

  let usageFull : UsageReport := {
    availability := .complete, input := .known 3, output := .known 4,
    totalReported := .known 999, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .known 7, nativeExtras := [("prompt_cache_miss_tokens", 6)] }

  let usageNoExtras : UsageReport := {
    availability := .complete, input := .known 3, output := .known 4,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .known 7, nativeExtras := [] }

  let usageNoReasoning : UsageReport := {
    availability := .complete, input := .known 3, output := .known 4,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }

  let estFull := estimate table usageFull
  let estNoExtras := estimate table usageNoExtras
  let estNoReasoning := estimate table usageNoReasoning

  expectKnown estFull table 11 (basis 3 0 0 3 4 (some 7)) "optional fields present"
  expectKnown estNoExtras table 11 (basis 3 0 0 3 4 (some 7)) "optional fields absent"
  expectKnown estNoReasoning table 11 (basis 3 0 0 3 4 none) "reasoning absent"
  ensure (estFull == estNoExtras)
    s!"full and no-extras estimates differ: {repr estFull} vs {repr estNoExtras}"

  ensure (11 == 3*1 + 4*2) s!"relevant count formula"
  ensure (11 != 999) s!"reported total does not price"
  ensure (11 != (3+6)*1 + 4*2) s!"native extras do not price"

  IO.println "C7i: PASS"
