import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def mkInput (provider : ProviderId) (operation : Operation) (body : String)
    (nativeHeaders : List (String × String) := []) : RequestInput :=
  { provider := provider, operation := operation, body := body.toUTF8,
    nativeHeaders := nativeHeaders }

def expectRefusal (name : String) {α : Type} (res : Except Error α)
    (code : ErrorCode) (param : Option String) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError s!"{name}: expected {code.wireName} param {repr param}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def main : IO Unit := do
  let other ←
    match ProviderId.ofString "other" with
    | .ok p => pure p
    | .error e =>
        throw <| IO.userError
          s!"provider fixture: ofString \"other\" failed with {e.code.wireName}"
  let minimal := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let minimalBytes := minimal.toUTF8.size
  let limits5 : RequestLimits := { RequestLimits.default with maxBodyBytes := 5 }
  let limitsExact : RequestLimits :=
    { RequestLimits.default with maxBodyBytes := minimalBytes }
  let limitsShort : RequestLimits :=
    { RequestLimits.default with maxBodyBytes := minimalBytes - 1 }

  expectRefusal "unknown provider"
    (Request.admit RequestLimits.default (mkInput other .chatCompletions minimal))
    .unsupportedParameter (some "provider")

  for op in [Operation.responses, Operation.messages] do
    expectRefusal s!"unsupported operation {repr op}"
      (Request.admit RequestLimits.default (mkInput ProviderId.deepSeek op minimal))
      .unsupportedParameter (some "operation")

  expectRefusal "non-empty native headers"
    (Request.admit RequestLimits.default
      (mkInput ProviderId.deepSeek .chatCompletions minimal
        [("x-synthetic", "value")]))
    .unsupportedHeader none

  expectRefusal "over-limit invalid body refused before parse"
    (Request.admit limits5 (mkInput ProviderId.deepSeek .chatCompletions "not json"))
    .requestTooLarge none

  match Request.admit limitsExact (mkInput ProviderId.deepSeek .chatCompletions minimal) with
  | .ok _ => pure ()
  | .error e =>
      throw <| IO.userError
        s!"minimal body refused at exact byte limit {minimalBytes}: {e.code.wireName}"

  expectRefusal "minimal body refused one byte below its length"
    (Request.admit limitsShort (mkInput ProviderId.deepSeek .chatCompletions minimal))
    .requestTooLarge none

  IO.println "C3a: PASS"
