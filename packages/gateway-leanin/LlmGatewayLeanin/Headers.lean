import Http.Value
import LlmGatewayLeanin.Error

/-!
# `LlmGatewayLeanin.Headers`

Ingress header policy and the positive response header allowlist. Ingress validation runs on the
parsed request head before any body byte or authentication step: server-framing fields are
transport-owned after server validation, the allowlisted caller fields are admitted, duplicate
`Content-Type`, `Host` and framing fields are refused, any caller `Content-Encoding` other than
absent/`identity` is refused, and any other header is refused naming only its name. Response
headers are built from the positive allowlist only: a validated `Content-Type` (defaulting to
`application/json`), an optional bounded visible-ASCII `x-request-id`, and an optional bounded
`Retry-After` (decimal seconds or IMF-fixdate) only on eligible status responses (429 and 503);
cookies, redirects, authentication challenges, routing data, framing fields and every other
upstream header are never copied from the upstream head, and invalid or oversized optional values
are dropped. Server-owned framing is written by the server from the response body source.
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

private def defaultStreamingContentTypeHeader : Http.Header :=
  Http.Header.ofValid "Content-Type" "text/event-stream" (by decide)

/-- Whether a value is a safe `text/event-stream` media type with only valid parameters. -/
def isEventStreamMediaType (value : String) : Bool :=
  isSafeMediaTypeValue value &&
    match (trimAscii value).splitOn ";" with
    | [] => false
    | media :: _ => lowerAscii (trimAscii media) == "text/event-stream"

/-- The maximum length of a relayed `x-request-id` value. -/
def maxRequestIdLength : Nat := 128

/-- The maximum length of a relayed `Retry-After` value. -/
def maxRetryAfterLength : Nat := 64

private def isAsciiDigitChar (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

private def isWeekdayAbbrev (s : String) : Bool :=
  ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].contains s

private def isMonthAbbrev (s : String) : Bool :=
  ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].contains s

private def isImfFixdate (value : String) : Bool :=
  match value.toList with
  | d0 :: d1 :: d2 :: ',' :: ' ' :: d3 :: d4 :: ' ' :: m0 :: m1 :: m2 :: ' ' ::
      y0 :: y1 :: y2 :: y3 :: ' ' :: h0 :: h1 :: ':' :: n0 :: n1 :: ':' :: s0 :: s1 ::
      ' ' :: 'G' :: 'M' :: 'T' :: [] =>
      isWeekdayAbbrev (String.ofList [d0, d1, d2]) &&
      isAsciiDigitChar d3 && isAsciiDigitChar d4 &&
      isMonthAbbrev (String.ofList [m0, m1, m2]) &&
      [y0, y1, y2, y3].all isAsciiDigitChar &&
      [h0, h1, n0, n1, s0, s1].all isAsciiDigitChar
  | _ => false

/-- Whether an upstream `x-request-id` is a bounded visible-ASCII value. -/
def isSafeRequestIdValue (value : String) : Bool :=
  let v := trimAscii value
  !v.isEmpty && v.length ≤ maxRequestIdLength &&
    v.toList.all fun c =>
      let n := c.toNat
      33 ≤ n && n ≤ 126

/-- Whether an upstream `Retry-After` is a bounded decimal-seconds value or safe IMF-fixdate. -/
def isSafeRetryAfterValue (value : String) : Bool :=
  let v := trimAscii value
  let decimalSeconds :=
    !v.isEmpty && v.length ≤ 10 && v.toList.all isAsciiDigitChar
  !v.isEmpty && v.length ≤ maxRetryAfterLength && (decimalSeconds || isImfFixdate v)

/-- Eligible statuses for relaying `Retry-After` on a provider error response. -/
def isRetryAfterEligibleStatus (status : Nat) : Bool :=
  status == 429 || status == 503

private def headerValueIf? (upstreamHeaders : List (String × String)) (wanted : String)
    (pred : String → Bool) : Option String :=
  upstreamHeaders.findSome? fun (name, value) =>
    if lowerAscii name == wanted && pred value then some (trimAscii value) else none

/-- The validated `x-request-id` from an upstream head, if present and safe. -/
def responseRequestId? (upstreamHeaders : List (String × String)) : Option String :=
  headerValueIf? upstreamHeaders "x-request-id" isSafeRequestIdValue

/-- The validated `Retry-After` from an upstream head, relayed only on eligible statuses. -/
def responseRetryAfter? (status : Nat) (upstreamHeaders : List (String × String)) :
    Option String :=
  if !isRetryAfterEligibleStatus status then none
  else headerValueIf? upstreamHeaders "retry-after" isSafeRetryAfterValue

private def appendOptionalHeader (headers : Array Http.Header) (name : String)
    (value? : Option String) : Array Http.Header :=
  match value? with
  | none => headers
  | some value =>
      match Http.Header.ofText? name value with
      | .ok header => headers.push header
      | .error _ => headers

/-- Build the minimal positive-allowlisted response headers for a finite success response:
validated `Content-Type` and optional bounded `x-request-id`; server-owned framing is written by
the server from the body source. -/
def responseHeaders (upstreamHeaders : List (String × String)) : Array Http.Header :=
  let value := responseContentType upstreamHeaders
  let contentTypeHeaders :=
    match Http.Header.ofText? "Content-Type" value with
    | .ok header => #[header]
    | .error _ => #[defaultContentTypeHeader]
  appendOptionalHeader contentTypeHeaders "X-Request-Id" (responseRequestId? upstreamHeaders)

/-- The validated `Content-Type` to relay for an upstream streaming response head, or
`text/event-stream` when the upstream sent no safe `Content-Type`. -/
def streamingResponseContentType (upstreamHeaders : List (String × String)) : String :=
  let candidate :=
    upstreamHeaders.findSome? fun (name, value) =>
      if lowerAscii name == "content-type" && isSafeMediaTypeValue value then
        some (trimAscii value)
      else none
  candidate.getD "text/event-stream"

/-- Build the minimal positive-allowlisted response headers for a streaming success response:
validated `Content-Type` (default `text/event-stream`) and optional bounded `x-request-id`;
server-owned chunked framing writes `Transfer-Encoding`, and no `Content-Length`, `Retry-After`,
cookie, redirect, authentication challenge, routing or hop-by-hop field is ever included. -/
def streamingResponseHeaders (upstreamHeaders : List (String × String)) : Array Http.Header :=
  let value := streamingResponseContentType upstreamHeaders
  let contentTypeHeaders :=
    match Http.Header.ofText? "Content-Type" value with
    | .ok header => #[header]
    | .error _ => #[defaultStreamingContentTypeHeader]
  appendOptionalHeader contentTypeHeaders "X-Request-Id" (responseRequestId? upstreamHeaders)

/-- The fixed JSON content-type header of a gateway error response. -/
def errorResponseHeaders : Array Http.Header := #[defaultContentTypeHeader]

/-- The fixed JSON content-type header of a gateway error response together with any validated
upstream `x-request-id` and eligible-status `Retry-After`. -/
def errorResponseHeadersWithStatus (status : Nat)
    (upstreamHeaders : List (String × String)) : Array Http.Header :=
  let withId :=
    appendOptionalHeader errorResponseHeaders "X-Request-Id"
      (responseRequestId? upstreamHeaders)
  appendOptionalHeader withId "Retry-After"
    (responseRetryAfter? status upstreamHeaders)

end Headers

end LlmGatewayLeanin
