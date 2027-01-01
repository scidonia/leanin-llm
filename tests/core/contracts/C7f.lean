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

def table (cur : Currency) (version : String) (inp out cr cw : Option Nat) : RateTable :=
  { version := version, currency := cur, unit := .perToken, rounding := .floor,
    input := inp, output := out, cacheRead := cr, cacheWrite := cw,
    reasoning := none, outputIncludesReasoning := true }

def usage (inp out : Nat) (cr cw : Count) : UsageReport :=
  { availability := .complete, input := .known inp, output := .known out,
    totalReported := .missing, cacheRead := cr, cacheWrite := cw,
    reasoning := .missing, nativeExtras := [] }

def main : IO Unit := do
  let usd ← currencyOk "USD"
  let disjoint := table usd "v-disjoint" (some 10) (some 40) (some 20) (some 30)
  let readOnly := table usd "v-f-read" (some 1) (some 1) (some 1) none
  let writeOnly := table usd "v-f-write" (some 1) (some 1) none (some 1)
  let unitBoth := table usd "v-f-unit" (some 1) (some 1) (some 1) (some 1)

  expectUnknown (estimate readOnly (usage 10 0 (.known 11) .missing))
    .inconsistentUsage "read 11 over input 10"
  expectUnknown (estimate writeOnly (usage 10 0 .missing (.known 11)))
    .inconsistentUsage "write 11 over input 10"
  expectUnknown (estimate disjoint (usage 10 0 (.known 6) (.known 5)))
    .inconsistentUsage "read 6 plus write 5 over input 10"

  expectKnown (estimate unitBoth (usage 10 0 (.known 6) (.known 4))) unitBoth 10
    (basis 10 6 4 0 0 none) "read 6 plus write 4"
  ensure (6 + 4 <= 10) s!"disjoint counts sanity"

  expectKnown (estimate disjoint (usage 10 2 (.known 4) (.known 3))) disjoint 280
    (basis 10 4 3 3 2 none) "mixed disjoint pricing"
  ensure (280 == 3*10 + 4*20 + 3*30 + 2*40) s!"disjoint amount formula"
  ensure (280 != 10*10 + 4*20 + 3*30 + 2*40) s!"double-counted amount differs"

  IO.println "C7f: PASS"
