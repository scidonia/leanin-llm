import Http.Wire
import HttpServerLeanin.Server
import LeanIn.Runtime.Net
import LlmGatewayLeanin.Error

/-!
# `LlmGatewayLeanin.Body`

Bounded accumulation of the native request body over the pinned server's body cursor. Pieces are
retained in arrival order and concatenated once at the end; the byte bound is enforced before a
piece is accepted, non-empty trailing trailers are refused, and an incomplete or failed cursor is
never mistaken for a complete body. The accepted bytes are returned unchanged.
-/

namespace LlmGatewayLeanin

namespace Body

/-- The closed outcome of reading a bounded request body. -/
inductive BodyError where
  /-- The accumulated body would exceed the configured byte bound. -/
  | tooLarge
  /-- A non-empty chunked trailer section arrived. -/
  | trailers
  /-- The cursor reported a framing or read failure. -/
  | malformed
  /-- The body was empty. -/
  | empty
deriving DecidableEq, Repr

/-- Read the complete body through the pinned body cursor, at most `maxBytes` bytes. -/
partial def readBounded (reader : HttpServerLeanin.PinnedStreamingBodyReader) (maxBytes : Nat) :
    LeanIn.Runtime.Pinned (Except BodyError ByteArray) := do
  let rec go (pieces : Array ByteArray) (total : Nat) :
      LeanIn.Runtime.Pinned (Except BodyError ByteArray) := do
    match ← reader.next with
    | .piece bytes =>
        if bytes.isEmpty then
          go pieces total
        else if total + bytes.size > maxBytes then
          pure (.error .tooLarge)
        else
          go (pieces.push bytes) (total + bytes.size)
    | .trailers trailers =>
        if trailers.isEmpty then go pieces total else pure (.error .trailers)
    | .end =>
        if total == 0 then pure (.error .empty)
        else pure (.ok (Http.Wire.concatBytes pieces))
    | .error _ => pure (.error .malformed)
  go #[] 0

/-- Map a body-read refusal to the closed gateway error envelope. -/
def toGatewayError : BodyError → GatewayError
  | .tooLarge => .requestTooLarge
  | .trailers => .invalidRequest (some "trailer")
  | .malformed => .core { code := .invalidBody }
  | .empty => .core { code := .emptyBody }

end Body

end LlmGatewayLeanin
