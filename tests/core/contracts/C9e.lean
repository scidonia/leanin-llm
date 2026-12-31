import Llm

open Llm.Limits
open Llm.Usage

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def observeOne (bytes : ByteArray) : Llm.DeepSeek.ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk StreamLimits.default Llm.DeepSeek.observeStart bytes)

def checkUsageFacts (name : String) (usage : UsageReport)
    (availability : UsageAvailability)
    (input output totalReported cacheRead cacheWrite reasoning : Count)
    (nativeExtras : List (String × Nat)) (derivedTotal : Count) : IO Unit := do
  ensure (usage.availability == availability)
    s!"{name}: availability {repr usage.availability}, expected {repr availability}"
  ensure (usage.input == input)
    s!"{name}: input {repr usage.input}, expected {repr input}"
  ensure (usage.output == output)
    s!"{name}: output {repr usage.output}, expected {repr output}"
  ensure (usage.totalReported == totalReported)
    s!"{name}: totalReported {repr usage.totalReported}, expected {repr totalReported}"
  ensure (usage.cacheRead == cacheRead)
    s!"{name}: cacheRead {repr usage.cacheRead}, expected {repr cacheRead}"
  ensure (usage.cacheWrite == cacheWrite)
    s!"{name}: cacheWrite {repr usage.cacheWrite}, expected {repr cacheWrite}"
  ensure (usage.reasoning == reasoning)
    s!"{name}: reasoning {repr usage.reasoning}, expected {repr reasoning}"
  ensure (usage.nativeExtras == nativeExtras)
    s!"{name}: nativeExtras {repr usage.nativeExtras}, expected {repr nativeExtras}"
  ensure (usage.derivedTotal == derivedTotal)
    s!"{name}: derivedTotal {repr usage.derivedTotal}, expected {repr derivedTotal}"

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

def loadSnapshot (dir : System.FilePath) (name : String) : IO Llm.DeepSeek.ObserveSnapshot := do
  let bytes ← IO.FS.readBinFile (pathOf dir name)
  ensure (!bytes.isEmpty) s!"{name}: fixture is empty"
  pure (observeOne bytes)

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let responseDir := pathOf repoRoot "tests/fixtures/responses"

  let textDone ← loadSnapshot responseDir "text_done.sse"
  checkUsageFacts "text_done.sse" textDone.usage .complete (.known 10) (.known 5)
    (.known 15) .missing .missing .missing [] (.known 15)

  let toolDone ← loadSnapshot responseDir "tool_call_deltas.sse"
  checkUsageFacts "tool_call_deltas.sse" toolDone.usage .complete (.known 21) (.known 9)
    (.known 30) .missing .missing .missing [] (.known 30)

  let reasoningSnap ← loadSnapshot responseDir "reasoning.sse"
  checkUsageFacts "reasoning.sse" reasoningSnap.usage .complete (.known 18) (.known 12)
    (.known 30) .missing .missing (.known 8) [] (.known 30)
  ensure (reasoningSnap.usage.output == .known 12)
    "reasoning.sse: reasoning count added into output"

  let trailing ← loadSnapshot responseDir "trailing_usage.sse"
  checkUsageFacts "trailing_usage.sse" trailing.usage .complete (.known 14) (.known 6)
    (.known 20) .missing .missing .missing [] (.known 20)

  let cacheReasoning ← loadSnapshot responseDir "usage_cache_reasoning.sse"
  checkUsageFacts "usage_cache_reasoning.sse" cacheReasoning.usage .complete (.known 100)
    (.known 25) (.known 125) (.known 60) .missing (.known 7)
    [("prompt_cache_miss_tokens", 40)] (.known 125)
  ensure (cacheReasoning.usage.cacheRead == .known 60)
    "usage_cache_reasoning.sse: cacheRead not recorded"
  ensure (cacheReasoning.usage.input == .known 100)
    "usage_cache_reasoning.sse: nested cache count added into input"

  let missingUsage ← loadSnapshot responseDir "missing_usage_clean.sse"
  checkUsageFacts "missing_usage_clean.sse" missingUsage.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let zeros ← loadSnapshot responseDir "usage_zeros.sse"
  checkUsageFacts "usage_zeros.sse" zeros.usage .complete (.known 0) (.known 0)
    (.known 0) (.known 0) .missing (.known 0) [("prompt_cache_miss_tokens", 0)] (.known 0)
  ensure (zeros.usage.input != .missing && zeros.usage.output != .missing)
    "usage_zeros.sse: explicit zero treated as missing"

  let repeated ← loadSnapshot responseDir "repeated_usage.sse"
  checkUsageFacts "repeated_usage.sse" repeated.usage .complete (.known 20) .missing
    (.known 27) .missing .missing .missing [] .missing
  ensure (repeated.usage.input == .known 20)
    "repeated_usage.sse: cumulative input summed instead of replaced"
  ensure (repeated.usage.totalReported == .known 27)
    "repeated_usage.sse: cumulative total summed instead of replaced"

  let truncated ← loadSnapshot responseDir "truncated_no_done.sse"
  checkUsageFacts "truncated_no_done.sse" truncated.usage .partial (.known 7) (.known 3)
    (.known 10) .missing .missing .missing [] (.known 10)

  let providerError ← loadSnapshot responseDir "provider_error.sse"
  checkUsageFacts "provider_error.sse" providerError.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let malformed ← loadSnapshot responseDir "malformed_event.sse"
  checkUsageFacts "malformed_event.sse" malformed.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let splitUtf8 ← loadSnapshot responseDir "split_utf8.sse"
  checkUsageFacts "split_utf8.sse" splitUtf8.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let splitCr ← loadSnapshot responseDir "split_cr.sse"
  checkUsageFacts "split_cr.sse" splitCr.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let splitLf ← loadSnapshot responseDir "split_lf.sse"
  checkUsageFacts "split_lf.sse" splitLf.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let splitCrlf ← loadSnapshot responseDir "split_crlf.sse"
  checkUsageFacts "split_crlf.sse" splitCrlf.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let comments ← loadSnapshot responseDir "comments.sse"
  checkUsageFacts "comments.sse" comments.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let multiData ← loadSnapshot responseDir "multi_data.sse"
  checkUsageFacts "multi_data.sse" multiData.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let emptyRecords ← loadSnapshot responseDir "empty_records.sse"
  checkUsageFacts "empty_records.sse" emptyRecords.usage .unknown .missing .missing
    .missing .missing .missing .missing [] .missing

  let snaps : List Llm.DeepSeek.ObserveSnapshot := [
    textDone, toolDone, reasoningSnap, trailing, cacheReasoning, missingUsage, zeros,
    repeated, truncated, providerError, malformed, splitUtf8, splitCr, splitLf,
    splitCrlf, comments, multiData, emptyRecords
  ]
  ensure (snaps.any (fun snap => snap.usage.availability == .complete))
    "corpus: no complete usage report"
  ensure (snaps.any (fun snap => snap.usage.availability == .unknown))
    "corpus: no unknown usage report"
  ensure (snaps.any (fun snap => snap.usage.availability == .partial))
    "corpus: no partial usage report"
  ensure (snaps.any (fun snap => snap.trailingUsage))
    "corpus: no trailing-usage stream"
  ensure (snaps.any (fun snap => !snap.trailingUsage))
    "corpus: no non-trailing-usage stream"
  ensure (snaps.any (fun snap => snap.sawErrorEvent))
    "corpus: no provider-error event"
  ensure (snaps.any (fun snap => snap.invalidEventCount > 0))
    "corpus: no malformed event"
  ensure (snaps.any (fun snap => !snap.done))
    "corpus: no non-[DONE] stream"
  ensure (snaps.any (fun snap => snap.usage.input == .known 0 && snap.usage.output == .known 0))
    "corpus: no explicit-zero usage case"
  ensure (snaps.any (fun snap =>
      snap.usage.input == .known 20 && snap.usage.totalReported == .known 27
        && snap.usage.output == .missing))
    "corpus: no repeated-cumulative usage case"

  IO.println "C9e: PASS"
