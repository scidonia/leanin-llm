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

def roundedByFormula (rounding : Rounding) (n d : Nat) : Nat :=
  match rounding with
  | .floor => n / d
  | .ceil => (n + d - 1) / d
  | .halfUp => (2 * n + d) / (2 * d)

def basis (inputTotal cacheRead cacheWrite uncachedInput output : Nat)
    (reasoning : Option Nat) : PriceBasis :=
  { inputTotal := inputTotal, cacheRead := cacheRead, cacheWrite := cacheWrite,
    uncachedInput := uncachedInput, output := output, reasoning := reasoning }

def expectKnown (est : PriceEstimate) (amount : Nat) (currency : Currency)
    (version : String) (unit : RateUnit) (rounding : Rounding) (b : PriceBasis)
    (label : String) : IO Unit := do
  match est with
  | .known a c v u r b' =>
      ensure (a == amount) s!"{label}: amountMinor {a} != {amount}"
      ensure (c == currency) s!"{label}: currency mismatch"
      ensure (v == version) s!"{label}: tableVersion {v} != {version}"
      ensure (u == unit) s!"{label}: unit mismatch"
      ensure (r == rounding) s!"{label}: rounding mismatch"
      ensure (b' == b) s!"{label}: basis {repr b'} != {repr b}"
  | .unknown reason =>
      throw <| IO.userError s!"{label}: expected known {amount}, got unknown {repr reason}"

def table (cur : Currency) (version : String) (unit : RateUnit) (rounding : Rounding)
    (inp out : Option Nat) : RateTable :=
  { version := version, currency := cur, unit := unit, rounding := rounding,
    input := inp, output := out, cacheRead := none, cacheWrite := none,
    reasoning := none, outputIncludesReasoning := true }

def usageCounts (inp out : Nat) : UsageReport :=
  { availability := .complete, input := .known inp, output := .known out,
    totalReported := .missing, cacheRead := .missing, cacheWrite := .missing,
    reasoning := .missing, nativeExtras := [] }

def checkSingle (cur : Currency) (rate : Nat) (rounding : Rounding)
    (expected : Nat) (label : String) : IO Unit := do
  let t := table cur "v-b-single" .perMillionTokens rounding (some rate) none
  let u := usageCounts 1 0
  expectKnown (estimate t u) expected cur t.version t.unit t.rounding
    (basis 1 0 0 1 0 none) label
  let n := 1 * rate
  let d := 1_000_000
  ensure (expected == roundedByFormula rounding n d)
    s!"{label}: expected {expected} != formula {roundedByFormula rounding n d}"

def checkSum (cur : Currency) (inpRate outRate : Nat) (rounding : Rounding)
    (expected : Nat) (label : String) : IO Unit := do
  let t := table cur "v-b-sum" .perThousandTokens rounding (some inpRate) (some outRate)
  let u := usageCounts 1 1
  expectKnown (estimate t u) expected cur t.version t.unit t.rounding
    (basis 1 0 0 1 1 none) label
  let n := 1 * inpRate + 1 * outRate
  let d := 1_000
  ensure (expected == roundedByFormula rounding n d)
    s!"{label}: expected {expected} != formula {roundedByFormula rounding n d}"

def main : IO Unit := do
  let usd ← currencyOk "USD"

  checkSingle usd 1000000 .floor 1 "rate 1000000 floor"
  checkSingle usd 1000000 .ceil 1 "rate 1000000 ceil"
  checkSingle usd 1000000 .halfUp 1 "rate 1000000 halfUp"

  checkSingle usd 1499999 .floor 1 "rate 1499999 floor"
  checkSingle usd 1499999 .ceil 2 "rate 1499999 ceil"
  checkSingle usd 1499999 .halfUp 1 "rate 1499999 halfUp"

  checkSingle usd 1500000 .floor 1 "rate 1500000 floor"
  checkSingle usd 1500000 .ceil 2 "rate 1500000 ceil"
  checkSingle usd 1500000 .halfUp 2 "rate 1500000 halfUp"

  checkSingle usd 1500001 .floor 1 "rate 1500001 floor"
  checkSingle usd 1500001 .ceil 2 "rate 1500001 ceil"
  checkSingle usd 1500001 .halfUp 2 "rate 1500001 halfUp"

  checkSingle usd 1 .floor 0 "rate 1 floor"
  checkSingle usd 1 .ceil 1 "rate 1 ceil"
  checkSingle usd 1 .halfUp 0 "rate 1 halfUp"

  checkSum usd 300 300 .floor 0 "sum 300/300 floor"
  checkSum usd 300 300 .ceil 1 "sum 300/300 ceil"
  checkSum usd 300 300 .halfUp 1 "sum 300/300 halfUp"

  checkSum usd 500 500 .floor 1 "sum 500/500 floor"

  checkSum usd 1 1 .ceil 1 "sum 1/1 ceil"

  IO.println "C7b: PASS"
