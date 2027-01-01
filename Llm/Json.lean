import Std.Data.HashSet
import Llm.Error
import Llm.Limits

/-!
# `Llm.Json`

Strict bounded JSON admission: UTF-8 only, no trailing values, no non-finite numbers, duplicate
keys rejected at every object depth after escape decoding, and enforced body-byte and nesting
depth bounds. Member order and number lexemes are preserved. Adapted from `sc-omp-proxy`
(`ScOmpProxy.Json`) at commit `773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5`, with `RequestLimits`
body and depth bounds added and the OTLP-specific helpers removed.
-/

namespace Llm.Json

open Llm.Error
open Llm.Limits

/-- Parsed JSON with object member order preserved and number lexemes kept verbatim. -/
inductive JsonNode where
  | null
  | bool (value : Bool)
  | number (lexeme : String)
  | string (value : String)
  | array (items : List JsonNode)
  | object (members : List (String × JsonNode))
deriving BEq, Repr

private def invalidJsonError : Error := { code := .invalidJson }
private def duplicateKeyError : Error := { code := .duplicateJsonKey }

private def isAsciiDigit (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

private def isWhitespace (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r'

private def skipWhitespace : List Char → List Char
  | c :: rest => if isWhitespace c then skipWhitespace rest else c :: rest
  | [] => []

private def stripPrefix : List Char → List Char → Option (List Char)
  | [], cs => some cs
  | p :: patRest, c :: cs =>
      if p == c then stripPrefix patRest cs else none
  | _ :: _, [] => none

private def hexValue (c : Char) : Option Nat :=
  let n := c.toNat
  if 48 ≤ n && n ≤ 57 then some (n - 48)
  else if 65 ≤ n && n ≤ 70 then some (n - 55)
  else if 97 ≤ n && n ≤ 102 then some (n - 87)
  else none

private def escapeChar : Char → Option Char
  | '"' => some '"'
  | '\\' => some '\\'
  | '/' => some '/'
  | 'b' => some (Char.ofNat 8)
  | 'f' => some (Char.ofNat 12)
  | 'n' => some (Char.ofNat 10)
  | 'r' => some (Char.ofNat 13)
  | 't' => some (Char.ofNat 9)
  | _ => none

private def parseStringGo (cs : List Char) (acc : List Char) : Except Error (String × List Char) :=
  match cs with
  | [] => .error invalidJsonError
  | '"' :: rest => .ok (String.ofList acc.reverse, rest)
  | '\\' :: rest =>
      match rest with
      | 'u' :: h1 :: h2 :: h3 :: h4 :: rest1 =>
          match hexValue h1, hexValue h2, hexValue h3, hexValue h4 with
          | some x1, some x2, some x3, some x4 =>
              let code := x1 * 4096 + x2 * 256 + x3 * 16 + x4
              if 0xD800 ≤ code && code ≤ 0xDBFF then
                match rest1 with
                | '\\' :: 'u' :: l1 :: l2 :: l3 :: l4 :: rest2 =>
                    match hexValue l1, hexValue l2, hexValue l3, hexValue l4 with
                    | some y1, some y2, some y3, some y4 =>
                        let low := y1 * 4096 + y2 * 256 + y3 * 16 + y4
                        if 0xDC00 ≤ low && low ≤ 0xDFFF then
                          let scale := 0x10000 + (code - 0xD800) * 1024 + (low - 0xDC00)
                          parseStringGo rest2 (Char.ofNat scale :: acc)
                        else .error invalidJsonError
                    | _, _, _, _ => .error invalidJsonError
                | _ => .error invalidJsonError
              else if 0xDC00 ≤ code && code ≤ 0xDFFF then
                .error invalidJsonError
              else
                parseStringGo rest1 (Char.ofNat code :: acc)
          | _, _, _, _ => .error invalidJsonError
      | c :: rest1 =>
          match escapeChar c with
          | some ch => parseStringGo rest1 (ch :: acc)
          | none => .error invalidJsonError
      | [] => .error invalidJsonError
  | c :: rest =>
      if c.toNat < 0x20 then .error invalidJsonError
      else parseStringGo rest (c :: acc)

private def parseString (cs : List Char) : Except Error (String × List Char) :=
  match cs with
  | '"' :: rest => parseStringGo rest []
  | _ => .error invalidJsonError

private def takeDigitsGo : List Char → List Char → List Char × List Char
  | [], acc => (acc.reverse, [])
  | c :: rest, acc =>
      if isAsciiDigit c then takeDigitsGo rest (c :: acc)
      else (acc.reverse, c :: rest)

private def takeDigits (cs : List Char) : List Char × List Char :=
  takeDigitsGo cs []

private def parseNumber (cs : List Char) : Except Error (JsonNode × List Char) := do
  let (sign, rest1) ← match cs with
    | '-' :: rest => pure (['-'], rest)
    | _ => pure ([], cs)
  let (first, rest2) ← match rest1 with
    | d :: rest =>
        if d == '0' then pure ([d], rest)
        else if isAsciiDigit d then
          let (more, remaining) := takeDigits rest
          pure (d :: more, remaining)
        else throw invalidJsonError
    | [] => throw invalidJsonError
  let (frac, rest3) ← match rest2 with
    | '.' :: rest =>
        let (digits, remaining) := takeDigits rest
        if digits.isEmpty then throw invalidJsonError
        else pure ('.' :: digits, remaining)
    | _ => pure ([], rest2)
  let (expo, rest4) ← match rest3 with
    | e :: rest =>
        if e == 'e' || e == 'E' then
          let (expoSign, rest1) ← match rest with
            | s :: remaining =>
                if s == '+' || s == '-' then pure ([s], remaining)
                else pure ([], rest)
            | [] => pure ([], [])
          let (digits, remaining) := takeDigits rest1
          if digits.isEmpty then throw invalidJsonError
          else pure (e :: (expoSign ++ digits), remaining)
        else pure ([], rest3)
    | [] => pure ([], rest3)
  pure (.number (String.ofList (sign ++ first ++ frac ++ expo)), rest4)

mutual

private def parseValue (maxDepth : Nat) (depth : Nat) (fuel : Nat) (cs : List Char) :
    Except Error (JsonNode × List Char) :=
  match fuel with
  | 0 => .error invalidJsonError
  | fuel' + 1 =>
      let cs := skipWhitespace cs
      match cs with
      | [] => .error invalidJsonError
      | c :: rest =>
          if c == '{' then
            if depth + 1 > maxDepth then .error invalidJsonError
            else
              match skipWhitespace rest with
              | '}' :: remaining => .ok (.object [], remaining)
              | cs' =>
                  parseObjectMembers maxDepth (depth + 1) fuel' cs'
                    (∅ : Std.HashSet String) []
          else if c == '[' then
            if depth + 1 > maxDepth then .error invalidJsonError
            else
              match skipWhitespace rest with
              | ']' :: remaining => .ok (.array [], remaining)
              | cs' => parseArrayElements maxDepth (depth + 1) fuel' cs' []
          else if c == '"' then
            match parseString cs with
            | .error e => .error e
            | .ok (value, remaining) => .ok (.string value, remaining)
          else if c == 't' then
            match stripPrefix "true".toList cs with
            | some remaining => .ok (.bool true, remaining)
            | none => .error invalidJsonError
          else if c == 'f' then
            match stripPrefix "false".toList cs with
            | some remaining => .ok (.bool false, remaining)
            | none => .error invalidJsonError
          else if c == 'n' then
            match stripPrefix "null".toList cs with
            | some remaining => .ok (.null, remaining)
            | none => .error invalidJsonError
          else if c == '-' || isAsciiDigit c then parseNumber cs
          else .error invalidJsonError

private def parseArrayElements (maxDepth : Nat) (depth : Nat) (fuel : Nat) (cs : List Char)
    (acc : List JsonNode) : Except Error (JsonNode × List Char) :=
  match fuel with
  | 0 => .error invalidJsonError
  | fuel' + 1 =>
      match parseValue maxDepth depth fuel' cs with
      | .error e => .error e
      | .ok (node, rest1) =>
          match skipWhitespace rest1 with
          | ',' :: rest2 =>
              parseArrayElements maxDepth depth fuel' (skipWhitespace rest2) (node :: acc)
          | ']' :: rest2 => .ok (.array (node :: acc).reverse, rest2)
          | _ => .error invalidJsonError

private def parseObjectMembers (maxDepth : Nat) (depth : Nat) (fuel : Nat) (cs : List Char)
    (seen : Std.HashSet String) (acc : List (String × JsonNode)) :
    Except Error (JsonNode × List Char) :=
  match fuel with
  | 0 => .error invalidJsonError
  | fuel' + 1 =>
      match skipWhitespace cs with
      | '"' :: _ =>
          match parseString (skipWhitespace cs) with
          | .error e => .error e
          | .ok (key, rest1) =>
              if seen.contains key then .error duplicateKeyError
              else
                match skipWhitespace rest1 with
                | ':' :: rest2 =>
                    match parseValue maxDepth depth fuel' rest2 with
                    | .error e => .error e
                    | .ok (value, rest3) =>
                        match skipWhitespace rest3 with
                        | ',' :: rest4 =>
                            parseObjectMembers maxDepth depth fuel' rest4 (seen.insert key)
                              ((key, value) :: acc)
                        | '}' :: rest4 =>
                            .ok (.object ((key, value) :: acc).reverse, rest4)
                        | _ => .error invalidJsonError
                | _ => .error invalidJsonError
      | _ => .error invalidJsonError

end

/-- Parse strict JSON from raw bytes under the request limits. The body-byte bound is checked
before UTF-8 decoding or parsing; the depth bound counts nested containers with the root container
at depth 1. -/
def parseStrictJson (limits : RequestLimits) (bytes : ByteArray) : Except Error JsonNode :=
  if limits.exceedsBodyBytes bytes.size then
    .error { code := .requestTooLarge }
  else
    match String.fromUTF8? bytes with
    | none => .error invalidJsonError
    | some text =>
        let chars := text.toList
        match parseValue limits.maxJsonDepth 0 (chars.length + 1) chars with
        | .error e => .error e
        | .ok (node, rest) =>
            if (skipWhitespace rest).isEmpty then .ok node
            else .error invalidJsonError

/-- Parse strict JSON and require an object root, otherwise `invalidBody`. -/
def parseStrictObject (limits : RequestLimits) (bytes : ByteArray) :
    Except Error (List (String × JsonNode)) := do
  let node ← parseStrictJson limits bytes
  match node with
  | .object members => .ok members
  | _ => .error { code := .invalidBody }

end Llm.Json
