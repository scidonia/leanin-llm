import Llm

open Llm.Error
open Llm.Usage
open Llm.Pricing

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def reqCurrency (code : String) : IO Currency := do
  match Currency.ofString code with
  | .ok currency => pure currency
  | .error e => throw <| IO.userError s!"currency {code}: rejected as {e.code.wireName}"

def expectCurrencyRejected (name : String) (code : String) : IO Unit := do
  match Currency.ofString code with
  | .ok _ => throw <| IO.userError s!"{name}: expected rejection, got ok"
  | .error e =>
      ensure (e.code == .invalidTariff)
        s!"{name}: expected invalidTariff, got {e.code.wireName}"
      ensure (e.param == some "currency")
        s!"{name}: expected param currency, got {repr e.param}"

def expectUnknown (name : String) (est : PriceEstimate) (reason : CostUnknownReason) : IO Unit := do
  match est with
  | .known amountMinor _ _ _ _ _ =>
      throw <| IO.userError s!"{name}: expected unknown, got known {amountMinor}"
  | .unknown actual =>
      ensure (actual == reason)
        s!"{name}: expected {repr reason}, got {repr actual}"

def expectKnown (name : String) (est : PriceEstimate) (amount : Nat)
    (currency : Currency) (version : String) (unit : RateUnit) (rounding : Rounding)
    (basis : PriceBasis) : IO Unit := do
  match est with
  | .unknown reason =>
      throw <| IO.userError s!"{name}: expected known {amount}, got unknown {repr reason}"
  | .known actualAmount actualCurrency actualVersion actualUnit actualRounding actualBasis =>
      ensure (actualAmount == amount)
        s!"{name}: amount expected {amount}, got {actualAmount}"
      ensure (actualCurrency == currency) s!"{name}: currency mismatch"
      ensure (actualVersion == version)
        s!"{name}: version expected {version}, got {actualVersion}"
      ensure (actualUnit == unit) s!"{name}: unit mismatch"
      ensure (actualRounding == rounding) s!"{name}: rounding mismatch"
      ensure (actualBasis == basis)
        s!"{name}: basis mismatch got {repr actualBasis}"

def mkTable (version : String) (currency : Currency) (unit : RateUnit) (rounding : Rounding)
    (input output cacheRead cacheWrite reasoning : Option Nat)
    (outputIncludesReasoning : Bool := true) : RateTable :=
  { version := version, currency := currency, unit := unit, rounding := rounding,
    input := input, output := output, cacheRead := cacheRead, cacheWrite := cacheWrite,
    reasoning := reasoning, outputIncludesReasoning := outputIncludesReasoning }

def mkUsage (availability : UsageAvailability) (input output : Count)
    (cacheRead : Count := .missing) (cacheWrite : Count := .missing)
    (reasoning : Count := .missing) (totalReported : Count := .missing)
    (nativeExtras : List (String × Nat) := []) : UsageReport :=
  { availability := availability, input := input, output := output,
    totalReported := totalReported, cacheRead := cacheRead, cacheWrite := cacheWrite,
    reasoning := reasoning, nativeExtras := nativeExtras }

def mkBasis (inputTotal cacheRead cacheWrite uncachedInput output : Nat)
    (reasoning : Option Nat := none) : PriceBasis :=
  { inputTotal := inputTotal, cacheRead := cacheRead, cacheWrite := cacheWrite,
    uncachedInput := uncachedInput, output := output, reasoning := reasoning }

def main : IO Unit := do
  -- Currency validation, equality and render.
  let usd ← reqCurrency "USD"
  let usdAgain ← reqCurrency "USD"
  let eur ← reqCurrency "EUR"
  ensure (usd == usdAgain) "currency equality"
  ensure (usd != eur) "currency inequality"
  ensure (usd.render == "USD") "currency render USD"
  ensure (eur.render == "EUR") "currency render EUR"
  for bad in ["usd", "Usd", "US", "USDT", "", "U5D", "US ", "ÜSD"] do
    expectCurrencyRejected ("currency " ++ bad) bad

  -- Rate unit scales.
  ensure (RateUnit.scale .perMillionTokens == 1000000) "scale per million"
  ensure (RateUnit.scale .perThousandTokens == 1000) "scale per thousand"
  ensure (RateUnit.scale .perToken == 1) "scale per token"

  -- Exact formula boundaries for each rounding mode (numerator per million minor units).
  let million := RateUnit.perMillionTokens
  let inputOne := mkUsage .complete (.known 1) (.known 0)
  let inputOnly (rounding : Rounding) (rate : Nat) : PriceEstimate :=
    estimate (mkTable "v-round" usd million rounding (some rate) none none none none) inputOne
  let basisOne := mkBasis 1 0 0 1 0
  for rate in [1000000, 1499999, 1500000, 1500001, 1] do
    let floorEst := inputOnly .floor rate
    let ceilEst := inputOnly .ceil rate
    let halfEst := inputOnly .halfUp rate
    match rate with
    | 1000000 =>
        expectKnown "floor exact" floorEst 1 usd "v-round" million .floor basisOne
        expectKnown "ceil exact" ceilEst 1 usd "v-round" million .ceil basisOne
        expectKnown "halfUp exact" halfEst 1 usd "v-round" million .halfUp basisOne
    | 1499999 =>
        expectKnown "floor below tie" floorEst 1 usd "v-round" million .floor basisOne
        expectKnown "ceil below tie" ceilEst 2 usd "v-round" million .ceil basisOne
        expectKnown "halfUp below tie" halfEst 1 usd "v-round" million .halfUp basisOne
    | 1500000 =>
        expectKnown "floor tie" floorEst 1 usd "v-round" million .floor basisOne
        expectKnown "ceil tie" ceilEst 2 usd "v-round" million .ceil basisOne
        expectKnown "halfUp tie" halfEst 2 usd "v-round" million .halfUp basisOne
    | 1500001 =>
        expectKnown "floor above tie" floorEst 1 usd "v-round" million .floor basisOne
        expectKnown "ceil above tie" ceilEst 2 usd "v-round" million .ceil basisOne
        expectKnown "halfUp above tie" halfEst 2 usd "v-round" million .halfUp basisOne
    | _ =>
        expectKnown "floor tiny" floorEst 0 usd "v-round" million .floor basisOne
        expectKnown "ceil tiny" ceilEst 1 usd "v-round" million .ceil basisOne
        expectKnown "halfUp tiny" halfEst 0 usd "v-round" million .halfUp basisOne

  -- Per-thousand and per-token units with metadata recorded in the estimate.
  let finiteUse := mkUsage .complete (.known 1000) (.known 2000)
  expectKnown "per thousand"
    (estimate (mkTable "v-unit" eur .perThousandTokens .floor
      (some 3) (some 4) none none none) finiteUse)
    11 eur "v-unit" .perThousandTokens .floor (mkBasis 1000 0 0 1000 2000)
  let tokenUse := mkUsage .complete (.known 5) (.known 2)
  expectKnown "per token"
    (estimate (mkTable "v-token" usd .perToken .ceil
      (some 7) (some 3) none none none) tokenUse)
    41 usd "v-token" .perToken .ceil (mkBasis 5 0 0 5 2)
  let metaUse := mkUsage .complete (.known 1000) (.known 1)
  expectKnown "metadata recorded"
    (estimate (mkTable "v-meta-1" eur .perThousandTokens .ceil
      (some 1) (some 1) none none none) metaUse)
    2 eur "v-meta-1" .perThousandTokens .ceil (mkBasis 1000 0 0 1000 1)

  -- Rounding is applied once at the end, not per category.
  let oneEach := mkUsage .complete (.known 1) (.known 1)
  expectKnown "ceil once at end"
    (estimate (mkTable "v-once" usd .perThousandTokens .ceil
      (some 1) (some 1) none none none) oneEach)
    1 usd "v-once" .perThousandTokens .ceil (mkBasis 1 0 0 1 1)
  expectKnown "halfUp once at end"
    (estimate (mkTable "v-once" usd .perThousandTokens .halfUp
      (some 1) (some 1) none none none) oneEach)
    0 usd "v-once" .perThousandTokens .halfUp (mkBasis 1 0 0 1 1)
  expectKnown "floor once at end"
    (estimate (mkTable "v-once" usd .perThousandTokens .floor
      (some 500) (some 500) none none none) oneEach)
    1 usd "v-once" .perThousandTokens .floor (mkBasis 1 0 0 1 1)

  -- Missing and zero rates: a zero or missing count never requires a rate.
  let zeroUse := mkUsage .complete (.known 0) (.known 0)
  expectKnown "zero counts without rates"
    (estimate (mkTable "v-zero" usd .perToken .floor none none none none none) zeroUse)
    0 usd "v-zero" .perToken .floor (mkBasis 0 0 0 0 0)
  expectUnknown "missing input rate"
    (estimate (mkTable "v-zero" usd .perToken .floor none none none none none)
      (mkUsage .complete (.known 10) (.known 0)))
    (.missingRate .input)
  expectUnknown "missing output rate"
    (estimate (mkTable "v-zero" usd .perToken .floor none none none none none)
      (mkUsage .complete (.known 0) (.known 5)))
    (.missingRate .output)
  let fullyCached := mkUsage .complete (.known 10) (.known 0) (cacheRead := .known 10)
  expectKnown "input rate not required when uncached input is zero"
    (estimate (mkTable "v-cache" usd .perToken .floor
      none none (some 5) none none) fullyCached)
    50 usd "v-cache" .perToken .floor (mkBasis 10 10 0 0 0)
  let cacheZeroRate := mkUsage .complete (.known 10) (.known 0)
    (cacheRead := .known 0) (cacheWrite := .known 0)
  expectKnown "zero cache counts without rates"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none none none none) cacheZeroRate)
    10 usd "v-cache" .perToken .floor (mkBasis 10 0 0 10 0)
  let cacheMissingNoRate := mkUsage .complete (.known 10) (.known 0)
  expectKnown "missing cache count without rate"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none none none none) cacheMissingNoRate)
    10 usd "v-cache" .perToken .floor (mkBasis 10 0 0 10 0)
  expectKnown "zero cache count with rate"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none (some 99) (some 99) none) cacheZeroRate)
    10 usd "v-cache" .perToken .floor (mkBasis 10 0 0 10 0)
  expectUnknown "positive cache read without rate"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none none none none)
      (mkUsage .complete (.known 10) (.known 0) (cacheRead := .known 2)))
    (.missingRate .cacheRead)
  expectUnknown "positive cache write without rate"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none none none none)
      (mkUsage .complete (.known 10) (.known 0) (cacheWrite := .known 2)))
    (.missingRate .cacheWrite)
  expectUnknown "missing cache read count with rate"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none (some 5) none none)
      (mkUsage .complete (.known 10) (.known 0)))
    (.missingRequiredCount .cacheRead)
  expectUnknown "missing cache write count with rate"
    (estimate (mkTable "v-cache" usd .perToken .floor
      (some 1) none none (some 5) none)
      (mkUsage .complete (.known 10) (.known 0)))
    (.missingRequiredCount .cacheWrite)

  -- Usage availability and required input/output counts.
  expectUnknown "empty usage"
    (estimate (mkTable "v-use" usd .perToken .floor (some 1) (some 1) none none none)
      UsageReport.empty)
    .usageUnknown
  expectUnknown "unknown usage availability"
    (estimate (mkTable "v-use" usd .perToken .floor (some 1) (some 1) none none none)
      (mkUsage .unknown (.known 1) (.known 1)))
    .usageUnknown
  expectUnknown "partial usage availability"
    (estimate (mkTable "v-use" usd .perToken .floor (some 1) (some 1) none none none)
      (mkUsage .partial (.known 1) (.known 1)))
    .usagePartial
  expectUnknown "missing input count"
    (estimate (mkTable "v-use" usd .perToken .floor (some 1) (some 1) none none none)
      (mkUsage .complete .missing (.known 1)))
    (.missingRequiredCount .input)
  expectUnknown "missing output count"
    (estimate (mkTable "v-use" usd .perToken .floor (some 1) (some 1) none none none)
      (mkUsage .complete (.known 1) .missing))
    (.missingRequiredCount .output)
  expectUnknown "missing both counts reports input"
    (estimate (mkTable "v-use" usd .perToken .floor (some 1) (some 1) none none none)
      (mkUsage .complete .missing .missing))
    (.missingRequiredCount .input)

  -- Cache disjointness and inconsistency checks.
  let cacheReadTable := mkTable "v-disjoint" usd .perToken .floor
    (some 1) (some 1) (some 1) none none
  let cacheWriteTable := mkTable "v-disjoint" usd .perToken .floor
    (some 1) (some 1) none (some 1) none
  let cacheTable := mkTable "v-disjoint" usd .perToken .floor
    (some 1) (some 1) (some 1) (some 1) none
  expectUnknown "cache read exceeds input"
    (estimate cacheReadTable
      (mkUsage .complete (.known 10) (.known 0) (cacheRead := .known 11)))
    .inconsistentUsage
  expectUnknown "cache write exceeds input"
    (estimate cacheWriteTable
      (mkUsage .complete (.known 10) (.known 0) (cacheWrite := .known 11)))
    .inconsistentUsage
  expectUnknown "cache sum exceeds input"
    (estimate cacheTable
      (mkUsage .complete (.known 10) (.known 0)
        (cacheRead := .known 6) (cacheWrite := .known 5)))
    .inconsistentUsage
  expectKnown "cache sum equals input"
    (estimate cacheTable
      (mkUsage .complete (.known 10) (.known 0)
        (cacheRead := .known 6) (cacheWrite := .known 4)))
    10 usd "v-disjoint" .perToken .floor (mkBasis 10 6 4 0 0)
  let disjointTable := mkTable "v-disjoint" usd .perToken .floor
    (some 10) (some 40) (some 20) (some 30) none
  let disjointUse := mkUsage .complete (.known 10) (.known 2)
    (cacheRead := .known 4) (cacheWrite := .known 3)
  expectKnown "each disjoint category priced once"
    (estimate disjointTable disjointUse)
    280 usd "v-disjoint" .perToken .floor (mkBasis 10 4 3 3 2)

  -- Reasoning nested in output versus priced separately.
  let nestedTable := mkTable "v-reason" usd .perToken .floor
    (some 10) (some 20) none none none true
  let reasoningUse := mkUsage .complete (.known 1) (.known 2) (reasoning := .known 5)
  expectKnown "nested reasoning informational only"
    (estimate nestedTable reasoningUse)
    50 usd "v-reason" .perToken .floor (mkBasis 1 0 0 1 2 (some 5))
  expectKnown "nested missing reasoning tolerated"
    (estimate nestedTable (mkUsage .complete (.known 1) (.known 2)))
    50 usd "v-reason" .perToken .floor (mkBasis 1 0 0 1 2)
  let nestedWithRate := mkTable "v-reason" usd .perToken .floor
    (some 10) (some 20) none none (some 100) true
  match RateTable.validate nestedWithRate with
  | .ok () => throw <| IO.userError "nested reasoning rate accepted"
  | .error e =>
      ensure (e.code == .invalidTariff) "nested reasoning rate code"
      ensure (e.param == some "reasoning") "nested reasoning rate param"
  expectUnknown "nested reasoning rate invalid tariff"
    (estimate nestedWithRate reasoningUse)
    .invalidTariff
  expectUnknown "nested reasoning rate invalid even with empty usage"
    (estimate nestedWithRate UsageReport.empty)
    .invalidTariff

  let separateNoRate := mkTable "v-reason" usd .perToken .floor
    (some 10) (some 20) none none none false
  expectUnknown "separate nonzero reasoning without rate"
    (estimate separateNoRate reasoningUse)
    (.missingRate .reasoning)
  expectKnown "separate zero reasoning without rate"
    (estimate separateNoRate
      (mkUsage .complete (.known 1) (.known 2) (reasoning := .known 0)))
    50 usd "v-reason" .perToken .floor (mkBasis 1 0 0 1 2 (some 0))
  expectKnown "separate missing reasoning without rate"
    (estimate separateNoRate (mkUsage .complete (.known 1) (.known 2)))
    50 usd "v-reason" .perToken .floor (mkBasis 1 0 0 1 2)

  let separateWithRate := mkTable "v-reason" usd .perToken .floor
    (some 10) (some 20) none none (some 100) false
  match RateTable.validate separateWithRate with
  | .ok () => pure ()
  | .error e => throw <| IO.userError s!"separate reasoning rate rejected: {e.code.wireName}"
  expectUnknown "separate missing reasoning with rate"
    (estimate separateWithRate (mkUsage .complete (.known 1) (.known 2)))
    (.missingRequiredCount .reasoning)
  expectKnown "separate zero reasoning with rate"
    (estimate separateWithRate
      (mkUsage .complete (.known 1) (.known 2) (reasoning := .known 0)))
    50 usd "v-reason" .perToken .floor (mkBasis 1 0 0 1 2 (some 0))
  expectKnown "separate reasoning priced additively"
    (estimate separateWithRate reasoningUse)
    550 usd "v-reason" .perToken .floor (mkBasis 1 0 0 1 2 (some 5))

  -- Missing optional fields unrelated to the tariff never invalidate.
  let optionalUse := mkUsage .complete (.known 3) (.known 4)
    (reasoning := .known 7) (totalReported := .known 999)
    (nativeExtras := [("prompt_cache_miss_tokens", 6)])
  let optionalTable := mkTable "v-opt" usd .perToken .floor
    (some 1) (some 2) none none none true
  expectKnown "missing optional fields tolerated"
    (estimate optionalTable optionalUse)
    11 usd "v-opt" .perToken .floor (mkBasis 3 0 0 3 4 (some 7))

  -- Tariff validation: empty version and default reasoning inclusion.
  let validTable := mkTable "v-valid" usd .perToken .floor
    (some 1) (some 1) none none none
  match RateTable.validate validTable with
  | .ok () => pure ()
  | .error e => throw <| IO.userError s!"valid table rejected: {e.code.wireName}"
  let emptyVersion := mkTable "" eur .perToken .ceil
    (some 1) (some 1) none none none
  match RateTable.validate emptyVersion with
  | .ok () => throw <| IO.userError "empty version accepted"
  | .error e =>
      ensure (e.code == .invalidTariff) "empty version code"
      ensure (e.param == some "version") "empty version param"
  expectUnknown "empty version estimate"
    (estimate emptyVersion (mkUsage .complete (.known 1) (.known 1)))
    .invalidTariff
  let defaulted : RateTable :=
    { version := "v-default", currency := usd, unit := .perToken, rounding := .floor,
      input := some 1, output := some 1, cacheRead := none, cacheWrite := none,
      reasoning := none }
  ensure defaulted.outputIncludesReasoning "outputIncludesReasoning defaults true"
  expectKnown "default inclusion table"
    (estimate defaulted (mkUsage .complete (.known 2) (.known 3)))
    5 usd "v-default" .perToken .floor (mkBasis 2 0 0 2 3)

  IO.println "pricing_check: PASS"
