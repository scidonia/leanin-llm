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

def usage (reasoning : Count) : UsageReport :=
  { availability := .complete, input := .known 1, output := .known 2,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := reasoning, nativeExtras := [] }

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let table : RateTable := {
    version := "v-reason", currency := usd, unit := .perToken, rounding := .floor,
    input := some 10, output := some 20, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }

  expectKnown (estimate table (usage (.known 5))) table 50
    (basis 1 0 0 1 2 (some 5)) "reasoning known 5"
  expectKnown (estimate table (usage (.known 7))) table 50
    (basis 1 0 0 1 2 (some 7)) "reasoning known 7"
  expectKnown (estimate table (usage .missing)) table 50
    (basis 1 0 0 1 2 none) "reasoning missing"

  ensure (50 == 1*10 + 2*20) s!"nested reasoning amount formula"
  ensure (50 != 1*10 + (2+5)*20) s!"reasoning not added to output (5)"
  ensure (50 != 1*10 + (2+7)*20) s!"reasoning not added to output (7)"

  IO.println "C7g: PASS"
