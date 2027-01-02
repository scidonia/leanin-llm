import Llm.Error
import Llm.Limits
import Llm.Json
import Llm.Deployment

/-!
# `Llm.Anthropic.Inspect`

Pure inspection of an Anthropic Messages request body. The inspector admits strict bounded JSON
object roots with a non-empty string `model`, non-empty `messages`, a required positive decimal
integer `max_tokens` and an optional boolean `stream` (omitted or `false` is finite, `true` is
stream), rejects routing/authority override fields and privileged/provider-hosted modes, and
leaves every other unknown valid field as an inert extension. Keys are checked after JSON escape
decoding, and the accepted bytes are never rewritten.
-/

namespace Llm.Anthropic.Inspect

open Llm.Error
open Llm.Limits
open Llm.Json
open Llm.Deployment

/-- The plain facts extracted from an admitted Anthropic Messages body. -/
structure Inspected where
  model : String
  mode : Mode
deriving DecidableEq, Repr

/-- Fields that would steer routing, authority, provider selection or credentials. -/
private def routingOverrideFields : List String := [
  "base_url",
  "api_base",
  "api_base_url",
  "endpoint",
  "host",
  "url",
  "uri",
  "authority",
  "target",
  "destination",
  "provider",
  "deployment",
  "upstream_model",
  "model_version",
  "credential",
  "api_key",
  "headers"
]

/-- Privileged or provider-hosted modes this provider does not offer. -/
private def privilegedModeFields : List String := [
  "web_search",
  "web_search_options",
  "file_search",
  "store",
  "background",
  "batch",
  "async",
  "persistent"
]

private def isAsciiDigit (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

/-- A decimal integer lexeme with digits only, no sign, fraction or exponent, and a non-zero
value. -/
private def isPositiveDecimalInteger (lexeme : String) : Bool :=
  let chars := lexeme.toList
  !chars.isEmpty && chars.all isAsciiDigit && chars.any (fun c => c != '0')

private def findMember? (members : List (String × JsonNode)) (key : String) :
    Option JsonNode :=
  (members.find? (fun member => member.1 == key)).map Prod.snd

private def firstRejectedField (members : List (String × JsonNode))
    (rejected : List String) : Option String :=
  rejected.find? (fun field => members.any (fun member => member.1 == field))

/-- Inspect an Anthropic Messages request body under the request limits. The returned `model`
and `mode` are the selector and delivery mode; the original bytes are left untouched. -/
def inspectBody (limits : RequestLimits) (body : ByteArray) : Except Error Inspected := do
  let members ← parseStrictObject limits body
  let model ←
    match findMember? members "model" with
    | some (.string value) =>
        if value.isEmpty then
          throw { code := .invalidModel }
        else
          pure value
    | _ => throw { code := .invalidModel }
  let mode ←
    match findMember? members "stream" with
    | none => pure .finite
    | some (.bool false) => pure .finite
    | some (.bool true) => pure .stream
    | some _ => throw { code := .invalidParameter, param := some "stream" }
  match findMember? members "messages" with
  | some (.array items) =>
      if items.isEmpty then throw { code := .invalidMessages }
  | _ => throw { code := .invalidMessages }
  match findMember? members "max_tokens" with
  | some (.number lexeme) =>
      if isPositiveDecimalInteger lexeme then pure ()
      else throw { code := .invalidParameter, param := some "max_tokens" }
  | _ => throw { code := .invalidParameter, param := some "max_tokens" }
  match firstRejectedField members routingOverrideFields with
  | some field => throw { code := .routingOverrideForbidden, param := some field }
  | none => pure ()
  match firstRejectedField members privilegedModeFields with
  | some field => throw { code := .unsupportedMode, param := some field }
  | none => pure ()
  pure { model := model, mode := mode }

end Llm.Anthropic.Inspect
