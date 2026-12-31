import Llm

open Llm.Error
open Llm.Limits
open Llm.Json

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def bytesOf (xs : List UInt8) : ByteArray :=
  xs.foldl (fun acc b => acc.push b) ByteArray.empty

def parseWith (limits : RequestLimits) (s : String) : Except Error JsonNode :=
  parseStrictJson limits s.toUTF8

def parse (s : String) : Except Error JsonNode :=
  parseWith RequestLimits.default s

def parseObjWith (limits : RequestLimits) (s : String) :
    Except Error (List (String × JsonNode)) :=
  parseStrictObject limits s.toUTF8

def parseObj (s : String) : Except Error (List (String × JsonNode)) :=
  parseObjWith RequestLimits.default s

def expectOkNode (name : String) (res : Except Error JsonNode) : IO JsonNode := do
  match res with
  | .ok node => pure node
  | .error e => throw <| IO.userError s!"{name}: expected ok, got {e.code.wireName}"

def expectErr {α : Type} (name : String) (res : Except Error α) (code : ErrorCode) :
    IO Error := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"
      pure e

def nested (n : Nat) : String :=
  String.join (List.replicate n "[") ++ "1" ++ String.join (List.replicate n "]")

def main : IO Unit := do
  -- Limits defaults and breach semantics.
  ensure (RequestLimits.default.maxBodyBytes == 1048576) "default maxBodyBytes"
  ensure (RequestLimits.default.maxJsonDepth == 32) "default maxJsonDepth"
  ensure (RequestLimits.default.maxNativeHeaders == 0) "default maxNativeHeaders"
  ensure (StreamLimits.default.maxResponseBytes == none) "default maxResponseBytes"
  ensure (StreamLimits.default.maxPendingEventBytes == 1048576) "default maxPendingEventBytes"
  ensure (LimitBreach.responseBytesAt 10 == .responseBytes 11 10) "responseBytesAt"
  ensure (LimitBreach.pendingEventBytesAt 7 == .pendingEventBytes 8 7) "pendingEventBytesAt"
  ensure ({ RequestLimits.default with maxBodyBytes := 4 }.exceedsBodyBytes 5) "body >"
  ensure (!({ RequestLimits.default with maxBodyBytes := 4 }.exceedsBodyBytes 4)) "body =="
  ensure ({ RequestLimits.default with maxJsonDepth := 2 }.exceedsJsonDepth 3) "depth >"
  ensure (!({ RequestLimits.default with maxJsonDepth := 2 }.exceedsJsonDepth 2)) "depth =="
  ensure ({ StreamLimits.default with maxResponseBytes := some 4 }.exceedsResponseBytes 5)
    "response >"
  ensure (!({ StreamLimits.default with maxResponseBytes := some 4 }.exceedsResponseBytes 4))
    "response =="
  ensure (({ StreamLimits.default with maxResponseBytes := none }.exceedsResponseBytes 99) == false)
    "response unbounded"
  ensure ({ StreamLimits.default with maxPendingEventBytes := 4 }.exceedsPendingEventBytes 5)
    "pending >"
  ensure (!({ StreamLimits.default with maxPendingEventBytes := 4 }.exceedsPendingEventBytes 4))
    "pending =="

  -- Closed wire names.
  let wirePairs : List (ErrorCode × String) := [
    (.invalidJson, "invalid_json"),
    (.duplicateJsonKey, "duplicate_json_key"),
    (.invalidBody, "invalid_body"),
    (.requestTooLarge, "request_too_large"),
    (.unsupportedParameter, "unsupported_parameter"),
    (.invalidParameter, "invalid_parameter"),
    (.invalidMessages, "invalid_messages"),
    (.invalidModel, "invalid_model"),
    (.unsupportedHeader, "unsupported_header"),
    (.routingOverrideForbidden, "routing_override_forbidden"),
    (.unsupportedMode, "unsupported_mode"),
    (.deploymentNotFound, "deployment_not_found"),
    (.duplicateDeployment, "duplicate_deployment"),
    (.invalidOrigin, "invalid_origin"),
    (.invalidCredentialRef, "invalid_credential_ref"),
    (.invalidApiVersion, "invalid_api_version"),
    (.modelRewriteUnsupported, "model_rewrite_unsupported"),
    (.modelMismatch, "model_mismatch"),
    (.invalidCredential, "invalid_credential"),
    (.invalidHeaderValue, "invalid_header_value"),
    (.emptyBody, "empty_body"),
    (.invalidTariff, "invalid_tariff")
  ]
  for (code, wire) in wirePairs do
    ensure (code.wireName == wire) s!"wire name mismatch: got {code.wireName}, expected {wire}"
    pure ()

  -- Duplicate keys after escape decoding, at every object depth.
  discard <| expectErr "escaped duplicate key"
    (parse "{\"model\":\"a\",\"\\u006dodel\":\"b\"}") .duplicateJsonKey
  discard <| expectErr "escaped duplicate key mixed case"
    (parse "{\"a\\u0062c\":1,\"abc\":2}") .duplicateJsonKey
  discard <| expectErr "nested duplicate"
    (parse "{\"a\":{\"x\":1,\"x\":2}}") .duplicateJsonKey
  discard <| expectErr "nested array duplicate"
    (parse "{\"a\":[{\"k\":1,\"\\u006b\":2}]}") .duplicateJsonKey
  discard <| expectErr "deep escaped duplicate"
    (parse "{\"a\":{\"b\":{\"c\":{\"d\":1,\"\\u0064\":2}}}}") .duplicateJsonKey
  discard <| expectErr "empty key duplicate"
    (parse "{\"\":1,\"\":2}") .duplicateJsonKey
  let nestedDistinct ← expectOkNode "nested distinct"
    (parse "{\"a\":{\"x\":1,\"y\":2},\"b\":[{\"z\":1,\"w\":2}]}")
  ensure (nestedDistinct ==
    .object [("a", .object [("x", .number "1"), ("y", .number "2")]),
             ("b", .array [.object [("z", .number "1"), ("w", .number "2")]])])
    "nested distinct tree"

  -- Non-object roots.
  for s in ["[]", "123", "\"x\"", "true", "null"] do
    discard <| expectErr ("non-object root " ++ s) (parseObj s) .invalidBody
    pure ()
  discard <| expectErr "malformed root object" (parseObj "{\"a\":1") .invalidJson
  match parseObj "{\"a\":1}" with
  | .ok members =>
      ensure (members == [("a", .number "1")]) "root object members"
  | .error e =>
      throw <| IO.userError s!"root object rejected: {e.code.wireName}"

  -- Invalid UTF-8 (including overlong, encoded surrogate and BOM prefix).
  let badUtf8 : List (String × List UInt8) := [
    ("invalid byte", [0x22, 0xFF, 0x22]),
    ("invalid byte alone", [0xFF]),
    ("truncated 2-byte", [0x22, 0xC3, 0x22]),
    ("overlong 2-byte", [0x22, 0xC0, 0x80, 0x22]),
    ("encoded surrogate", [0x22, 0xED, 0xA0, 0x80, 0x22]),
    ("truncated 4-byte", [0x22, 0xF0, 0x9F, 0x98, 0x22]),
    ("bad continuation", [0x22, 0xC3, 0x28, 0x22]),
    ("bom prefix", [0xEF, 0xBB, 0xBF, 0x7B, 0x7D])
  ]
  for (name, raw) in badUtf8 do
    discard <| expectErr ("utf8 " ++ name) (parseStrictJson RequestLimits.default (bytesOf raw))
      .invalidJson
    pure ()

  -- Raw control characters and non-JSON whitespace.
  discard <| expectErr "raw control char in string"
    (parseStrictJson RequestLimits.default (bytesOf [0x22, 0x61, 0x01, 0x62, 0x22]))
    .invalidJson
  discard <| expectErr "raw newline in string"
    (parseStrictJson RequestLimits.default (bytesOf [0x22, 0x0A, 0x22])) .invalidJson
  discard <| expectErr "form feed trailing whitespace"
    (parseStrictJson RequestLimits.default (bytesOf [0x31, 0x0C])) .invalidJson

  -- Malformed numbers and tokens, extra trailing values.
  let malformed : List (String × String) := [
    ("empty", ""),
    ("whitespace only", " \t\r\n"),
    ("short true", "tru"),
    ("short false", "fals"),
    ("short null", "nul"),
    ("NaN", "NaN"),
    ("Infinity", "Infinity"),
    ("negative Infinity", "-Infinity"),
    ("leading zero", "01"),
    ("negative leading zero", "-01"),
    ("bare minus", "-"),
    ("plus sign", "+1"),
    ("trailing dot", "1."),
    ("leading dot", ".1"),
    ("empty exponent", "1e"),
    ("exponent plus only", "1e+"),
    ("exponent minus only", "1e-"),
    ("double minus", "--1"),
    ("hex number", "0x10"),
    ("two values", "1 2"),
    ("two objects", "{\"a\":1} {\"b\":2}"),
    ("trailing token", "{\"a\":1}x"),
    ("two arrays", "[1] 2"),
    ("array trailing comma", "[1,]"),
    ("object trailing comma", "{\"a\":1,}"),
    ("missing colon", "{\"a\" 1}"),
    ("unquoted key", "{a:1}"),
    ("missing value", "{\"a\":}"),
    ("unterminated string", "\"unterminated"),
    ("bad escape", "\"\\x\""),
    ("short unicode escape", "\"\\u12\""),
    ("unpaired high surrogate", "\"\\ud800\""),
    ("unpaired low surrogate", "\"\\udc00\""),
    ("high then non-low", "\"\\ud800\\u0041\""),
    ("high then text", "\"\\ud800x\""),
    ("single quotes", "'a'"),
    ("comment", "{\"a\":1} // comment"),
    ("missing brace", "{\"a\":1"),
    ("extra closing", "{\"a\":1}}"),
    ("empty key colon", "{:1}")
  ]
  for (name, input) in malformed do
    discard <| expectErr name (parse input) .invalidJson
    pure ()

  -- Surrogate pair decodes to its scalar value.
  let emoji ← expectOkNode "valid surrogate pair" (parse "\"\\ud83d\\ude00\"")
  ensure (emoji == .string (String.ofList [Char.ofNat 0x1F600])) "surrogate pair value"

  -- Legal trailing JSON whitespace is accepted.
  let trailing ← expectOkNode "trailing whitespace" (parse "{\"a\":1} \t\r\n")
  ensure (trailing == .object [("a", .number "1")]) "trailing whitespace value"
  let leading ← expectOkNode "leading whitespace" (parse " \r\n\t[1] ")
  ensure (leading == .array [.number "1"]) "leading whitespace value"

  -- Depth boundaries: default 32 and a custom limit, with strict `>` checks.
  let _ ← expectOkNode "depth 32 default" (parse (nested 32))
  discard <| expectErr "depth 33 default" (parse (nested 33)) .invalidJson
  let lim2 : RequestLimits := { RequestLimits.default with maxJsonDepth := 2 }
  let _ ← expectOkNode "depth 2 custom" (parseWith lim2 "{\"a\":[1]}")
  discard <| expectErr "depth 3 custom" (parseWith lim2 "{\"a\":[[]]}") .invalidJson
  let lim0 : RequestLimits := { RequestLimits.default with maxJsonDepth := 0 }
  let _ ← expectOkNode "depth 0 primitive" (parseWith lim0 "1")
  discard <| expectErr "depth 0 container" (parseWith lim0 "[]") .invalidJson

  -- Byte boundaries: exactly the limit is admitted, limit + 1 is refused, and the byte
  -- bound is checked before UTF-8 decoding or parsing.
  let lim8 : RequestLimits := { RequestLimits.default with maxBodyBytes := 8 }
  let exact ← expectOkNode "bytes == limit" (parseWith lim8 "12345678")
  ensure (exact == .number "12345678") "exact byte limit value"
  discard <| expectErr "bytes limit+1" (parseWith lim8 "123456789") .requestTooLarge
  discard <| expectErr "bytes with trailing whitespace over limit"
    (parseWith lim8 "12345678 ") .requestTooLarge
  discard <| expectErr "oversize invalid UTF-8 checked first"
    (parseStrictJson lim8 (bytesOf [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
    .requestTooLarge

  -- Member order and number lexemes are preserved; escape-decoded values compare equal.
  let preserved ← expectOkNode "order and lexemes"
    (parse "{\"b\":2.50,\"a\":1e+03,\"z\":\"x\\u0061\",\"n\":-0.0e-0,\"arr\":[true,false,null]}")
  ensure (preserved ==
    .object [
      ("b", .number "2.50"),
      ("a", .number "1e+03"),
      ("z", .string "xa"),
      ("n", .number "-0.0e-0"),
      ("arr", .array [.bool true, .bool false, .null])
    ]) "order and lexeme preservation"
  match parseObj "{\"\\u0061\":1,\"b\":[2]}" with
  | .ok members =>
      ensure (members == [("a", .number "1"), ("b", .array [.number "2"])]) "escaped member key"
  | .error e =>
      throw <| IO.userError s!"escaped member key rejected: {e.code.wireName}"
  let bigNumber ← expectOkNode "big number lexeme"
    (parse "[123456789012345678901234567890, 1E10, 0]")
  ensure (bigNumber == .array [.number "123456789012345678901234567890",
                               .number "1E10", .number "0"]) "big number lexemes"

  -- Errors carry a closed code and safe fixed envelopes with no payload leakage.
  let secret := "sk-synthetic-payload-9f3a"
  let dupInput := "{\"" ++ secret ++ "\":1,\"" ++ secret ++ "\":2}"
  let dupErr ← expectErr "duplicate payload" (parse dupInput) .duplicateJsonKey
  ensure (dupErr.param == none) "duplicate error has no param"
  let resp := ErrorResponse.ofError dupErr
  ensure (resp.status == 400) "duplicate envelope status"
  ensure (resp.statusCode == 400) "duplicate envelope statusCode"
  ensure (resp.contentType == "application/json") "duplicate envelope contentType"
  ensure (resp.contentTypeValue == "application/json") "duplicate envelope contentTypeValue"
  ensure (resp.render == resp.body) "envelope render returns body"
  ensure (resp.body ==
    "{\"error\":{\"message\":\"request body contains a duplicate JSON key\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"duplicate_json_key\",\"param\":null}}")
    "duplicate envelope body and stable key order"
  ensure (!hasSubstr resp.body secret) "duplicate envelope leaked payload"
  ensure (!hasSubstr resp.body "\"param\":\"sk-") "duplicate envelope leaked param value"

  let invalidErr ← expectErr "invalid json payload"
    (parse ("{\"secret\":\"" ++ secret ++ "\",}")) .invalidJson
  let invalidResp := ErrorResponse.ofError invalidErr
  ensure (invalidResp.status == 400) "invalidJson envelope status"
  ensure (hasSubstr invalidResp.body "\"code\":\"invalid_json\"") "invalidJson wire name"
  ensure (!hasSubstr invalidResp.body secret) "invalidJson envelope leaked payload"

  let bigErr ← expectErr "too large error" (parseWith lim8 "123456789") .requestTooLarge
  let bigResp := ErrorResponse.ofError bigErr
  ensure (bigResp.status == 413) "requestTooLarge envelope status"
  ensure (hasSubstr bigResp.body "\"code\":\"request_too_large\"") "requestTooLarge wire name"
  ensure (!hasSubstr bigResp.body "123456789") "requestTooLarge envelope leaked payload"

  let bodyErr ← expectErr "non-object error" (parseObj "[1,2,3]") .invalidBody
  ensure ((ErrorResponse.ofError bodyErr).status == 400) "invalidBody envelope status"
  ensure (hasSubstr (ErrorResponse.ofError bodyErr).body "\"code\":\"invalid_body\"")
    "invalidBody wire name"

  let paramResp := ErrorResponse.ofCode .invalidParameter (some "stream")
  ensure (hasSubstr paramResp.body "\"param\":\"stream\"") "param name rendered"
  ensure (hasSubstr paramResp.body "\"code\":\"invalid_parameter\"") "ofCode wire name"
  let emptyParamResp := ErrorResponse.ofCode .invalidParameter (some "")
  ensure (hasSubstr emptyParamResp.body "\"param\":null") "empty param rendered as null"

  IO.println "json_check: PASS"
