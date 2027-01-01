import Llm.Json
import Llm.Usage
import Llm.Limits

/-!
# `Llm.DeepSeek.UsageFacts`

Shared strict-JSON fact extraction for DeepSeek responses, used by both the streaming observer
and the finite response classifier. Object members are looked up by decoded key name, usage
numbers are mapped into provider-neutral counts with nested cache and reasoning values kept
separate, and in-band error type/code fields are bounded and extracted without the provider
message or payload.
-/

namespace Llm.DeepSeek

open Llm.Json
open Llm.Usage

/-- Look up a member by decoded key name in an object's ordered member list. -/
def findMember (name : String) (members : List (String × JsonNode)) : Option JsonNode :=
  match members.find? (fun (key, _) => key == name) with
  | some (_, value) => some value
  | none => none

private def isAsciiDigit (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

/-- Decode a non-negative integer JSON number lexeme, rejecting signs, fractions and
exponents. -/
def natOfJson? : JsonNode → Option Nat
  | .number lexeme =>
      if lexeme.isEmpty || !lexeme.toList.all isAsciiDigit then
        none
      else
        some (lexeme.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0)
  | _ => none

/-- Map an optional JSON member to a usage count; absent or non-natural-number values stay
`missing`. -/
def countOfJson? (node : Option JsonNode) : Count :=
  match node with
  | some n =>
      match natOfJson? n with
      | some value => .known value
      | none => .missing
  | none => .missing

/-- Map a DeepSeek usage object's members into a `UsageReport` with `unknown` availability;
the caller decides terminal availability. -/
def parseUsageObject (members : List (String × JsonNode)) : UsageReport :=
  let input := countOfJson? (findMember "prompt_tokens" members)
  let output := countOfJson? (findMember "completion_tokens" members)
  let totalReported := countOfJson? (findMember "total_tokens" members)
  let cacheRead := countOfJson? (findMember "prompt_cache_hit_tokens" members)
  let reasoning :=
    match findMember "completion_tokens_details" members with
    | some (.object details) => countOfJson? (findMember "reasoning_tokens" details)
    | _ => .missing
  let nativeExtras :=
    match findMember "prompt_cache_miss_tokens" members with
    | some node =>
        match natOfJson? node with
        | some value => [("prompt_cache_miss_tokens", value)]
        | none => []
    | none => []
  {
    availability := .unknown
    input := input
    output := output
    totalReported := totalReported
    cacheRead := cacheRead
    cacheWrite := .missing
    reasoning := reasoning
    nativeExtras := nativeExtras
  }

/-- The maximum number of characters retained from an error type or code field. -/
def maxErrorFieldChars : Nat := 256

/-- Bound an error type or code field to `maxErrorFieldChars` characters. -/
def boundedErrorField (value : String) : String :=
  String.ofList (value.toList.take maxErrorFieldChars)

/-- Bounded in-band error type and code fields, never the provider message or payload. -/
structure ErrorFields where
  errorType : Option String := none
  errorCode : Option String := none
deriving DecidableEq, Repr

/-- Extract the bounded `type` and `code` string fields of a JSON error object, retaining the
previous value for a field that is absent or not a string. -/
def extractErrorFields (members : List (String × JsonNode))
    (previousType : Option String := none)
    (previousCode : Option String := none) : ErrorFields :=
  let errorType :=
    match findMember "type" members with
    | some (.string value) => some (boundedErrorField value)
    | _ => previousType
  let errorCode :=
    match findMember "code" members with
    | some (.string value) => some (boundedErrorField value)
    | _ => previousCode
  { errorType := errorType, errorCode := errorCode }

/-- Prefer the error code when present, otherwise the error type; never a provider message. -/
def errorCodeOrType (errorCode errorType : Option String) : Option String :=
  match errorCode with
  | some code => some code
  | none => errorType

/-- The code-or-type of an extracted error object. -/
def ErrorFields.codeOrType (fields : ErrorFields) : Option String :=
  errorCodeOrType fields.errorCode fields.errorType

/-- The string `model` member of an object, if present. -/
def observedModelOf (members : List (String × JsonNode)) : Option String :=
  match findMember "model" members with
  | some (.string model) => some model
  | _ => none

/-- The latest string `finish_reason` among an object's `choices` array, retaining `current`
when no choice carries one. -/
def latestFinishReason (members : List (String × JsonNode))
    (current : Option String := none) : Option String :=
  match findMember "choices" members with
  | some (.array items) =>
      items.foldl (fun acc item =>
        match item with
        | .object choice =>
            match findMember "finish_reason" choice with
            | some (.string value) => some value
            | _ => acc
        | _ => acc) current
  | _ => current

end Llm.DeepSeek
