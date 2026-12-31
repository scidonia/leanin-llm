import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def admitBody (body : String) : Except Error ValidatedRequest :=
  Request.admit RequestLimits.default
    { provider := ProviderId.deepSeek, operation := .chatCompletions, body := body.toUTF8 }

def expectModeRefusal (name : String) (res : Except Error ValidatedRequest)
    (field : String) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError s!"{name}: expected unsupportedMode {field}, got ok"
  | .error e =>
      ensure (e.code == .unsupportedMode)
        s!"{name}: expected code unsupportedMode, got {e.code.wireName}"
      ensure (e.param == some field)
        s!"{name}: expected param some {repr field}, got {repr e.param}"

def main : IO Unit := do
  let fields := [
    "web_search", "web_search_options", "file_search", "store",
    "background", "batch", "async", "persistent"
  ]
  for field in fields do
    let body :=
      "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"" ++ field ++ "\":true}"
    expectModeRefusal ("privileged field " ++ field) (admitBody body) field

  expectModeRefusal "escaped store key"
    (admitBody
      "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"\\u0073tore\":true}")
    "store"

  match admitBody "{\"model\":\"deepseek-chat\",\"messages\":[{}]}" with
  | .error e =>
      throw <| IO.userError
        s!"control body rejected: {e.code.wireName} param {repr e.param}"
  | .ok request =>
      let s := summary request
      ensure (s.requestedModel == "deepseek-chat")
        s!"control requestedModel mismatch: got {repr s.requestedModel}"
      ensure (s.mode == Mode.finite)
        s!"control mode mismatch: got {repr s.mode}"

  IO.println "C3e: PASS"
