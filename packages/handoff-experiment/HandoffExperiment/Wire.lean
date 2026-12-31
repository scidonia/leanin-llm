import Http.Value

namespace HandoffExperiment.Wire

open Http

/-- The parsed response head: version, numeric status, reason phrase, and header fields in wire
order. -/
structure ResponseHead where
  version : String
  status : Nat
  reason : String
  headers : Array Header

/-- How a response without a chunked transfer coding is framed. -/
inductive Framing where
  /-- A declared `Content-Length` byte count. -/
  | contentLength (length : Nat)
  /-- No framing header; the body is delimited by connection close. -/
  | closeDelimited
  /-- A `Transfer-Encoding` coding other than the accepted sole `chunked` coding. -/
  | otherTransferCoding (detail : String)
deriving Repr, BEq

/-- The structured outcome of parsing one raw HTTP/1.1 response. A chunked response is either
complete (decoded bytes, trailers, and any bytes after the terminal framing) or incomplete (the
decoded prefix of fully committed chunks and why parsing stopped). A non-chunked response is
classified separately so an absent chunked coding cannot be mistaken for a truncated chunked
body. -/
inductive ParseResult where
  /-- The response ended through a zero-size chunk, its trailer section, and the final CRLF. -/
  | complete (decoded : ByteArray) (trailers : Array Header) (trailing : ByteArray)
  /-- The capture ended before a terminal chunk, with the fully committed prefix decoded. -/
  | incomplete (decoded : ByteArray) (reason : String)
  /-- The response is not chunked; `body` is the bytes after the header section. -/
  | nonChunked (framing : Framing) (body : ByteArray)
  /-- The bytes are not a well-formed HTTP/1.1 response or chunked framing. -/
  | malformed (reason : String)

instance : Nonempty ParseResult := ⟨.malformed ""⟩

/-- A parsed response: the head fields and the body outcome. -/
structure ParsedResponse where
  head : ResponseHead
  result : ParseResult

private def byteStr (bytes : List UInt8) : String :=
  String.ofList (bytes.map fun b => Char.ofNat b.toNat)

private def decimalDigit (b : UInt8) : Option Nat :=
  if b >= 48 && b <= 57 then some (b.toNat - 48) else none

private def hexDigit (b : UInt8) : Option Nat :=
  if b >= 48 && b <= 57 then some (b.toNat - 48)
  else if b >= 97 && b <= 102 then some (b.toNat - 97 + 10)
  else if b >= 65 && b <= 70 then some (b.toNat - 65 + 10)
  else none

private def parseDecimalAux (bytes : List UInt8) (acc : Nat) : Option Nat :=
  match bytes with
  | [] => some acc
  | b :: rest =>
      match decimalDigit b with
      | some d => parseDecimalAux rest (acc * 10 + d)
      | none => none

private def parseDecimal (bytes : List UInt8) : Option Nat :=
  match bytes with
  | [] => none
  | _ => parseDecimalAux bytes 0

private def parseHexAux (bytes : List UInt8) (acc : Nat) : Option Nat :=
  match bytes with
  | [] => some acc
  | b :: rest =>
      match hexDigit b with
      | some d => parseHexAux rest (acc * 16 + d)
      | none => none

private def parseHex (bytes : List UInt8) : Option Nat :=
  match bytes with
  | [] => none
  | _ => parseHexAux bytes 0

private def validReasonByte (b : UInt8) : Bool :=
  b == 9 || (b >= 32 && b <= 126) || b >= 128

/-- Split the first CRLF-terminated line. `none` means no CRLF appeared before the end; a lone CR
or LF is a structural error. -/
private def takeLine : List UInt8 → Except String (Option (List UInt8 × List UInt8))
  | [] => .ok none
  | 13 :: [] => .ok none
  | 13 :: 10 :: rest => .ok (some ([], rest))
  | 13 :: _ :: _ => .error "a bare CR appears before the end of a line"
  | 10 :: _ => .error "a bare LF appears in a line"
  | b :: rest =>
      match takeLine rest with
      | .error error => .error error
      | .ok none => .ok none
      | .ok (some (line, after)) => .ok (some (b :: line, after))

private def parseStatusLine (line : List UInt8) : Except String (String × Nat × String) := do
  let version := "HTTP/1.1"
  let versionBytes := version.toUTF8.toList
  if line.take versionBytes.length != versionBytes then
    throw "the response status line does not start with HTTP/1.1"
  match line.drop versionBytes.length with
  | 32 :: b0 :: b1 :: b2 :: more =>
      match decimalDigit b0, decimalDigit b1, decimalDigit b2 with
      | some d0, some d1, some d2 =>
          let status := d0 * 100 + d1 * 10 + d2
          match more with
          | [] => pure (version, status, "")
          | 32 :: reasonBytes =>
              if reasonBytes.all validReasonByte then
                pure (version, status, byteStr reasonBytes)
              else
                throw "the response reason phrase carries a control byte"
          | _ => throw "the response status line has bytes after the status code"
      | _, _, _ => throw "the response status code is not three decimal digits"
  | _ => throw "the response status line does not carry a space and status code"

private def splitAtColon : List UInt8 → Option (List UInt8 × List UInt8)
  | [] => none
  | 58 :: rest => some ([], rest)
  | b :: rest =>
      match splitAtColon rest with
      | none => none
      | some (before, after) => some (b :: before, after)

private def trimOwsBytes (bytes : List UInt8) : List UInt8 :=
  let rec dropFront : List UInt8 → List UInt8
    | 32 :: rest => dropFront rest
    | 9 :: rest => dropFront rest
    | rest => rest
  let front := dropFront bytes
  (dropFront front.reverse).reverse

private def parseHeaderLine (line : List UInt8) : Except String Header := do
  match splitAtColon line with
  | none => throw "a header line carries no colon"
  | some (nameBytes, valueBytes) =>
      let name := byteStr nameBytes
      let value := byteStr (trimOwsBytes valueBytes)
      match Header.of? name value with
      | .ok header => pure header
      | .error error => throw s!"an invalid header field appeared: {reprStr error}"

partial def parseHeaders (bytes : List UInt8) (acc : Array Header) :
    Except String (Array Header × List UInt8) := do
  match ← takeLine bytes with
  | none => throw "the response header section is not terminated"
  | some (line, rest) =>
      if line.isEmpty then
        pure (acc, rest)
      else do
        let header ← parseHeaderLine line
        parseHeaders rest (acc.push header)

private def parseContentLengths (values : Array String) : Except String Nat := do
  let parsed ← values.mapM fun value => do
    let trimmed := value.trimAscii.toString
    if trimmed.isEmpty then
      throw "a Content-Length header is empty"
    match parseDecimal trimmed.toUTF8.toList with
    | some n => pure n
    | none => throw s!"a Content-Length header is not decimal: {reprStr trimmed}"
  match parsed.toList with
  | [] => throw "the Content-Length header list is empty"
  | first :: rest =>
      if rest.all (fun n => n == first) then
        pure first
      else
        throw "conflicting Content-Length headers"

partial def parseTrailers (bytes : List UInt8) (acc : Array Header) :
    Except String (Option (Array Header × List UInt8)) :=
  match takeLine bytes with
  | .error error => .error error
  | .ok none => .ok none
  | .ok (some (line, rest)) =>
      if line.isEmpty then
        .ok (some (acc, rest))
      else
        match parseHeaderLine line with
        | .error error => .error error
        | .ok header => parseTrailers rest (acc.push header)

/-- Parse a chunked body from `bytes`, accumulating fully committed chunk bytes in `decoded`. -/
partial def parseChunked (bytes : List UInt8) (decoded : ByteArray) : ParseResult :=
  match takeLine bytes with
  | .error reason => .malformed reason
  | .ok none => .incomplete decoded "the response ended before a chunk-size line"
  | .ok (some (line, rest)) =>
      if line.isEmpty then
        .malformed "a chunk-size line is empty"
      else if line.any (fun b => b == 59) then
        .malformed "chunk extensions are not accepted"
      else
        match parseHex line with
        | none => .malformed "the chunk-size line is not hexadecimal"
        | some 0 =>
            match parseTrailers rest #[] with
            | .error reason => .malformed reason
            | .ok none => .incomplete decoded "the response ended within the trailer section"
            | .ok (some (trailers, trailing)) =>
                .complete decoded trailers (ByteArray.mk trailing.toArray)
        | some size =>
            if rest.length < size then
              .incomplete decoded "the response ended within chunk data"
            else
              let (data, afterData) := rest.splitAt size
              match afterData with
              | [] => .incomplete decoded "the response ended after chunk data before CRLF"
              | _ :: [] => .incomplete decoded "the response ended after chunk data before CRLF"
              | cr :: lf :: afterChunk =>
                  if cr == 13 && lf == 10 then
                    parseChunked afterChunk (decoded ++ ByteArray.mk data.toArray)
                  else
                    .malformed "chunk data is not followed by CRLF"

/-- Header values for every field whose name matches `name` case-insensitively, in wire order. -/
def headerValues (headers : Array Header) (name : String) : Array String :=
  let wanted := name.toLower
  headers.foldl
    (fun acc header =>
      if header.name.toLower == wanted then acc.push header.value else acc)
    #[]

private def codingList (headers : Array Header) : Array String :=
  (headerValues headers "transfer-encoding").foldl
    (fun acc value =>
      (value.splitOn ",").foldl
        (fun acc coding => acc.push (coding.trimAscii.toString.toLower)) acc)
    #[]

/-- Parse one raw HTTP/1.1 response strictly. The status line and header section are parsed
structurally; a chunked body is decoded chunk by chunk, requiring exact chunk-size lines, data
CRLF terminators, the terminal zero-size chunk, its trailer section, and the final CRLF. -/
def parse (wire : ByteArray) : Except String ParsedResponse := do
  let bytes := wire.toList
  let (statusLine, afterStatus) ←
    match ← takeLine bytes with
    | none => throw "the response status line is not terminated"
    | some pair => pure pair
  let (version, status, reason) ← parseStatusLine statusLine
  let (headers, afterHeaders) ← parseHeaders afterStatus #[]
  let head : ResponseHead :=
    { version := version, status := status, reason := reason, headers := headers }
  let result : ParseResult :=
    if (headerValues headers "transfer-encoding").isEmpty then
      let lengthValues := headerValues headers "content-length"
      if lengthValues.isEmpty then
        .nonChunked .closeDelimited (ByteArray.mk afterHeaders.toArray)
      else
        match parseContentLengths lengthValues with
        | .error reason => .malformed reason
        | .ok length =>
            .nonChunked (.contentLength length) (ByteArray.mk afterHeaders.toArray)
    else
      let codings := codingList headers
      if codings == #["chunked"] then
        parseChunked afterHeaders ByteArray.empty
      else
        .nonChunked
          (.otherTransferCoding (String.intercalate ", " codings.toList))
          (ByteArray.mk afterHeaders.toArray)
  pure { head := head, result := result }

end HandoffExperiment.Wire
