import Llm

open Llm
open Llm.Limits
open Llm.Usage
open Llm.DeepSeek
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def observeStream (stream : String) : ObserveSnapshot :=
  let limits := StreamLimits.default
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def main : IO Unit := do
  let providerMessage := "provider payload text should not be copied"
  let errorStream :=
    "data: {\"model\":\"m\"}\n\n" ++
    "data: {\"error\":{\"message\":\"" ++ providerMessage ++ "\",\"type\":\"server_error\",\"code\":\"overloaded\"}}\n\n" ++
    "data: [DONE]\n\n"
  ensure (containsSubstr errorStream providerMessage)
    "provider message detector control false on raw error stream"
  let errorSnap := observeStream errorStream
  ensure errorSnap.sawErrorEvent "error sawErrorEvent"
  ensure (errorSnap.errorEventType == some "server_error")
    s!"error errorEventType: {repr errorSnap.errorEventType}"
  ensure (errorSnap.errorEventCode == some "overloaded")
    s!"error errorEventCode: {repr errorSnap.errorEventCode}"
  ensure (errorSnap.observedModel == some "m")
    s!"error observedModel: {repr errorSnap.observedModel}"
  ensure errorSnap.done "error done"
  ensure (errorSnap.invalidEventCount == 0)
    s!"error invalidEventCount: {errorSnap.invalidEventCount}"
  ensure (errorSnap.usage.availability == .unknown)
    s!"error usage availability: {repr errorSnap.usage.availability}"
  ensure (Llm.DeepSeek.classifyCleanEnd errorSnap == .providerError none (some "overloaded"))
    s!"error classify: {repr (Llm.DeepSeek.classifyCleanEnd errorSnap)}"

  let checkNoMessage (label : String) (value : Option String) : IO Unit := do
    match value with
    | some text =>
        ensure (!containsSubstr text providerMessage)
          s!"{label} leaked provider message: {repr text}"
    | none => pure ()
  checkNoMessage "errorEventType" errorSnap.errorEventType
  checkNoMessage "errorEventCode" errorSnap.errorEventCode
  checkNoMessage "observedModel" errorSnap.observedModel
  checkNoMessage "finishReason" errorSnap.finishReason
  ensure (!containsSubstr (reprStr errorSnap.errorEventType) providerMessage)
    "repr errorEventType leaked provider message"
  ensure (!containsSubstr (reprStr errorSnap.errorEventCode) providerMessage)
    "repr errorEventCode leaked provider message"
  ensure (!containsSubstr (reprStr errorSnap.observedModel) providerMessage)
    "repr observedModel leaked provider message"
  ensure (!containsSubstr (reprStr errorSnap.finishReason) providerMessage)
    "repr finishReason leaked provider message"
  ensure (!containsSubstr (reprStr errorSnap) providerMessage)
    "snapshot repr leaked provider message"

  let longType := String.ofList (List.replicate 300 'x')
  let longStream :=
    "data: {\"error\":{\"type\":\"" ++ longType ++ "\",\"code\":\"c\"}}\n\ndata: [DONE]\n\n"
  let longSnap := observeStream longStream
  match longSnap.errorEventType with
  | some value =>
      ensure (value.length == 256)
        s!"long errorEventType length: {value.length}"
  | none => throw <| IO.userError "long errorEventType missing"
  ensure (longSnap.errorEventCode == some "c")
    s!"long errorEventCode: {repr longSnap.errorEventCode}"
  ensure (Llm.DeepSeek.classifyCleanEnd longSnap == .providerError none (some "c"))
    s!"long classify: {repr (Llm.DeepSeek.classifyCleanEnd longSnap)}"

  let typeOnlyStream :=
    "data: {\"error\":{\"type\":\"bad_type\"}}\n\ndata: [DONE]\n\n"
  let typeOnlySnap := observeStream typeOnlyStream
  ensure (typeOnlySnap.errorEventCode == none)
    s!"type-only errorEventCode: {repr typeOnlySnap.errorEventCode}"
  ensure (Llm.DeepSeek.classifyCleanEnd typeOnlySnap == .providerError none (some "bad_type"))
    s!"type-only classify: {repr (Llm.DeepSeek.classifyCleanEnd typeOnlySnap)}"

  IO.println "C6g: PASS"
