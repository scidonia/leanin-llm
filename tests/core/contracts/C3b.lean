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

def expectRefusal (name : String) (res : Except Error ValidatedRequest)
    (code : ErrorCode) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == none)
        s!"{name}: expected param none, got {repr e.param}"

def main : IO Unit := do
  let malformed := "{"
  let nonObject := "[]"
  let duplicate :=
    "{\"model\":\"deepseek-chat\",\"\\u006dodel\":\"other\",\"messages\":[{}]}"
  let modelCases := [
    ("model absent", "{\"messages\":[{}]}"),
    ("model empty", "{\"model\":\"\",\"messages\":[{}]}"),
    ("model numeric", "{\"model\":1,\"messages\":[{}]}"),
    ("model null", "{\"model\":null,\"messages\":[{}]}")
  ]
  let messagesCases := [
    ("messages absent", "{\"model\":\"deepseek-chat\"}"),
    ("messages empty", "{\"model\":\"deepseek-chat\",\"messages\":[]}"),
    ("messages object", "{\"model\":\"deepseek-chat\",\"messages\":{}}"),
    ("messages string", "{\"model\":\"deepseek-chat\",\"messages\":\"hi\"}")
  ]
  let minimal := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"

  expectRefusal "malformed JSON" (admitBody malformed) .invalidJson
  expectRefusal "non-object root" (admitBody nonObject) .invalidBody
  expectRefusal "escaped duplicate key" (admitBody duplicate) .duplicateJsonKey
  for (name, body) in modelCases do
    expectRefusal name (admitBody body) .invalidModel
  for (name, body) in messagesCases do
    expectRefusal name (admitBody body) .invalidMessages

  match admitBody minimal with
  | .error e =>
      throw <| IO.userError s!"minimal body rejected: {e.code.wireName} param {repr e.param}"
  | .ok request =>
      let s := summary request
      ensure (s.requestedModel == "deepseek-chat")
        s!"minimal body requestedModel mismatch: got {repr s.requestedModel}"
      ensure (s.mode == Mode.finite)
        s!"minimal body mode mismatch: got {repr s.mode}"

  IO.println "C3b: PASS"
