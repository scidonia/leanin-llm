import Llm.Error
import Llm.Usage

/-!
# `Llm.Pricing`

Versioned exact pricing over a caller-supplied rate table. Each tariff names its currency,
unit, single rounding rule and exact minor-unit rates; an estimate prices each disjoint
category once with natural-number arithmetic, records the exact counts it used, and reports an
explicit bounded reason rather than zero whenever a cost cannot be known.
-/

namespace Llm.Pricing

open Llm.Error
open Llm.Usage

private def isUpperAscii (c : Char) : Bool :=
  let n := c.toNat
  65 ≤ n && n ≤ 90

private def isValidCurrencyCode (value : String) : Bool :=
  let chars := value.toList
  chars.length == 3 && chars.all isUpperAscii

/-- A validated ISO-style uppercase three-letter currency code. -/
structure Currency where
  private code : String
deriving DecidableEq, Repr

namespace Currency

/-- Validate an uppercase three-letter ASCII currency code. -/
def ofString (value : String) : Except Error Currency :=
  if isValidCurrencyCode value then .ok { code := value }
  else .error { code := .invalidTariff, param := some "currency" }

/-- Render the currency code. -/
def render (currency : Currency) : String := currency.code

end Currency

/-- The token scale a rate is quoted per: one million tokens, one thousand tokens or a single
token. `scale` is the exact denominator applied to the minor-unit rate product. -/
inductive RateUnit where
  | perMillionTokens
  | perThousandTokens
  | perToken
deriving DecidableEq, Repr

/-- The exact denominator of a rate unit. -/
def RateUnit.scale : RateUnit → Nat
  | .perMillionTokens => 1000000
  | .perThousandTokens => 1000
  | .perToken => 1

/-- Exact rounding of a non-negative rational `numerator / denominator` (denominator positive). -/
inductive Rounding where
  | floor
  | ceil
  | halfUp
deriving DecidableEq, Repr

private def roundAmount (rounding : Rounding) (numerator denominator : Nat) : Nat :=
  match rounding with
  | .floor => numerator / denominator
  | .ceil => (numerator + denominator - 1) / denominator
  | .halfUp => (2 * numerator + denominator) / (2 * denominator)

/-- A priced usage category. Cache read/write categories are disjoint subsets of input;
reasoning is nested in output unless a tariff declares separate reasoning. -/
inductive Category where
  | input
  | output
  | cacheRead
  | cacheWrite
  | reasoning
deriving DecidableEq, Repr

/-- A versioned tariff. Each rate is exact minor currency units per `unit.scale` tokens.
When `outputIncludesReasoning` is true, reasoning is informational and must not carry a
separate rate; when false, reasoning is priced additively. -/
structure RateTable where
  version : String
  currency : Currency
  unit : RateUnit
  rounding : Rounding
  input : Option Nat
  output : Option Nat
  cacheRead : Option Nat
  cacheWrite : Option Nat
  reasoning : Option Nat
  outputIncludesReasoning : Bool := true
deriving DecidableEq, Repr

namespace RateTable

/-- Validate a rate table: non-empty version, valid currency, and no separate reasoning rate
when reasoning is already included in output. -/
def validate (table : RateTable) : Except Error Unit :=
  if table.version.isEmpty then
    .error { code := .invalidTariff, param := some "version" }
  else if !isValidCurrencyCode table.currency.code then
    .error { code := .invalidTariff, param := some "currency" }
  else if table.outputIncludesReasoning && table.reasoning.isSome then
    .error { code := .invalidTariff, param := some "reasoning" }
  else .ok ()

end RateTable

/-- Why an estimate is unknown. Every reason is bounded and names the category when a category
is responsible. -/
inductive CostUnknownReason where
  | usageUnknown
  | usagePartial
  | missingRequiredCount (category : Category)
  | missingRate (category : Category)
  | inconsistentUsage
  | invalidTariff
deriving DecidableEq, Repr

/-- The exact counts an estimate used, reproducible from the table version together with the
basis. `inputTotal` is the reported input count; `uncachedInput` is `inputTotal - cacheRead -
cacheWrite`, the only input portion priced at the input rate. -/
structure PriceBasis where
  inputTotal : Nat
  cacheRead : Nat
  cacheWrite : Nat
  uncachedInput : Nat
  output : Nat
  reasoning : Option Nat
deriving DecidableEq, Repr

/-- A priced estimate: either an exact minor-unit amount with the tariff's currency, version,
unit, rounding and exact basis, or an explicit unknown reason. -/
inductive PriceEstimate where
  | known (amountMinor : Nat) (currency : Currency) (tableVersion : String)
      (unit : RateUnit) (rounding : Rounding) (basis : PriceBasis)
  | unknown (reason : CostUnknownReason)
deriving DecidableEq, Repr

private def resolveCategoryCount (category : Category) (count : Count) (rate : Option Nat) :
    Except CostUnknownReason Nat :=
  match rate, count with
  | some _, .missing => .error (.missingRequiredCount category)
  | some _, .known value => .ok value
  | none, .known value =>
      if value > 0 then .error (.missingRate category) else .ok 0
  | none, .missing => .ok 0

private def optionalRate (rate : Option Nat) (count : Nat) (category : Category) :
    Except CostUnknownReason Nat :=
  if count > 0 then
    match rate with
    | some value => .ok value
    | none => .error (.missingRate category)
  else .ok 0

/-- Estimate the cost of an observed usage report under a versioned rate table. All arithmetic
is exact natural-number arithmetic; rounding is applied once to the summed numerator over the
single unit denominator. -/
def estimate (table : RateTable) (usage : UsageReport) : PriceEstimate :=
  match table.validate with
  | .error _ => .unknown .invalidTariff
  | .ok () =>
      match usage.availability with
      | .unknown => .unknown .usageUnknown
      | .partial => .unknown .usagePartial
      | .complete =>
          match usage.input, usage.output with
          | .missing, _ => .unknown (.missingRequiredCount .input)
          | _, .missing => .unknown (.missingRequiredCount .output)
          | .known input, .known output =>
              match resolveCategoryCount .cacheRead usage.cacheRead table.cacheRead with
              | .error reason => .unknown reason
              | .ok cacheRead =>
                  match resolveCategoryCount .cacheWrite usage.cacheWrite table.cacheWrite with
                  | .error reason => .unknown reason
                  | .ok cacheWrite =>
                      if cacheRead > input || cacheWrite > input
                          || cacheRead + cacheWrite > input then
                        .unknown .inconsistentUsage
                      else
                        let uncachedInput := input - cacheRead - cacheWrite
                        let reasoningResult : Except CostUnknownReason Nat :=
                          if table.outputIncludesReasoning then .ok 0
                          else resolveCategoryCount .reasoning usage.reasoning table.reasoning
                        match reasoningResult with
                        | .error reason => .unknown reason
                        | .ok reasoningPriced =>
                            match optionalRate table.input uncachedInput .input with
                            | .error reason => .unknown reason
                            | .ok inputRate =>
                                match optionalRate table.output output .output with
                                | .error reason => .unknown reason
                                | .ok outputRate =>
                                    let numerator :=
                                      uncachedInput * inputRate
                                        + cacheRead * table.cacheRead.getD 0
                                        + cacheWrite * table.cacheWrite.getD 0
                                        + output * outputRate
                                        + reasoningPriced * table.reasoning.getD 0
                                    let denominator := table.unit.scale
                                    let amountMinor :=
                                      roundAmount table.rounding numerator denominator
                                    let basis : PriceBasis := {
                                      inputTotal := input
                                      cacheRead := cacheRead
                                      cacheWrite := cacheWrite
                                      uncachedInput := uncachedInput
                                      output := output
                                      reasoning :=
                                        match usage.reasoning with
                                        | .known value => some value
                                        | .missing => none
                                    }
                                    .known amountMinor table.currency table.version table.unit
                                      table.rounding basis

end Llm.Pricing
