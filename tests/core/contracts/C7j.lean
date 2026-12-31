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

def table (cur : Currency) (version : String) (inp out cr : Option Nat) : RateTable :=
  { version := version, currency := cur, unit := .perToken, rounding := .floor,
    input := inp, output := out, cacheRead := cr, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }

def usage (inp out : Nat) (cr : Count := .missing) : UsageReport :=
  { availability := .complete, input := .known inp, output := .known out,
    totalReported := .missing, cacheRead := cr, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let noRates := table usd "v-zero" none none none
  let inputRate := table usd "v-j-in" (some 1) none none
  let outputRate := table usd "v-j-out" none (some 1) none
  let cacheRate := table usd "v-j-cache" none none (some 5)

  expectKnown (estimate noRates (usage 0 0)) noRates 0
    (basis 0 0 0 0 0 none) "zero counts no rates"
  expectUnknown (estimate noRates (usage 10 0)) (.missingRate .input)
    "input 10 no input rate"
  expectUnknown (estimate noRates (usage 0 5)) (.missingRate .output)
    "output 5 no output rate"

  expectKnown (estimate inputRate (usage 10 0)) inputRate 10
    (basis 10 0 0 10 0 none) "input rate present output zero"
  expectKnown (estimate outputRate (usage 0 5)) outputRate 5
    (basis 0 0 0 0 5 none) "output rate present input zero"
  expectKnown (estimate cacheRate (usage 10 0 (.known 10))) cacheRate 50
    (basis 10 10 0 0 0 none) "cache covers input"

  IO.println "C7j: PASS"
