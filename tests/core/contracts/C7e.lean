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

def table (cur : Currency) (version : String) (cacheRead cacheWrite : Option Nat) : RateTable :=
  { version := version, currency := cur, unit := .perToken, rounding := .floor,
    input := some 1, output := none, cacheRead := cacheRead, cacheWrite := cacheWrite,
    reasoning := none, outputIncludesReasoning := true }

def usageOver10 (cacheRead cacheWrite : Count) : UsageReport :=
  { availability := .complete, input := .known 10, output := .known 0,
    totalReported := .missing, cacheRead := cacheRead, cacheWrite := cacheWrite,
    reasoning := .missing, nativeExtras := [] }

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let tRead := table usd "v-e-read" (some 5) none
  let tWrite := table usd "v-e-write" none (some 5)
  let tNone := table usd "v-e-none" none none
  let tBoth := table usd "v-e-both" (some 99) (some 99)

  expectUnknown (estimate tRead (usageOver10 .missing .missing))
    (.missingRequiredCount .cacheRead) "configured read rate missing count"
  expectUnknown (estimate tWrite (usageOver10 .missing .missing))
    (.missingRequiredCount .cacheWrite) "configured write rate missing count"

  expectUnknown (estimate tNone (usageOver10 (.known 2) .missing))
    (.missingRate .cacheRead) "positive read count no rate"
  expectUnknown (estimate tNone (usageOver10 .missing (.known 2)))
    (.missingRate .cacheWrite) "positive write count no rate"

  let knownBasis := basis 10 0 0 10 0 none
  expectKnown (estimate tNone (usageOver10 .missing .missing)) tNone 10 knownBasis
    "no rates missing/missing"
  expectKnown (estimate tNone (usageOver10 (.known 0) .missing)) tNone 10 knownBasis
    "no rates known0/missing"
  expectKnown (estimate tNone (usageOver10 .missing (.known 0))) tNone 10 knownBasis
    "no rates missing/known0"
  expectKnown (estimate tNone (usageOver10 (.known 0) (.known 0))) tNone 10 knownBasis
    "no rates known0/known0"

  expectKnown (estimate tBoth (usageOver10 (.known 0) (.known 0))) tBoth 10 knownBasis
    "rates 99 with zero counts"

  expectKnown (estimate tRead (usageOver10 (.known 2) .missing)) tRead 18
    (basis 10 2 0 8 0 none) "read rate 5 with count 2"

  IO.println "C7e: PASS"
