import Llm.Error

/-!
# `LlmGatewayLeanin.Error`

The closed gateway refusal and upstream-failure vocabulary and its provider-shaped renderer. Core
admission, planning and configuration refusals keep the core `Llm.Error.ErrorResponse` row
unchanged. Gateway-owned failures render the same compact JSON envelope with only closed codes,
fixed safe messages and bounded parameter names: no provider body, message, URL, account detail or
credential text can reach a response.
-/

namespace LlmGatewayLeanin

/-- The closed gateway error vocabulary. A core refusal carries its payload-free core error; every
gateway-owned row carries only its closed kind and, for an invalid request, a bounded parameter
name. -/
inductive GatewayError where
  /-- A core admission, planning or configuration refusal, rendered by the core row unchanged. -/
  | core (error : Llm.Error.Error)
  /-- Caller authentication failed (401, `authentication_error`). -/
  | unauthorized
  /-- The request method is not `POST` (405). -/
  | methodNotAllowed
  /-- The request target is not one of the exact supported ingress paths
  (`/deepseek/v1/chat/completions`, `/openai/v1/chat/completions`, `/openai/v1/responses`)
  (404). -/
  | routeNotFound
  /-- The request media type is not `application/json` (415). -/
  | unsupportedMediaType
  /-- A gateway request-policy refusal with an optional bounded parameter name (400). -/
  | invalidRequest (param : Option String := none)
  /-- The request body exceeds the configured bound (413). -/
  | requestTooLarge
  /-- The configured credential store refused or lacked the planned provider credential (500). -/
  | providerCredentialFailed
  /-- The upstream provider rejected the planned credential (502, gateway-side). -/
  | upstreamCredentialFailed
  /-- The upstream provider returned an error at a safe HTTP status, carrying only its bounded
  safe code-or-type (preserved status, gateway-side sanitised message/type). -/
  | upstreamProviderError (status : Nat) (code : String)
  /-- The upstream exchange failed before a finite success body (502). -/
  | upstreamFailed
  /-- The upstream exchange exceeded its absolute deadline (504). -/
  | upstreamDeadlineExceeded
deriving DecidableEq, Repr

namespace GatewayError

/-- The maximum length of a preserved provider error code. -/
def maxProviderCodeLength : Nat := 64

/-- Whether a provider error code character is safe for the bounded identifier alphabet. -/
def isSafeProviderCodeChar (c : Char) : Bool :=
  let n := c.toNat
  (48 ≤ n && n ≤ 57) || (65 ≤ n && n ≤ 90) || (97 ≤ n && n ≤ 122)
    || c == '_' || c == '-' || c == '.'

/-- The preserved provider code when it matches the safe identifier alphabet and length bound,
otherwise the generic `upstream_error` code. -/
def safeProviderCode (candidate : Option String) : String :=
  match candidate with
  | some value =>
      if !value.isEmpty && value.length ≤ maxProviderCodeLength &&
          value.toList.all isSafeProviderCodeChar then
        value
      else
        "upstream_error"
  | none => "upstream_error"

/-- The stable wire code of a gateway-owned error row. -/
def wireCode : GatewayError → String
  | .core _ => "core_error"
  | .unauthorized => "unauthorized"
  | .methodNotAllowed => "method_not_allowed"
  | .routeNotFound => "route_not_found"
  | .unsupportedMediaType => "unsupported_media_type"
  | .invalidRequest _ => "invalid_request"
  | .requestTooLarge => "request_too_large"
  | .providerCredentialFailed => "provider_credential_failed"
  | .upstreamCredentialFailed => "upstream_credential_failed"
  | .upstreamProviderError _ code => code
  | .upstreamFailed => "upstream_failed"
  | .upstreamDeadlineExceeded => "upstream_deadline_exceeded"

/-- The HTTP status of a gateway-owned error row. -/
def status : GatewayError → Nat
  | .core _ => 400
  | .unauthorized => 401
  | .methodNotAllowed => 405
  | .routeNotFound => 404
  | .unsupportedMediaType => 415
  | .invalidRequest _ => 400
  | .requestTooLarge => 413
  | .providerCredentialFailed => 500
  | .upstreamCredentialFailed => 502
  | .upstreamProviderError status _ => status
  | .upstreamFailed => 502
  | .upstreamDeadlineExceeded => 504

/-- The provider-shaped error type of a gateway-owned error row. -/
def errorType : GatewayError → String
  | .core _ => "invalid_request_error"
  | .unauthorized => "authentication_error"
  | .methodNotAllowed => "invalid_request_error"
  | .routeNotFound => "invalid_request_error"
  | .unsupportedMediaType => "invalid_request_error"
  | .invalidRequest _ => "invalid_request_error"
  | .requestTooLarge => "invalid_request_error"
  | .providerCredentialFailed => "server_error"
  | .upstreamCredentialFailed => "server_error"
  | .upstreamProviderError status _ =>
      if status < 500 then "invalid_request_error" else "server_error"
  | .upstreamFailed => "server_error"
  | .upstreamDeadlineExceeded => "server_error"

/-- The fixed safe message of a gateway-owned error row. -/
def message : GatewayError → String
  | .core _ => "request is invalid"
  | .unauthorized => "caller authentication failed"
  | .methodNotAllowed => "method not allowed"
  | .routeNotFound => "route not found"
  | .unsupportedMediaType => "unsupported media type"
  | .invalidRequest _ => "request is invalid"
  | .requestTooLarge => "request body exceeds size limit"
  | .providerCredentialFailed => "provider credential is unavailable"
  | .upstreamCredentialFailed => "upstream provider credential failed"
  | .upstreamProviderError _ _ => "upstream provider returned an error"
  | .upstreamFailed => "upstream provider request failed"
  | .upstreamDeadlineExceeded => "upstream provider request timed out"

/-- The bounded parameter name, when the row names one. -/
def param? : GatewayError → Option String
  | .invalidRequest param => param
  | .upstreamProviderError _ _ => none
  | _ => none

end GatewayError

namespace Error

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

private def paramJson (param? : Option String) : String :=
  match param? with
  | some value =>
      if value.isEmpty then "null"
      else "\"" ++ escapeJsonString value ++ "\""
  | none => "null"

/-- Render a gateway error as the fixed provider-shaped error response. Core errors use the core
renderer unchanged; gateway-owned rows render the same key order and compact form. -/
def toResponse (error : GatewayError) : Llm.Error.ErrorResponse :=
  match error with
  | .core inner => Llm.Error.ErrorResponse.ofError inner
  | _ =>
      let body :=
        "{\"error\":{\"message\":\""
          ++ escapeJsonString (GatewayError.message error)
          ++ "\",\"type\":\"" ++ escapeJsonString (GatewayError.errorType error)
          ++ "\",\"code\":\"" ++ escapeJsonString (GatewayError.wireCode error)
          ++ "\",\"param\":" ++ paramJson (GatewayError.param? error) ++ "}}"
      { status := GatewayError.status error
        contentType := "application/json"
        body := body }

/-- The rendered body text of a gateway error. -/
def render (error : GatewayError) : String := (toResponse error).body

end Error

end LlmGatewayLeanin
