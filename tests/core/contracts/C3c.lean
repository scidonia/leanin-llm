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

def expectAccepted (name body model : String) (mode : Mode) : IO Unit := do
  match admitBody body with
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected acceptance, got {e.code.wireName} param {repr e.param}"
  | .ok request =>
      let s := summary request
      ensure (s.mode == mode)
        s!"{name}: expected mode {repr mode}, got {repr s.mode}"
      ensure (s.requestedModel == model)
        s!"{name}: expected requestedModel {repr model}, got {repr s.requestedModel}"

def expectStreamRefusal (name body : String) : IO Unit := do
  match admitBody body with
  | .ok _ => throw <| IO.userError s!"{name}: expected invalidParameter stream, got ok"
  | .error e =>
      ensure (e.code == .invalidParameter)
        s!"{name}: expected code invalidParameter, got {e.code.wireName}"
      ensure (e.param == some "stream")
        s!"{name}: expected param some \"stream\", got {repr e.param}"

def main : IO Unit := do
  expectAccepted "stream omitted"
    "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
    "deepseek-chat" Mode.finite
  expectAccepted "stream false"
    "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":false}"
    "deepseek-chat" Mode.finite
  expectAccepted "stream true"
    "{\"stream\":true,\"model\":\"deepseek-reasoner\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
    "deepseek-reasoner" Mode.stream

  let invalidStreams := [
    ("stream string", "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":\"true\"}"),
    ("stream number", "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":1}"),
    ("stream null", "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":null}"),
    ("stream array", "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":[]}"),
    ("stream object", "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":{}}")
  ]
  for (name, body) in invalidStreams do
    expectStreamRefusal name body

  IO.println "C3c: PASS"
