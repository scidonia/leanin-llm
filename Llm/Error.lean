/-!
# `Llm.Error`

Closed refusal codes and the fixed, safe error response envelope. Every admission, planning,
upstream and storage refusal names one `ErrorCode`; `Error.param` carries only the name of the
offending field, header or category, never a value, payload, URL or secret. Adapted from
`sc-omp-proxy` (`ScOmpProxy.Errors`) at commit `773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5`,
with the OTLP, HTTP-profile and gateway-specific rows removed.
-/

namespace Llm.Error

/-- Every closed refusal code of the pure core, with its stable wire name. -/
inductive ErrorCode where
  | invalidJson
  | duplicateJsonKey
  | invalidBody
  | requestTooLarge
  | unsupportedParameter
  | invalidParameter
  | invalidMessages
  | invalidModel
  | unsupportedHeader
  | routingOverrideForbidden
  | unsupportedMode
  | deploymentNotFound
  | duplicateDeployment
  | invalidOrigin
  | invalidCredentialRef
  | invalidApiVersion
  | modelRewriteUnsupported
  | modelMismatch
  | invalidCredential
  | invalidHeaderValue
  | emptyBody
  | invalidTariff
deriving DecidableEq, Repr

namespace ErrorCode

/-- The wire string for an error code. -/
def wireName : ErrorCode → String
  | .invalidJson => "invalid_json"
  | .duplicateJsonKey => "duplicate_json_key"
  | .invalidBody => "invalid_body"
  | .requestTooLarge => "request_too_large"
  | .unsupportedParameter => "unsupported_parameter"
  | .invalidParameter => "invalid_parameter"
  | .invalidMessages => "invalid_messages"
  | .invalidModel => "invalid_model"
  | .unsupportedHeader => "unsupported_header"
  | .routingOverrideForbidden => "routing_override_forbidden"
  | .unsupportedMode => "unsupported_mode"
  | .deploymentNotFound => "deployment_not_found"
  | .duplicateDeployment => "duplicate_deployment"
  | .invalidOrigin => "invalid_origin"
  | .invalidCredentialRef => "invalid_credential_ref"
  | .invalidApiVersion => "invalid_api_version"
  | .modelRewriteUnsupported => "model_rewrite_unsupported"
  | .modelMismatch => "model_mismatch"
  | .invalidCredential => "invalid_credential"
  | .invalidHeaderValue => "invalid_header_value"
  | .emptyBody => "empty_body"
  | .invalidTariff => "invalid_tariff"

end ErrorCode

/-- A refusal code together with the offending field, header or category name, if any. -/
structure Error where
  code : ErrorCode
  param : Option String := none
deriving DecidableEq, Repr

/-- A fixed response row: status, provider-shaped error type and safe message. -/
private structure ErrorRow where
  status : Nat
  type : String
  message : String

private def errorRow : ErrorCode → ErrorRow
  | .invalidJson =>
      { status := 400, type := "invalid_request_error",
        message := "request body is not valid JSON" }
  | .duplicateJsonKey =>
      { status := 400, type := "invalid_request_error",
        message := "request body contains a duplicate JSON key" }
  | .invalidBody =>
      { status := 400, type := "invalid_request_error",
        message := "request body must be a JSON object" }
  | .requestTooLarge =>
      { status := 413, type := "invalid_request_error",
        message := "request body exceeds size limit" }
  | .unsupportedParameter =>
      { status := 400, type := "invalid_request_error",
        message := "request parameter is not supported" }
  | .invalidParameter =>
      { status := 400, type := "invalid_request_error",
        message := "request parameter is invalid" }
  | .invalidMessages =>
      { status := 400, type := "invalid_request_error",
        message := "messages must be a non-empty array" }
  | .invalidModel =>
      { status := 400, type := "invalid_request_error",
        message := "model must be a non-empty string" }
  | .unsupportedHeader =>
      { status := 400, type := "invalid_request_error",
        message := "request header is not supported" }
  | .routingOverrideForbidden =>
      { status := 400, type := "invalid_request_error",
        message := "routing override parameter is forbidden" }
  | .unsupportedMode =>
      { status := 400, type := "invalid_request_error",
        message := "requested mode is not supported" }
  | .deploymentNotFound =>
      { status := 404, type := "invalid_request_error",
        message := "deployment not found" }
  | .duplicateDeployment =>
      { status := 500, type := "server_error",
        message := "deployment configuration is duplicated" }
  | .invalidOrigin =>
      { status := 400, type := "invalid_request_error",
        message := "deployment origin is invalid" }
  | .invalidCredentialRef =>
      { status := 400, type := "invalid_request_error",
        message := "credential reference is invalid" }
  | .invalidApiVersion =>
      { status := 400, type := "invalid_request_error",
        message := "api version is invalid" }
  | .modelRewriteUnsupported =>
      { status := 400, type := "invalid_request_error",
        message := "upstream model rewriting is not supported" }
  | .modelMismatch =>
      { status := 400, type := "invalid_request_error",
        message := "requested and upstream model differ" }
  | .invalidCredential =>
      { status := 500, type := "server_error",
        message := "credential is invalid" }
  | .invalidHeaderValue =>
      { status := 500, type := "server_error",
        message := "header value is invalid" }
  | .emptyBody =>
      { status := 400, type := "invalid_request_error",
        message := "request body is empty" }
  | .invalidTariff =>
      { status := 400, type := "invalid_request_error",
        message := "rate table is invalid" }

private def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat ('0'.toNat + n)
  else Char.ofNat ('a'.toNat + (n - 10))

private def escapeJsonChar (c : Char) : List Char :=
  let n := c.toNat
  if c == '"' then ['\\', '"']
  else if c == '\\' then ['\\', '\\']
  else if n == 8 then ['\\', 'b']
  else if n == 12 then ['\\', 'f']
  else if n == 10 then ['\\', 'n']
  else if n == 13 then ['\\', 'r']
  else if n == 9 then ['\\', 't']
  else if n < 0x20 then
    ['\\', 'u', '0', '0', hexDigit (n / 16), hexDigit (n % 16)]
  else [c]

private def escapeJsonString (s : String) : String :=
  String.ofList (s.toList.flatMap escapeJsonChar)

/-- A fixed non-2xx JSON error response carrying only safe detail. -/
structure ErrorResponse where
  status : Nat
  contentType : String := "application/json"
  body : String
deriving DecidableEq, Repr

/-- The response body in its exact compact JSON form, with keys ordered `message`, `type`,
`code`, `param` and no trailing newline. -/
def ErrorResponse.render (response : ErrorResponse) : String :=
  response.body

/-- The response status code. -/
def ErrorResponse.statusCode (response : ErrorResponse) : Nat :=
  response.status

/-- The response content type. -/
def ErrorResponse.contentTypeValue (response : ErrorResponse) : String :=
  response.contentType

/-- Build the safe error response for a refusal. -/
def ErrorResponse.ofError (error : Error) : ErrorResponse :=
  let row := errorRow error.code
  let param :=
    match error.param with
    | some value =>
        if value.isEmpty then "null"
        else "\"" ++ escapeJsonString value ++ "\""
    | none => "null"
  let body :=
    "{\"error\":{\"message\":\"" ++ escapeJsonString row.message
      ++ "\",\"type\":\"" ++ escapeJsonString row.type
      ++ "\",\"code\":\"" ++ escapeJsonString error.code.wireName
      ++ "\",\"param\":" ++ param ++ "}}"
  { status := row.status, contentType := "application/json", body := body }

/-- Build the safe error response for a code with an optional offending name. -/
def ErrorResponse.ofCode (code : ErrorCode) (param : Option String := none) : ErrorResponse :=
  ErrorResponse.ofError { code := code, param := param }

end Llm.Error
