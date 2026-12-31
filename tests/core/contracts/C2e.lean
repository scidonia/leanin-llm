import Llm

open Llm.Error
open Llm.Limits
open Llm.Json

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def parse (s : String) : Except Error JsonNode :=
  parseStrictJson RequestLimits.default s.toUTF8

def parseObj (s : String) : Except Error (List (String × JsonNode)) :=
  parseStrictObject RequestLimits.default s.toUTF8

def expectRefusal (name : String) {α : Type} (res : Except Error α) (code : ErrorCode) :
    IO Error := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"
      ensure (e.param == none)
        s!"{name}: expected param none, got {repr e.param}"
      pure e

def expectEnvelope (name : String) (err : Error) (expectedStatus : Nat)
    (expectedBody : String) : IO Unit := do
  let resp := ErrorResponse.ofError err
  ensure (resp.statusCode == expectedStatus)
    s!"{name}: expected status {expectedStatus}, got {resp.statusCode}"
  ensure (resp.contentTypeValue == "application/json")
    s!"{name}: expected content type application/json, got {resp.contentTypeValue}"
  ensure (resp.render == resp.body)
    s!"{name}: render differs from body"
  ensure (resp.body == expectedBody)
    s!"{name}: envelope body mismatch: got {resp.body}, expected {expectedBody}"

def main : IO Unit := do
  let secret := "sk-synthetic-payload-9f3a"
  let dupInput := "{\"" ++ secret ++ "\":1,\"" ++ secret ++ "\":2}"
  let invalidInput := "{\"secret\":\"" ++ secret ++ "\",}"
  let oversizeInput := "123456789"
  let bodyLimit : RequestLimits := { RequestLimits.default with maxBodyBytes := 8 }

  -- Affirmative controls: the same substring detectors are true on the raw inputs.
  ensure (hasSubstr dupInput secret)
    "control: secret detector is false on the raw duplicate input"
  ensure (hasSubstr invalidInput secret)
    "control: secret detector is false on the raw invalid input"
  ensure (hasSubstr oversizeInput oversizeInput)
    "control: oversize detector is false on the raw oversize input"

  let dupErr ← expectRefusal "duplicate refusal" (parse dupInput) .duplicateJsonKey
  let dupResp := ErrorResponse.ofError dupErr
  let dupBody :=
    "{\"error\":{\"message\":\"request body contains a duplicate JSON key\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"duplicate_json_key\",\"param\":null}}"
  expectEnvelope "duplicate refusal" dupErr 400 dupBody
  ensure (!hasSubstr dupResp.body secret)
    "duplicate envelope leaked the synthetic secret"

  let invalidErr ← expectRefusal "invalid JSON refusal" (parse invalidInput) .invalidJson
  let invalidResp := ErrorResponse.ofError invalidErr
  let invalidBodyText :=
    "{\"error\":{\"message\":\"request body is not valid JSON\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"invalid_json\",\"param\":null}}"
  expectEnvelope "invalid JSON refusal" invalidErr 400 invalidBodyText
  ensure (!hasSubstr invalidResp.body secret)
    "invalid JSON envelope leaked the synthetic secret"

  let bigErr ← expectRefusal "too large refusal"
    (parseStrictJson bodyLimit oversizeInput.toUTF8) .requestTooLarge
  let bigResp := ErrorResponse.ofError bigErr
  let bigBody :=
    "{\"error\":{\"message\":\"request body exceeds size limit\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"request_too_large\",\"param\":null}}"
  expectEnvelope "too large refusal" bigErr 413 bigBody
  ensure (!hasSubstr bigResp.body oversizeInput)
    "too large envelope leaked the oversize body text"

  let bodyErr ← expectRefusal "non-object refusal" (parseObj "[1,2,3]") .invalidBody
  let bodyResp := ErrorResponse.ofError bodyErr
  let bodyBody :=
    "{\"error\":{\"message\":\"request body must be a JSON object\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"invalid_body\",\"param\":null}}"
  expectEnvelope "non-object refusal" bodyErr 400 bodyBody
  ensure (!hasSubstr bodyResp.body secret)
    "non-object envelope leaked the synthetic secret"

  let paramResp := ErrorResponse.ofCode .invalidParameter (some "stream")
  ensure (paramResp.statusCode == 400)
    s!"parameter envelope status: got {paramResp.statusCode}"
  ensure (paramResp.contentTypeValue == "application/json")
    s!"parameter envelope content type: got {paramResp.contentTypeValue}"
  ensure (paramResp.render == paramResp.body)
    "parameter envelope render differs from body"
  ensure (paramResp.body ==
    "{\"error\":{\"message\":\"request parameter is invalid\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"invalid_parameter\"," ++
    "\"param\":\"stream\"}}")
    s!"parameter envelope body mismatch: got {paramResp.body}"

  let emptyParamResp := ErrorResponse.ofCode .invalidParameter (some "")
  ensure (emptyParamResp.statusCode == 400)
    s!"empty parameter envelope status: got {emptyParamResp.statusCode}"
  ensure (emptyParamResp.body ==
    "{\"error\":{\"message\":\"request parameter is invalid\"," ++
    "\"type\":\"invalid_request_error\",\"code\":\"invalid_parameter\"," ++
    "\"param\":null}}")
    s!"empty parameter envelope body mismatch: got {emptyParamResp.body}"
  ensure (!hasSubstr emptyParamResp.body secret)
    "empty parameter envelope leaked the synthetic secret"

  IO.println "C2e: PASS"
