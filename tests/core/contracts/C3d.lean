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

def expectOverrideRefusal (name : String) (res : Except Error ValidatedRequest)
    (field : String) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError s!"{name}: expected routingOverrideForbidden {field}, got ok"
  | .error e =>
      ensure (e.code == .routingOverrideForbidden)
        s!"{name}: expected code routingOverrideForbidden, got {e.code.wireName}"
      ensure (e.param == some field)
        s!"{name}: expected param some {repr field}, got {repr e.param}"

def expectAccepted (name body : String) : IO Unit := do
  match admitBody body with
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected acceptance, got {e.code.wireName} param {repr e.param}"
  | .ok request =>
      let s := summary request
      ensure (s.requestedModel == "deepseek-chat")
        s!"{name}: expected requestedModel deepseek-chat, got {repr s.requestedModel}"
      ensure (s.mode == Mode.finite)
        s!"{name}: expected mode finite, got {repr s.mode}"

def main : IO Unit := do
  let fields := [
    "base_url", "api_base", "api_base_url", "endpoint", "host", "url", "uri",
    "authority", "target", "destination", "provider", "deployment", "upstream_model",
    "model_version", "credential", "api_key", "headers"
  ]
  for field in fields do
    let body :=
      "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"" ++ field ++ "\":null}"
    expectOverrideRefusal ("override field " ++ field) (admitBody body) field

  expectOverrideRefusal "escaped base_url key"
    (admitBody
      "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"\\u0062ase_url\":\"https://upstream.invalid\"}")
    "base_url"

  expectAccepted "case-variant control"
    "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"BASE_URL\":\"https://upstream.invalid\"}"
  expectAccepted "plain control"
    "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"

  IO.println "C3d: PASS"
