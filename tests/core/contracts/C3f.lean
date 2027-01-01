import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def reprString {α : Type} [Repr α] (a : α) : String :=
  toString (repr a)

def mkInput (body : String) (nativeHeaders : List (String × String) := []) : RequestInput :=
  { provider := ProviderId.deepSeek, operation := .chatCompletions,
    body := body.toUTF8, nativeHeaders := nativeHeaders }

def admitBody (body : String) : Except Error ValidatedRequest :=
  Request.admit RequestLimits.default (mkInput body)

def expectAccepted (name body : String) : IO RequestSummary := do
  match admitBody body with
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected acceptance, got {e.code.wireName} param {repr e.param}"
  | .ok request =>
      let s := summary request
      ensure (s.provider == ProviderId.deepSeek)
        s!"{name}: provider mismatch: got {repr s.provider}"
      ensure (s.operation == Operation.chatCompletions)
        s!"{name}: operation mismatch: got {repr s.operation}"
      ensure (s.nativeHeaderCount == 0)
        s!"{name}: nativeHeaderCount mismatch: got {s.nativeHeaderCount}"
      ensure (s.bodyBytesCount == body.toUTF8.size)
        s!"{name}: bodyBytesCount mismatch: got {s.bodyBytesCount}, expected {body.toUTF8.size}"
      ensure (s.requestedModel == "deepseek-chat")
        s!"{name}: requestedModel mismatch: got {repr s.requestedModel}"
      ensure (s.mode == Mode.finite)
        s!"{name}: mode mismatch: got {repr s.mode}"
      pure s

def main : IO Unit := do
  let extension := "{\"model\":\"deepseek-chat\",\"temperature\":0.0,\"top_p\":1,\"max_tokens\":64,\"tools\":[],\"extra_extension\":{\"note\":\"héllo-😀\",\"secret\":\"synthetic-payload-xyz\"},\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}]}"
  let trailing := "{\"model\":\"deepseek-chat\",\"messages\":[{}]} \t\r\n"
  let escapedSelector := "{\"\\u006dodel\":\"deepseek-chat\",\"messages\":[{}]}"

  let sExt ← expectAccepted "extension body" extension
  let _sTrail ← expectAccepted "trailing whitespace body" trailing
  let _sEscaped ← expectAccepted "escaped selector body" escapedSelector

  ensure (hasSubstr extension "synthetic-payload-xyz")
    "control: payload marker detector is false on the raw extension body"
  ensure (hasSubstr extension "héllo-😀")
    "control: unicode detector is false on the raw extension body"
  let rendered := reprString sExt
  ensure (!hasSubstr rendered "synthetic-payload-xyz")
    s!"summary representation leaks the payload marker: {rendered}"
  ensure (!hasSubstr rendered "héllo-😀")
    s!"summary representation leaks the message content: {rendered}"

  match Llm.DeepSeek.admit RequestLimits.default (mkInput extension) with
  | .error e =>
      throw <| IO.userError
        s!"DeepSeek.admit extension body rejected: {e.code.wireName} param {repr e.param}"
  | .ok request =>
      ensure (summary request == sExt)
        s!"DeepSeek.admit summary differs from Request.admit summary: got {reprString (summary request)}, expected {reprString sExt}"

  let headerInput := mkInput "not json" [("x-synthetic", "value")]
  match Request.admit RequestLimits.default headerInput,
      Llm.DeepSeek.admit RequestLimits.default headerInput with
  | .error e1, .error e2 =>
      ensure (e1 == e2)
        s!"DeepSeek.admit refusal differs from Request.admit refusal: got {repr e2}, expected {repr e1}"
      ensure (e1.code == .unsupportedHeader)
        s!"native-header refusal code mismatch: got {e1.code.wireName}"
      ensure (e1.param == none)
        s!"native-header refusal param mismatch: got {repr e1.param}"
  | _, _ =>
      throw <| IO.userError
        "native-header refusal did not produce errors from both entry points"

  IO.println "C3f: PASS"
