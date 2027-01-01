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

def table (cur : Currency) (reasoning : Option Nat) : RateTable :=
  { version := "v-reason-sep", currency := cur, unit := .perToken, rounding := .floor,
    input := some 10, output := some 20, cacheRead := none, cacheWrite := none,
    reasoning := reasoning, outputIncludesReasoning := false }

def usage (reasoning : Count) : UsageReport :=
  { availability := .complete, input := .known 1, output := .known 2,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := reasoning, nativeExtras := [] }

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let tRate := table usd (some 100)
  let tNone := table usd none

  expectKnown (estimate tRate (usage (.known 5))) tRate 550
    (basis 1 0 0 1 2 (some 5)) "rate 100 reasoning 5"
  expectKnown (estimate tRate (usage (.known 0))) tRate 50
    (basis 1 0 0 1 2 (some 0)) "rate 100 reasoning 0"
  expectUnknown (estimate tRate (usage .missing)) (.missingRequiredCount .reasoning)
    "rate 100 reasoning missing"

  expectUnknown (estimate tNone (usage (.known 5))) (.missingRate .reasoning)
    "no reasoning rate reasoning 5"
  expectKnown (estimate tNone (usage (.known 0))) tNone 50
    (basis 1 0 0 1 2 (some 0)) "no rate reasoning 0"
  expectKnown (estimate tNone (usage .missing)) tNone 50
    (basis 1 0 0 1 2 none) "no rate reasoning missing"

  ensure (550 == 1*10 + 2*20 + 5*100) s!"additive reasoning formula"
  ensure (550 != 90) s!"output-only amount differs"

  IO.println "C7h: PASS"
