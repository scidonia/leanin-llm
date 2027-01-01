import Http.Value
import LlmGatewayLeanin.Error

/-!
# `LlmGatewayLeanin.Headers`

Ingress header policy and the positive response header allowlist. Ingress validation runs on the
parsed request head before any body byte or authentication step: server-framing fields are
transport-owned after server validation, the allowlisted caller fields are admitted, duplicate
`Content-Type`, `Host` and framing fields are refused, any caller `Content-Encoding` other than
absent/`identity` is refused, and any other header is refused naming only its name. Response
headers are built from the positive allowlist only: in the finite route only a validated
`Content-Type` is relayed (defaulting to `application/json`); cookies, redirects, authentication
challenges, routing data and framing fields are never copied from the upstream head. Server-owned
framing is written by the server from the response body source.
-/

namespace LlmGatewayLeanin

namespace Headers

private def lowerAscii (s : String) : String := s.toLower

private def trimAscii (s : String) : String :=
  let chars := s.toList
  let rec dropLeft : List Char → List Char
    | c :: rest => if c == ' ' || c == '\t' then dropLeft rest else c :: rest
    | [] => []
  let rec dropRight : List Char → List Char
    | [] => []
    | c :: rest =>
        let rest' := dropRight rest
        if rest'.isEmpty && (c == ' ' || c == '\t') then [] else c :: rest'
  String.ofList (dropRight (dropLeft chars))

private def isTokenChar (c : Char) : Bool :=
  let n := c.toNat
  (48 ≤ n && n ≤ 57) || (65 ≤ n && n ≤ 90) || (97 ≤ n && n ≤ 122)
    || c == '!' || c == '#' || c == '$' || c == '%' || c == '&' || c == '\''
    || c == '*' || c == '+' || c == '-' || c == '.' || c == '^' || c == '_'
    || c == '`' || c == '|' || c == '~'

private def isVisualAscii (c : Char) : Bool :=
  let n := c.toNat
  32 ≤ n && n ≤ 126

private def isToken (s : String) : Bool :=
  !s.isEmpty && s.toList.all isTokenChar

private def isSafeMediaTypeValue (value : String) : Bool :=
  let trimmed := trimAscii value
  if trimmed.isEmpty || trimmed.length > 128 || !trimmed.toList.all isVisualAscii then
    false
  else
    match trimmed.splitOn ";" with
    | [] => false
    | media :: params =>
        let mediaParts := (trimAscii media).splitOn "/"
        let mediaOk :=
          match mediaParts with
          | [main, sub] => isToken (trimAscii main) && isToken (trimAscii sub)
          | _ => false
        let parameterOk (part : String) : Bool :=
          let p := trimAscii part
          match p.splitOn "=" with
          | [name, rawValue] =>
              let n := trimAscii name
              let v := trimAscii rawValue
              let quoted := v.length >= 2 && v.startsWith "\"" && v.endsWith "\""
              let inner := if quoted then String.ofList (v.toList.drop 1 |>.dropLast) else v
              isToken n && (!inner.isEmpty && inner.toList.all fun c =>
                isTokenChar c)
          | _ => false
        mediaOk && params.all parameterOk

/-- Whether an ingress `Content-Type` value is `application/json` with only an optional
`charset=utf-8` parameter. -/
def isJsonMediaType (value : String) : Bool :=
  let trimmed := trimAscii value
  match trimmed.splitOn ";" with
  | [] => false
  | media :: params =>
      if lowerAscii (trimAscii media) != "application/json" then
        false
      else
        params.all fun part =>
          let p := trimAscii part
          match p.splitOn "=" with
          | [name, rawValue] =>
              if lowerAscii (trimAscii name) != "charset" then false
              else
                let v := lowerAscii (trimAscii rawValue)
                v == "utf-8" || v == "\"utf-8\""
          | _ => false

private def headerText (header : Http.Header) : String :=
  header.textValue?.getD header.value

private def headerCount (headers : Array Http.Header) (wanted : String) : Nat :=
  headers.foldl
    (fun count header => if header.nameEq wanted then count + 1 else count) 0

private def headerValue? (headers : Array Http.Header) (wanted : String) : Option String :=
  headers.findSome? fun header =>
    if header.nameEq wanted then some (headerText header) else none

private def boundedParamName (name : String) : Option String :=
  let lower := lowerAscii name
  if lower.isEmpty || lower.length > 64 || !lower.toList.all fun c =>
      isTokenChar c then
    none
  else
    some lower

private def isAllowedIngressHeader (lowerName : String) : Bool :=
  lowerName == "content-type"
    || lowerName == "content-length"
    || lowerName == "authorization"
    || lowerName == "accept"
    || lowerName == "accept-encoding"
    || lowerName == "user-agent"
    || lowerName == "expect"
    || lowerName == "transfer-encoding"
    || lowerName == "host"
    || lowerName == "connection"
    || lowerName == "content-encoding"

private def unsupportedHeaderError (name : String) : GatewayError :=
  match boundedParamName name with
  | some safeName => .core { code := .unsupportedHeader, param := some safeName }
  | none => .core { code := .unsupportedHeader }

/-- Validate the ingress headers of a parsed request head before any body byte is read. -/
def validateIngressHeaders (headers : Array Http.Header) : Except GatewayError Unit := do
  if headerCount headers "content-type" > 1 then
    throw (unsupportedHeaderError "Content-Type")
  if headerCount headers "host" > 1 then
    throw (unsupportedHeaderError "Host")
  if headerCount headers "content-length" > 1 then
    throw (unsupportedHeaderError "Content-Length")
  if headerCount headers "transfer-encoding" > 1 then
    throw (unsupportedHeaderError "Transfer-Encoding")
  for header in headers do
    let lower := lowerAscii header.name
    if !isAllowedIngressHeader lower then
      throw (unsupportedHeaderError header.name)
    if lower == "content-encoding" then
      let value := lowerAscii (trimAscii (headerText header))
      if value != "identity" then
        throw (unsupportedHeaderError "Content-Encoding")
  match headerCount headers "host" with
  | 1 =>
      match headerValue? headers "host" with
      | some value => if trimAscii value |>.isEmpty then throw (.invalidRequest (some "Host"))
      | none => throw (.invalidRequest (some "Host"))
  | _ => throw (.invalidRequest (some "Host"))
  match headerValue? headers "content-type" with
  | some value =>
      if !isJsonMediaType value then throw .unsupportedMediaType
  | none => throw .unsupportedMediaType

/-- The validated `Content-Type` to relay for an upstream response head, or `application/json` when
the upstream sent no safe `Content-Type`. Only a safe media type value is relayed. -/
def responseContentType (upstreamHeaders : List (String × String)) : String :=
  let candidate :=
    upstreamHeaders.findSome? fun (name, value) =>
      if lowerAscii name == "content-type" && isSafeMediaTypeValue value then some (trimAscii value)
      else none
  candidate.getD "application/json"

private def defaultContentTypeHeader : Http.Header :=
  Http.Header.ofValid "Content-Type" "application/json" (by decide)

/-- Build the minimal positive-allowlisted response headers for a finite success response. In the
finite route only the validated `Content-Type` is relayed; server-owned framing is written by the
server from the body source. -/
def responseHeaders (upstreamHeaders : List (String × String)) : Array Http.Header :=
  let value := responseContentType upstreamHeaders
  match Http.Header.ofText? "Content-Type" value with
  | .ok header => #[header]
  | .error _ => #[defaultContentTypeHeader]

/-- The fixed JSON content-type header of a gateway error response. -/
def errorResponseHeaders : Array Http.Header := #[defaultContentTypeHeader]

end Headers

end LlmGatewayLeanin
