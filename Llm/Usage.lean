/-!
# `Llm.Usage`

Provider-neutral usage facts. Missing and known-zero counts are distinct, reported totals are
kept separate from the derived input-plus-output total, and nested cache/reasoning categories
are stored alongside the input/output counts and never added into them.
-/

namespace Llm.Usage

/-- A usage count: absent from the provider response (`missing`) or a genuine reported natural
number (`known`), where `known 0` is a real zero distinct from `missing`. -/
inductive Count where
  | missing
  | known (value : Nat)
deriving DecidableEq, Repr

/-- Whether the usage snapshot is absent, partially observed or terminal and complete. -/
inductive UsageAvailability where
  | unknown
  | «partial»
  | complete
deriving DecidableEq, Repr

/-- Usage facts of an observed exchange. Nested categories (`cacheRead`, `cacheWrite`,
`reasoning`) are stored separately and never summed into `input` or `output`; `totalReported`
is the provider's reported total, if any. -/
structure UsageReport where
  availability : UsageAvailability := .unknown
  input : Count := .missing
  output : Count := .missing
  totalReported : Count := .missing
  cacheRead : Count := .missing
  cacheWrite : Count := .missing
  reasoning : Count := .missing
  nativeExtras : List (String × Nat) := []
deriving DecidableEq, Repr

/-- An empty usage report: every count missing and availability unknown. -/
def UsageReport.empty : UsageReport := {}

/-- The derived total of input plus output, known only when both are known. It never replaces
the provider's reported total. -/
def UsageReport.derivedTotal (report : UsageReport) : Count :=
  match report.input, report.output with
  | .known input, .known output => .known (input + output)
  | _, _ => .missing

end Llm.Usage
